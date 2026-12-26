//
//  SwipeControlTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import QuartzCore
import SwiftUI
import Testing
import UIKit
@testable import FlipcashUI

@Suite("SwipeControl commit threshold")
struct SwipeControlTests {

    @Test("Past 70% of the track commits at any speed")
    func commitsPastSeventyPercent() {
        #expect(SwipeControl.shouldCommit(percent: 0.71, velocity: 0))
        #expect(SwipeControl.shouldCommit(percent: 1.0, velocity: -500))
    }

    @Test("At or below 70% a slow release snaps back")
    func slowReleaseBelowSeventyPercentSnapsBack() {
        #expect(!SwipeControl.shouldCommit(percent: 0.69, velocity: 0))
        #expect(!SwipeControl.shouldCommit(percent: 0.7, velocity: 200))
    }

    @Test("Past 50% a fling faster than 200 points commits")
    func flingPastHalfCommits() {
        #expect(SwipeControl.shouldCommit(percent: 0.51, velocity: 201))
        #expect(!SwipeControl.shouldCommit(percent: 0.51, velocity: 200))
    }

    @Test("At or below 50% even a fast fling snaps back")
    func flingBelowHalfSnapsBack() {
        #expect(!SwipeControl.shouldCommit(percent: 0.49, velocity: 1000))
        #expect(!SwipeControl.shouldCommit(percent: 0.5, velocity: 1000))
    }
}

@Suite("SwipeControl idle motion")
struct SwipeIdleMotionTests {

    @Test("With neither setting on, the effects run while the scene is active and pause otherwise")
    func followsScenePhase() {
        #expect(SwipeIdleMotion.resolve(reduceMotion: false, isLowPower: false, isSceneActive: true) == .running)
        #expect(SwipeIdleMotion.resolve(reduceMotion: false, isLowPower: false, isSceneActive: false) == .paused)
    }

    @Test(
        "Reduce Motion or Low Power Mode holds the effects still in any phase",
        arguments: [(true, false), (false, true), (true, true)],
        [true, false]
    )
    func settingsHoldStill(settings: (reduceMotion: Bool, isLowPower: Bool), isSceneActive: Bool) {
        let motion = SwipeIdleMotion.resolve(
            reduceMotion: settings.reduceMotion,
            isLowPower: settings.isLowPower,
            isSceneActive: isSceneActive
        )
        #expect(motion == .still)
    }

    @Test("The loading thumb holds still only under Reduce Motion where the control asked for it", arguments: [true, false], [true, false])
    func loadingThumb(loadsStill: Bool, reduceMotion: Bool) {
        let look = SwipeLoadingLook.resolve(loadsStill: loadsStill, reduceMotion: reduceMotion)
        #expect((look == .still) == (loadsStill && reduceMotion))
    }
}

/// Whether the frames drawn across a swipe's success show the check fading in or snapping in.
///
/// The verdict follows the frames' timestamps, not how many the runner drew. Frames strictly between
/// the last one at the loading thumb and the first one at the check mean a fade. Few of them mean a
/// snap only when those two frames are too close together for a fade to fit between them.
enum CheckChange: Equatable, CustomStringConvertible {
    case fade, snap
    /// The frames can't tell a fade from a snap, and why.
    case unobserved(String)

    /// The loading thumb counts as left once a frame is 0.05 past the furthest the spinner got
    /// before the release.
    static let departure = 0.05
    /// The check counts as reached at 0.9 of the way from the loading thumb.
    static let arrival = 0.9
    /// How far the loading thumb may have drifted before the release. The spinner strays to 0.25
    /// by itself. From a thumb that far gone, a 0.2 s ease-in-out still takes 73.6 ms to go
    /// from the departure threshold (0.35) to 0.9, which is the shortest fade band a verdict relies on.
    static let loadingCeiling = 0.3
    /// The most a snap may take between the last frame at the loading thumb and the first at the
    /// check. Those two frames bracket the fade's band, so a fade can't fit in less than 73.6 ms.
    /// A hitch at the swap itself costs one frame of 31 to 34 ms.
    static let snapSpan = 0.06

