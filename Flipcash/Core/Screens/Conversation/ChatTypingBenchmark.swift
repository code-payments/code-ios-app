//
//  ChatTypingBenchmark.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

#if DEBUG
import UIKit
import FlipcashCore
import FlipcashUI

/// Measures what other members' typing heartbeats cost an open chat, on the real screen.
///
/// Launched with `--typing-benchmark`, the session's event stream is wrapped so the benchmark can
/// merge synthetic `.typingChanged` events into it. They enter the controller's stream loop exactly
/// where the server's do, so `store.apply`, `ConversationTyping`, the load coordinator's observation,
/// the screen's body and the representable's update all run as they would for a real heartbeat.
/// Nothing is sent to the server and nothing is persisted: typing is transient on both sides.
///
/// The first chat opened after launch runs it once. Phases, each `--typing-benchmark-seconds`
/// long (default 20): `idle-control`, `scroll-control`, then heartbeats start (`typing-start`,
/// 4s), `idle-typing`, `scroll-typing`, then every typist stops (`typing-stop`, 3s). Each phase
/// logs frame statistics and the probe's counters through ``ChatBenchmarkReport``.
///
/// `--typing-benchmark-typists=N` (default 3) picks that many other members of the open chat;
/// `--typing-benchmark-interval-ms=N` (default 3000, the server's STILL cadence) is how often each
/// one heartbeats; `--typing-benchmark-velocity=N` (default 1500) is the scripted scroll speed in
/// points per second; `--typing-benchmark-offscreen` sends the heartbeats for a chat that isn't
/// open, to measure what unrelated typing traffic costs the open one.
@MainActor
final class ChatTypingBenchmark {

    /// How the run is sized, parsed from the launch arguments.
    struct Configuration {
        var typists = 3
        var intervalMs = 3000
        var phaseSeconds: Double = 20
        var velocity: CGFloat = 1500
        var offscreen = false
    }

    /// The configuration when the process was launched with `--typing-benchmark`, else nil.
    static let requested: Configuration? = {
        let arguments = ProcessInfo.processInfo.arguments
        guard arguments.contains("--typing-benchmark") else { return nil }
        var configuration = Configuration()
        if let typists = intArgument("--typing-benchmark-typists", in: arguments) { configuration.typists = max(1, typists) }
        if let interval = intArgument("--typing-benchmark-interval-ms", in: arguments) { configuration.intervalMs = max(50, interval) }
        if let seconds = intArgument("--typing-benchmark-seconds", in: arguments) { configuration.phaseSeconds = Double(max(1, seconds)) }
        if let velocity = intArgument("--typing-benchmark-velocity", in: arguments) { configuration.velocity = CGFloat(velocity) }
        configuration.offscreen = arguments.contains("--typing-benchmark-offscreen")
        return configuration
    }()

    private static func intArgument(_ name: String, in arguments: [String]) -> Int? {
        arguments.lazy
            .first { $0.hasPrefix("\(name)=") }
            .flatMap { Int($0.dropFirst(name.count + 1)) }
    }

    /// The session's event stream, wrapped for injection when the benchmark was requested.
    static func streaming(wrapping upstream: any ConversationEventStreaming) -> any ConversationEventStreaming {
        requested == nil ? upstream : ChatTypingBenchmarkStream(upstream: upstream)
    }

    /// Runs the benchmark on the given chat if it was requested and hasn't run yet this launch.
    ///
    /// `members` is read once the chat has settled; typists are picked from it, never `selfUserID`.
    static func runIfRequested(
        controller: ConversationController,
        conversationID: ConversationID,
        selfUserID: UserID,
        members: @escaping () -> [UserID]
    ) async {
        guard let configuration = requested, !hasRun else { return }
        hasRun = true
        let benchmark = ChatTypingBenchmark(
            configuration: configuration,
            controller: controller,
            conversationID: conversationID,
            selfUserID: selfUserID,
            members: members
        )
        await benchmark.run()
    }