    static func read(times: [Double], progress: [Double], releasedAt: Double) -> CheckChange {
        let before = zip(times, progress).filter { $0.0 < releasedAt }.map(\.1)
        guard let loading = before.max() else {
            return .unobserved("no frame before the release, \(times.count) frames in all")
        }
        guard loading <= loadingCeiling else {
            return .unobserved("loading thumb drifted to \(loading) before the release")
        }
        guard let arrived = progress.firstIndex(where: { $0 >= arrival }) else {
            return .unobserved("no frame reached \(arrival) in \(times.count) frames")
        }
        guard let left = progress[..<arrived].lastIndex(where: { $0 <= loading + departure }) else {
            return .unobserved("no frame at the loading thumb before the check, loading \(loading)")
        }
        let between = arrived - left - 1
        if between >= 2 { return .fade }
        let span = times[arrived] - times[left]
        guard span <= snapSpan else {
            return .unobserved("\(between) frames between the loading thumb and the check, \(Int(span * 1000)) ms apart")
        }
        return .snap
    }

    var description: String {
        switch self {
        case .fade: "fade"
        case .snap: "snap"
        case .unobserved(let reason): "unobserved (\(reason))"
        }
    }
}

@Suite("Check change from frames")
struct CheckChangeTests {

    /// Frames every `interval` seconds from 0.4 s before the release to 0.4 s after the check lands,
    /// the loading thumb at `drift` until the release. A smoothstep stands in for the ease curve.
    private func frames(interval: Double, phase: Double = 0, drift: Double = 0.03, fade: Bool) -> (times: [Double], progress: [Double]) {
        let times = Array(stride(from: -0.4 + phase, through: 0.6, by: interval))
        let progress = times.map { time -> Double in
            guard time >= 0 else { return drift }
            guard fade else { return 1 }
            let x = min(time / 0.2, 1)
            return x * x * (3 - 2 * x)
        }
        return (times, progress)
    }

    private func read(_ frames: (times: [Double], progress: [Double])) -> CheckChange {
        CheckChange.read(times: frames.times, progress: frames.progress, releasedAt: 0)
    }

    @Test("A fade drawn at 60 fps is a fade")
    func fadeAt60() {
        #expect(read(frames(interval: 1.0 / 60, fade: true)) == .fade)
    }

    @Test("A fade drawn at 20 fps with two frames inside it is a fade, not unobserved")
    func fadeAt20() {
        let times = [-0.1, -0.05, 0, 0.05, 0.1, 0.15, 0.2]
        let progress = [0.03, 0.03, 0.03, 0.25, 0.6, 0.95, 1]
        #expect(CheckChange.read(times: times, progress: progress, releasedAt: -0.01) == .fade)
    }

    @Test("A snap drawn at 60 fps and at 20 fps is a snap")
    func snapAtAnyRate() {
        #expect(read(frames(interval: 1.0 / 60, fade: false)) == .snap)
        #expect(read(frames(interval: 0.05, fade: false)) == .snap)
    }

    @Test("A snap across a 100 ms stall is unobserved, not a snap")
    func stalledSnap() {
        let times = [-0.1, -0.05, 0, 0.1, 0.15]
        let progress = [0.03, 0.03, 0.03, 1, 1]
        let change = CheckChange.read(times: times, progress: progress, releasedAt: -0.01)
        guard case .unobserved = change else { Issue.record("\(change)"); return }
    }

    @Test("A fade with one frame inside it, too far apart to rule a fade out, is unobserved")
    func sparseFade() {
        let times = [-0.1, -0.05, 0, 0.06, 0.12]
        let progress = [0.03, 0.03, 0.03, 0.5, 1]
        let change = CheckChange.read(times: times, progress: progress, releasedAt: -0.01)
        guard case .unobserved = change else { Issue.record("\(change)"); return }
    }

    @Test("Frames from after the release alone are unobserved, not a snap from zero")
    func noBaseline() {
        let change = CheckChange.read(times: [0.01, 0.03, 0.05], progress: [0, 0.5, 1], releasedAt: 0)
        guard case .unobserved = change else { Issue.record("\(change)"); return }
    }

    @Test("A loading thumb that drifted too far for the fade band is unobserved")
    func driftedLoading() {
        let change = read(frames(interval: 1.0 / 60, drift: 0.4, fade: true))
        guard case .unobserved = change else { Issue.record("\(change)"); return }
    }

    @Test("No frame rate reads a fade as a snap or a snap as a fade", arguments: [60.0, 30, 24, 20, 15, 10, 5])
    func neverTheOther(fps: Double) {
        for step in 0..<20 {
            let phase = Double(step) / 20 / fps
            if case .snap = read(frames(interval: 1 / fps, phase: phase, fade: true)) { Issue.record("fade read as snap at \(fps) fps, phase \(phase)") }
            if case .fade = read(frames(interval: 1 / fps, phase: phase, fade: false)) { Issue.record("snap read as fade at \(fps) fps, phase \(phase)") }
        }
    }
}

@MainActor
@Suite("SwipeControl success check", .serialized)
struct SwipeSuccessCheckTests {

    /// What a swipe to success drew and how long it held the check.
    @MainActor
    private struct Run {
        /// When each frame was taken, in seconds.
        let times: [Double]
        /// How far each frame had gone from the loading thumb (0) to the check (1).
        let progress: [Double]
        /// When the send was released to succeed, on the frames' clock.
        let releasedAt: Double
        let hold: Duration
        let actions: Int
        let completions: Int

        var change: CheckChange {
            CheckChange.read(times: times, progress: progress, releasedAt: releasedAt)
        }
    }

    /// Reads the drawn glyph on every frame the display link delivers.
    @MainActor
    private final class FrameSampler: NSObject {
        private(set) var times: [Double] = []
        private(set) var frames: [[Double]] = []
        private var link: CADisplayLink?
        private let read: () -> [Double]

        init(read: @escaping () -> [Double]) {
            self.read = read
        }

        func start() {
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        func stop() {
            link?.invalidate()
            link = nil
        }

        @objc private func tick() {
            times.append(CACurrentMediaTime())
            frames.append(read())
        }
    }

    @MainActor
    private final class Send {
        private(set) var actions = 0
        private(set) var completions = 0
        private(set) var succeededAt: ContinuousClock.Instant?
        private(set) var completedAt: ContinuousClock.Instant?
        private var pending: CheckedContinuation<Void, Never>?

        var isPending: Bool { pending != nil }

        func action() async {
            actions += 1
            await withCheckedContinuation { pending = $0 }
            succeededAt = .now
        }

        func succeed() {
            pending?.resume()
            pending = nil
        }

        func complete() {
            completions += 1
            completedAt = .now
        }
    }

    private struct Unobserved: Error, CustomStringConvertible {
        let reasons: [String]
        var description: String {
            "The change to the check could not be read in \(reasons.count) swipes: "
                + reasons.enumerated().map { "\($0 + 1) \($1)" }.joined(separator: "; ")
        }
    }

    /// The runner took longer than the success hold, so the last frame is no longer the check.
    private struct Stalled: Error, CustomStringConvertible {
        let description = "the check had already been reset"
    }

    /// The first swipe whose change the frames could read, since a slow runner can draw too few
    /// frames across a 200 ms fade to tell it from a snap. A runner that never draws enough ends in
    /// `Unobserved` with each swipe's reason, not in a verdict.
    private func observedRun(loadsStill: Bool, reduceMotion: Bool) async throws -> Run {
        var reasons: [String] = []
        for _ in 1...5 {
            do {
                let run = try await run(loadsStill: loadsStill, reduceMotion: reduceMotion)
                guard case .unobserved(let reason) = run.change else { return run }
                reasons.append(reason)
            } catch let stalled as Stalled {
                reasons.append(stalled.description)
            }
        }
        throw Unobserved(reasons: reasons)
    }