    /// Where the wrapped stream takes injected events; set when the controller subscribes.
    fileprivate static var injection: AsyncStream<ConversationStreamEvent>.Continuation?

    private static var hasRun = false

    private let configuration: Configuration
    private let controller: ConversationController
    private let openConversationID: ConversationID
    private let selfUserID: UserID
    private let members: () -> [UserID]

    private var isRunning = false
    private var beatTimes: [CFTimeInterval] = []
    private var heartbeats: Task<Void, Never>?

    private init(
        configuration: Configuration,
        controller: ConversationController,
        conversationID: ConversationID,
        selfUserID: UserID,
        members: @escaping () -> [UserID]
    ) {
        self.configuration = configuration
        self.controller = controller
        self.openConversationID = conversationID
        self.selfUserID = selfUserID
        self.members = members
    }

    // MARK: - Run

    private func run() async {
        // Lets the opening load, the first paint and the scroll-to-bottom land before anything is timed.
        guard await pause(seconds: 5) else { return }
        guard let scrollView = ChatTypingBenchmarkProbe.transcriptScrollView else {
            report("aborted", ["reason": "noTranscript"])
            return
        }
        let target = typingTarget()
        guard !target.typists.isEmpty else {
            report("aborted", ["reason": "noOtherMembers"])
            return
        }

        isRunning = true
        defer { isRunning = false }
        armStoreCounter()
        armTypistsCounter(target.conversationID)

        report("start", [
            "typists": "\(target.typists.count)",
            "intervalMs": "\(configuration.intervalMs)",
            "phaseSeconds": "\(Int(configuration.phaseSeconds))",
            "velocity": "\(Int(configuration.velocity))pt/s",
            "offscreen": "\(configuration.offscreen)",
            "members": "\(Set(members()).count)",
            "windowRows": "\(Self.rowCount(scrollView))",
            "contentHeightPt": "\(Int(scrollView.contentSize.height))",
            "viewportPt": "\(Int(scrollView.bounds.height))",
            "maxFPS": "\(Self.maximumFramesPerSecond(scrollView))",
        ])

        guard await measure("idle-control", scrollView, scrolls: false, seconds: configuration.phaseSeconds) else { return stop(target) }
        guard await measure("scroll-control", scrollView, scrolls: true, seconds: configuration.phaseSeconds) else { return stop(target) }

        startHeartbeats(target)
        guard await measure("typing-start", scrollView, scrolls: false, seconds: 4) else { return stop(target) }
        guard await measure("idle-typing", scrollView, scrolls: false, seconds: configuration.phaseSeconds) else { return stop(target) }
        guard await measure("scroll-typing", scrollView, scrolls: true, seconds: configuration.phaseSeconds) else { return stop(target) }

        stop(target)
        _ = await measure("typing-stop", scrollView, scrolls: false, seconds: 3)
        report("done", [:])
    }

    /// The chat the heartbeats name and who sends them: real members of the open chat, or synthetic
    /// ones for a chat that isn't open.
    private func typingTarget() -> (conversationID: ConversationID, typists: [UserID]) {
        if configuration.offscreen {
            let conversationID = ConversationID(data: Data(repeating: 0xBE, count: 32))
            let typists = (0..<configuration.typists).map { index in
                UUID(uuidString: String(format: "0000BEEF-0000-0000-0000-%012d", index)) ?? UUID()
            }
            return (conversationID, typists)
        }
        var seen: Set<UserID> = [selfUserID]
        let typists = members()
            .filter { seen.insert($0).inserted }
            .prefix(configuration.typists)
        return (openConversationID, Array(typists))
    }

    // MARK: - Heartbeats