    private func run(loadsStill: Bool, reduceMotion: Bool) async throws -> Run {
        let send = Send()
        let control = SwipeControl(text: "Swipe to Withdraw") {
            await send.action()
        } completion: {
            await send.complete()
        }
        let host = HostedWindow(
            ZStack {
                Color.black.ignoresSafeArea()
                control
                    .swipeSuccessTint(.textSuccess)
                    .environment(\.swipeLoadsStill, loadsStill)
                    .environment(\._accessibilityReduceMotion, reduceMotion)
                    .padding(20)
            },
            // Frames are drawn on every tick, so draw only the control's strip.
            height: 200
        )
        defer { host.close() }

        try await waitUntil { host.element("Swipe to Withdraw") != nil }
        let button = try #require(host.element("Swipe to Withdraw"))
        let track = button.accessibilityFrame
        // Only the glyph at the parked thumb's center, clear of the glass's edge.
        let glyph = CGRect(
            x: track.maxX - SwipeMetrics.thumbInset - SwipeMetrics.thumbWidth / 2 - 14,
            y: track.midY - 14,
            width: 28,
            height: 28
        )
        #expect(button.accessibilityActivate())
        try await waitUntil { send.isPending }
        // Past the thumb's own park.
        try await Task.sleep(for: .seconds(1))
        let loading = host.pixels(in: glyph)

        let sampler = FrameSampler { host.pixels(in: glyph) }
        sampler.start()
        defer { sampler.stop() }
        // Frames of the loading thumb to tell the change from. The spinner turns once in about 0.8 s
        // and strays to 0.25 of the way to the check, so this covers a whole turn.
        try await Task.sleep(for: .milliseconds(900))
        let releasedAt = CACurrentMediaTime()
        send.succeed()
        try await waitUntil { send.succeededAt != nil }
        try await Task.sleep(for: .milliseconds(600))
        sampler.stop()
        // The reset to rest follows the completion, so before it the last frame is the check.
        guard send.completedAt == nil else { throw Stalled() }
        let check = try #require(sampler.frames.last)
        try await waitUntil { send.completedAt != nil }

        let change = zip(loading, check).map { $1 - $0 }
        let length = change.reduce(0) { $0 + $1 * $1 }
        try #require(length > 0, "The check never replaced the loading thumb")
        let progress = sampler.frames.map { frame in
            zip(zip(frame, loading), change).reduce(0) { $0 + ($1.0.0 - $1.0.1) * $1.1 } / length
        }
        let hold = try #require(send.completedAt) - #require(send.succeededAt)
        return Run(
            times: sampler.times,
            progress: progress,
            releasedAt: releasedAt,
            hold: hold,
            actions: send.actions,
            completions: send.completions
        )
    }

    @Test("D2.10: under Reduce Motion the still thumb cross-fades to the check, which holds for a second", .timingSensitive)
    func stillThumbFadesToCheck() async throws {
        let run = try await observedRun(loadsStill: true, reduceMotion: true)
        #expect(run.change == .fade, "\(run.progress)")
        #expect(run.hold >= .seconds(SwipeMetrics.successHold))
        #expect(run.actions == 1)
        #expect(run.completions == 1)
    }

    @Test("Every other thumb still snaps to the check", .timingSensitive, arguments: [(true, false), (false, true), (false, false)])
    func otherThumbsSnap(loadsStill: Bool, reduceMotion: Bool) async throws {
        let look = SwipeLoadingLook.resolve(loadsStill: loadsStill, reduceMotion: reduceMotion)
        #expect(look.checkFade == nil)
        let run = try await observedRun(loadsStill: loadsStill, reduceMotion: reduceMotion)
        #expect(run.change == .snap, "\(run.progress)")
        #expect(run.hold >= .seconds(SwipeMetrics.successHold))
        #expect(run.actions == 1)
        #expect(run.completions == 1)
    }
}