    private func startHeartbeats(_ target: (conversationID: ConversationID, typists: [UserID])) {
        let spacing = Duration.milliseconds(configuration.intervalMs) / target.typists.count
        heartbeats = Task { [weak self] in
            var index = 0
            while !Task.isCancelled {
                let typist = target.typists[index % target.typists.count]
                self?.beatTimes.append(CACurrentMediaTime())
                Self.inject(.typingChanged(
                    conversationID: target.conversationID,
                    notifications: [TypingNotification(userID: typist, isActive: true)]
                ))
                index += 1
                try? await Task.sleep(for: spacing)
            }
        }
    }

    private func stop(_ target: (conversationID: ConversationID, typists: [UserID])) {
        heartbeats?.cancel()
        heartbeats = nil
        // Ends the run the way a real typist does, so no dots outlive it.
        Self.inject(.typingChanged(
            conversationID: target.conversationID,
            notifications: target.typists.map { TypingNotification(userID: $0, isActive: false) }
        ))
    }

    private static func inject(_ event: ConversationStreamEvent) {
        injection?.yield(event)
    }

    // MARK: - Observation counters

    // Counted from here, not inside the controller, so the controller carries no benchmark code.
    private func armStoreCounter() {
        guard isRunning else { return }
        withObservationTracking {
            _ = controller.store
        } onChange: { [weak self] in
            Task { @MainActor in
                ChatTypingBenchmarkProbe.count(.storeInvalidations)
                self?.armStoreCounter()
            }
        }
    }

    private func armTypistsCounter(_ conversationID: ConversationID) {
        guard isRunning else { return }
        withObservationTracking {
            _ = controller.typists(in: conversationID)
        } onChange: { [weak self] in
            Task { @MainActor in
                ChatTypingBenchmarkProbe.count(.typistsInvalidations)
                self?.armTypistsCounter(conversationID)
            }
        }
    }

    // MARK: - Phases

    /// Samples every frame for `seconds`, optionally scrolling, then logs the frame statistics and
    /// the counters the phase accumulated. False when the task was cancelled (the chat closed).
    private func measure(_ phase: String, _ scrollView: UIScrollView, scrolls: Bool, seconds: Double) async -> Bool {
        _ = ChatTypingBenchmarkProbe.drain()
        beatTimes.removeAll()
        let sampler = FrameSampler(scrollView: scrolls ? scrollView : nil, velocity: configuration.velocity)
        sampler.start()
        let completed = await pause(seconds: seconds)
        sampler.stop()

        let probe = ChatTypingBenchmarkProbe.drain()
        var fields = ChatBenchmarkReport.frameStats(
            sampler.intervals,
            frameDuration: sampler.frameDuration
        )
        fields["seconds"] = String(format: "%.1f", seconds)
        fields["heartbeats"] = "\(beatTimes.count)"
        for counter in ChatTypingBenchmarkProbe.Counter.allCases {
            fields[counter.rawValue] = "\(probe.counts[counter] ?? 0)"
        }
        let inputs = probe.inputsSeconds
        fields["inputsMsTotal"] = ChatBenchmarkReport.milliseconds(inputs.reduce(0, +))
        fields["inputsMsMax"] = ChatBenchmarkReport.milliseconds(inputs.max() ?? 0)
        fields["inputsMsP50"] = ChatBenchmarkReport.milliseconds(Self.median(inputs))
        // The longest frame inside 250ms after each heartbeat: what one heartbeat costs the frame
        // it lands in, which a percentile over the whole phase would average away.
        let afterBeat = beatTimes.map { sampler.longestInterval(from: $0, within: 0.25) }
        fields["postBeatMaxMsP50"] = ChatBenchmarkReport.milliseconds(Self.median(afterBeat))
        fields["postBeatMaxMsMax"] = ChatBenchmarkReport.milliseconds(afterBeat.max() ?? 0)
        if scrolls { fields["scrollRangePt"] = "\(Int(sampler.range))" }
        report(phase, fields)
        return completed
    }

    private func pause(seconds: Double) async -> Bool {
        do {
            try await Task.sleep(for: .milliseconds(Int(seconds * 1000)))
            return true
        } catch {
            return false
        }
    }

    private func report(_ phase: String, _ fields: [String: String]) {
        ChatBenchmarkReport.log(benchmark: "typing", phase: phase, fields)
    }

    private static func median(_ values: [CFTimeInterval]) -> CFTimeInterval {
        guard !values.isEmpty else { return 0 }
        return values.sorted()[values.count / 2]
    }

    private static func rowCount(_ scrollView: UIScrollView) -> Int {
        guard let collectionView = scrollView as? UICollectionView else { return 0 }
        return (0..<collectionView.numberOfSections).reduce(0) { $0 + collectionView.numberOfItems(inSection: $1) }
    }

    private static func maximumFramesPerSecond(_ view: UIView) -> Int {
        view.window?.screen.maximumFramesPerSecond ?? 60
    }
}

// MARK: - Frame sampler

/// Records every display-link interval and, when given a scroll view, oscillates it near the
/// newest rows at a fixed speed: far enough from the top that the screen never pages history in,
/// close enough to the bottom that the typing row is part of what scrolls.
@MainActor
private final class FrameSampler: NSObject {

    private(set) var intervals: [CFTimeInterval] = []
    private(set) var range: CGFloat = 0
    /// The shortest frame the display link was scheduled for: the cadence hitches are measured against.
    private(set) var frameDuration: CFTimeInterval = 0
    private var timestamps: [CFTimeInterval] = []
    private weak var scrollView: UIScrollView?
    private let velocity: CGFloat
    private var link: CADisplayLink?
    private var direction: CGFloat = -1

    init(scrollView: UIScrollView?, velocity: CGFloat) {
        self.scrollView = scrollView
        self.velocity = velocity
        super.init()
    }

    func start() {
        let link = CADisplayLink(target: self, selector: #selector(step(_:)))
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    /// The longest interval whose frame landed in `(start, start + window]`.
    func longestInterval(from start: CFTimeInterval, within window: CFTimeInterval) -> CFTimeInterval {
        var longest: CFTimeInterval = 0
        for (index, timestamp) in timestamps.enumerated() where timestamp > start && timestamp <= start + window {
            longest = max(longest, intervals[index])
        }
        return longest
    }

    @objc private func step(_ link: CADisplayLink) {
        if let last = lastTimestamp {
            intervals.append(link.timestamp - last)
            timestamps.append(link.timestamp)
        }
        lastTimestamp = link.timestamp
        let scheduled = link.targetTimestamp - link.timestamp
        frameDuration = frameDuration > 0 ? min(frameDuration, scheduled) : scheduled
        guard let scrollView else { return }

        let bottom = scrollView.contentSize.height - scrollView.bounds.height + scrollView.adjustedContentInset.bottom
        let clearOfTop = -scrollView.adjustedContentInset.top + scrollView.bounds.height * 1.5
        let top = max(clearOfTop, bottom - scrollView.bounds.height * 3)
        range = max(0, bottom - top)
        guard range > 0 else { return }

        var next = scrollView.contentOffset.y + direction * velocity * CGFloat(link.targetTimestamp - link.timestamp)
        if next <= top {
            next = top
            direction = 1
        } else if next >= bottom {
            next = bottom
            direction = -1
        }
        scrollView.contentOffset.y = next
    }

    private var lastTimestamp: CFTimeInterval?
}

// MARK: - Stream

/// The session's event stream with the benchmark's injected events merged in.
private final class ChatTypingBenchmarkStream: ConversationEventStreaming {

    private let upstream: any ConversationEventStreaming

    init(upstream: any ConversationEventStreaming) {
        self.upstream = upstream
    }

    func subscribeConversationStream(owner: KeyPair) async -> (events: AsyncStream<ConversationStreamEvent>, connectionState: AsyncStream<EventStreamConnectionState>) {
        let (events, connectionState) = await upstream.subscribeConversationStream(owner: owner)
        let (merged, continuation) = AsyncStream.makeStream(of: ConversationStreamEvent.self)
        ChatTypingBenchmark.injection = continuation
        let task = Task {
            for await event in events {
                // A real event inside a timed phase means the phase didn't measure injection alone.
                ChatTypingBenchmarkProbe.count(.upstreamEvents)
                continuation.yield(event)
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return (merged, connectionState)
    }

    func ensureConversationStreamConnected() {
        upstream.ensureConversationStreamConnected()
    }

    func closeConversationStream() {
        upstream.closeConversationStream()
    }

    func isConversationStreamLikelyHealthy() async -> Bool {
        await upstream.isConversationStreamLikelyHealthy()
    }

    func setConversationStreamFollowsArchive(_ follow: Bool) async {
        await upstream.setConversationStreamFollowsArchive(follow)
    }
}

// MARK: - Probe

/// Counters the chat screen bumps for the typing benchmark. Plain statics, not observable, so
/// counting never feeds back into what it counts; every call is a no-op unless the process was
/// launched with `--typing-benchmark`.
enum ChatTypingBenchmarkProbe {

    /// One thing the probe counts.
    enum Counter: String, CaseIterable {
        /// `ConversationScreen` built its transcript, once per body evaluation.
        case screenBody
        /// The load coordinator re-read its inputs under observation tracking.
        case inputsRuns
        /// Those inputs differed from the last set, so the window was re-mapped.
        case inputsChanged
        /// Those inputs equalled the last set, so the re-map was skipped.
        case inputsUnchanged
        /// `ChatScreenRepresentable.updateUIViewController` ran.
        case representableUpdates
        /// A real event arrived from the server's stream.
        case upstreamEvents
        /// The controller's `store` invalidated its observers.
        case storeInvalidations
        /// The heartbeat chat's typist list invalidated its observers.
        case typistsInvalidations
    }

    /// Whether the process was launched with `--typing-benchmark`.
    static let isArmed = ChatTypingBenchmark.requested != nil

    private static var counts: [Counter: Int] = [:]
    private static var inputsSeconds: [CFTimeInterval] = []
    private static weak var screen: ChatScreenViewController?

    /// Bumps `counter` by one.
    static func count(_ counter: Counter) {
        guard isArmed else { return }
        counts[counter, default: 0] += 1
    }

    /// A start time for ``inputsEvaluated(since:)``.
    static func now() -> CFTimeInterval {
        isArmed ? CACurrentMediaTime() : 0
    }

    /// Records one tracked input read and how long it held the main thread.
    static func inputsEvaluated(since start: CFTimeInterval) {
        guard isArmed else { return }
        counts[.inputsRuns, default: 0] += 1
        inputsSeconds.append(CACurrentMediaTime() - start)
    }

    /// Records one representable update and remembers the screen it updated.
    static func representableDidUpdate(_ screen: ChatScreenViewController) {
        guard isArmed else { return }
        counts[.representableUpdates, default: 0] += 1
        self.screen = screen
    }

    /// The open transcript's scroll view: the tallest collection view in the last updated screen.
    static var transcriptScrollView: UIScrollView? {
        guard let view = screen?.view else { return nil }
        var found: [UICollectionView] = []
        func collect(_ view: UIView) {
            if let collectionView = view as? UICollectionView { found.append(collectionView) }
            view.subviews.forEach(collect)
        }
        collect(view)
        return found.max { $0.bounds.height < $1.bounds.height }
    }

    /// Returns what was counted since the last drain and starts again from zero.
    static func drain() -> (counts: [Counter: Int], inputsSeconds: [CFTimeInterval]) {
        defer {
            counts.removeAll()
            inputsSeconds.removeAll()
        }
        return (counts, inputsSeconds)
    }
}
#endif
