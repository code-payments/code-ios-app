//
//  SwipeControl.swift
//  FlipcashUI
//
//  Created by Raul Riera.
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashCore

/// Thrown by a ``SwipeControl`` action when the send went out and didn't go
/// through (a network error, say), so the control plays its failure look before
/// it resets. Any other error resets it silently.
public struct SwipeControlFailure: Error {
    public init() {}
}

/// A slide-to-confirm control. The user drags the knob along the track; once it
/// passes the commit threshold the `action` runs, showing a loading indicator
/// and then a success checkmark, held for a second before `completion` runs and
/// a second more before the knob resets. An action that throws
/// ``SwipeControlFailure`` shows a brief failure before the reset, or with a
/// ``Retry`` returns the knob to rest under the retry title; any other error
/// resets it silently.
///
/// The knob commits when dragged past 70% of the track, or past 50% with a fast
/// release velocity.
///
/// ```swift
/// SwipeControl(text: "Swipe to Send") {
///     try await session.send(amount)
/// }
/// ```
public struct SwipeControl: View {

    /// What a failed send shows when the user can swipe again at once: the track's label and the
    /// VoiceOver announcement, both already localized.
    public struct Retry {
        let title: String
        let announcement: String

        /// Creates a retry that relabels the track `title` and announces `announcement`.
        public init(title: String, announcement: String) {
            self.title = title
            self.announcement = announcement
        }
    }

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.swipeLeavesOnSuccess) private var leavesOnSuccess

    @State private var commit = SwipeCommit()
    @State private var shakePhase: Double = 0

    private let text: String
    private let retry: Retry?
    private let action: ThrowingAction
    private let completion: ThrowingAction?

    /// Creates the control with `text` on its track, which callers pass already localized; `action`
    /// runs on commit and `completion` once the success check has shown for a second. With a
    /// `retry`, a ``SwipeControlFailure`` shakes the track and relabels it instead of showing the
    /// cross.
    public init(text: String, retry: Retry? = nil, action: @escaping ThrowingAction, completion: ThrowingAction? = nil) {
        self.text = text
        self.retry = retry
        self.action = action
        self.completion = completion
    }

    // Built in stages: Xcode 26 times out type-checking the whole chain as one expression.
    public var body: some View {
        styledTrack
            .sensoryFeedback(.impact(weight: .heavy), trigger: commit.phase, condition: Self.entersLoading)
            .sensoryFeedback(.error, trigger: commit.failures)
            .onChange(of: commit.failures, playFailure)
            .onChange(of: commit.phase, stopShakeOnRetry)
            .onDisappear { commit.cancel() }
            .preference(key: SwipeControlInFlightKey.self, value: commit.isInFlight)
            .preference(key: SwipeControlHoldsTrayKey.self, value: commit.holdsTray)
            .accessibilityRepresentation {
                Button(action: start) {
                    Text(verbatim: label)
                }
            }
    }

    private var styledTrack: some View {
        track
            .dynamicTypeSize(...SwipeMetrics.largestTypeSize)
            .padding(SwipeMetrics.thumbInset)
            .frame(height: SwipeMetrics.height)
            .background { trackBackground }
            .modifier(SwipeShake(phase: shakePhase, distance: SwipeMetrics.shakeDistance, count: SwipeMetrics.shakeCount))
            .opacity(trackOpacity)
    }

    private var trackBackground: some View {
        Capsule()
            .fill(trackFill)
            .animation(.easeOut(duration: SwipeMetrics.failureTintFade), value: commit.isWashed)
    }

    /// The track's label: the retry title after a failed send, when the control offers one.
    private var label: String {
        if commit.offersRetry, let retry { retry.title } else { text }
    }

    private var trackOpacity: Double {
        isEnabled ? 1 : SwipeMetrics.disabledOpacity
    }

    private static func entersLoading(_ oldPhase: SwipeCommit.Phase, _ newPhase: SwipeCommit.Phase) -> Bool {
        newPhase == .loading
    }

    private var track: some View {
        GeometryReader { geometry in
            let diameter = geometry.size.height
            // Never narrower than tall, so the resting thumb always covers the track's leading end.
            let thumbWidth = min(max(SwipeMetrics.thumbWidth, diameter), geometry.size.width)
            let maxX = geometry.size.width - thumbWidth

            SwipingTrack(
                text: label,
                diameter: diameter,
                thumbWidth: thumbWidth,
                maxX: maxX,
                knobX: commit.phase == .normal ? 0 : maxX,
                state: commit.phase,
                // Parks the thumb in the release's own update, so it never springs back first.
                onCommit: start
            )
        }
    }

    private func start() {
        commit.start(retries: retry != nil, leavesOnSuccess: leavesOnSuccess, action: action, completion: completion)
    }

    private func playFailure(_ oldCount: Int, _ newCount: Int) {
        if !reduceMotion {
            withAnimation(.linear(duration: SwipeMetrics.shakeDuration)) {
                shakePhase += 1
            }
        }
        if commit.offersRetry, let retry {
            AccessibilityNotification.Announcement(retry.announcement).post()
        }
    }

    /// A retry swiped while the shake still plays settles the track at once: a step of the phase
    /// with no animation lands on a whole value, where the shake sits still.
    private func stopShakeOnRetry(_ oldPhase: SwipeCommit.Phase, _ newPhase: SwipeCommit.Phase) {
        guard newPhase == .loading, commit.failures > 0 else { return }
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            shakePhase += 1
        }
    }

    private var trackFill: Color {
        commit.isWashed ? .bannerError.opacity(SwipeMetrics.failureTint) : SwipeMetrics.trackFill
    }

    /// Whether a release at `percent` of the track, with the predicted end
    /// `velocity` points ahead of the finger, commits.
    nonisolated static func shouldCommit(percent: CGFloat, velocity: CGFloat) -> Bool {
        percent > Layout.commitFraction
            || (percent > Layout.velocityAssistFraction && velocity > Layout.velocityAssistMinimum)
    }
}

/// Owns the high-frequency drag and idle-nudge state, and renders the label and
/// thumb together so a drag (or nudge) re-renders only the track, not the
/// control's background or failure tint. As the thumb advances the label
/// fades toward transparent, bent by the lens wherever the thumb sits.
private struct SwipingTrack: View {

    let text: String
    let diameter: CGFloat
    let thumbWidth: CGFloat
    let maxX: CGFloat
    let knobX: CGFloat
    let state: SwipeCommit.Phase
    let onCommit: () -> Void

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.swipeHoldsStill) private var holdsStill
    @Environment(\.swipeLeavesOnSuccess) private var leavesOnSuccess
    @Environment(\.swipeSuccessTint) private var successTint
    @Environment(\.swipeLoadsStill) private var loadsStill

    @GestureState private var dragOffset: CGFloat? = nil
    @State private var isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
    @State private var isNudging = false
    @State private var isPressed = false
    // Set on the press spring, outside the drag's animation-disabled transaction.
    @State private var isLifted = false
    // Bumped by a release that doesn't commit; the drag's end alone decides, whatever order the
    // press detector's end arrives in.
    @State private var releaseCount = 0
    @Namespace private var glassNamespace

    var body: some View {
        let isNormal = state == .normal
        let isTouching = dragOffset != nil
        let motion = SwipeIdleMotion.resolve(
            reduceMotion: reduceMotion,
            isLowPower: isLowPower || holdsStill,
            isSceneActive: scenePhase == .active
        )
        let wantsLift = (isPressed || isTouching) && isNormal && isEnabled
        let position = knobX + (dragOffset ?? 0)
        let nudgeX: CGFloat = (isNormal && isEnabled && dragOffset == nil && isNudging && !reduceMotion) ? SwipeMetrics.nudgeDistance : 0
        let snap = SwipeMetrics.thumbSpring(parked: !isNormal, leavesOnSuccess: leavesOnSuccess).animation(reduceMotion: reduceMotion)
        let nudge = SwipeMetrics.nudge.animation(reduceMotion: reduceMotion)
        let press = SwipeMetrics.press.animation(reduceMotion: reduceMotion)

        let labelOpacity = maxX > 0 ? 1 - min(max(position / maxX, 0), 1) : 1
        let liftScale = isLifted && !reduceMotion ? SwipeMetrics.pressScale : 1

        ZStack(alignment: .leading) {
            Text(text)
                .lineLimit(1)
                .minimumScaleFactor(SwipeMetrics.labelMinimumScale)
                .font(.appTextMedium)
                .foregroundStyle(.textMain)
                // Before the lens, so the band bends with the label.
                .modifier(SwipeShimmer(
                    isStill: motion == .still,
                    isLit: motion != .paused && isNormal && isEnabled && !isTouching
                ))
                .padding(.horizontal, thumbWidth)
                .frame(maxWidth: .infinity, maxHeight: .infinity) // span the track so the mask and lens are in track coordinates
                .modifier(SwipeLensEffect(
                    centerX: position + nudgeX + thumbWidth / 2,
                    radius: diameter / 2 * liftScale,
                    halfLength: (thumbWidth - diameter) / 2 * liftScale,
                    bend: SwipeMetrics.lensBend,
                    band: SwipeMetrics.lensBand,
                    zoom: SwipeMetrics.lensZoom,
                    falloff: SwipeMetrics.lensFalloff,
                    aberration: SwipeMetrics.lensAberration,
                    isEnabled: SwipeMetrics.usesGlass
                ))
                .animation(snap, value: position)
                .animation(nudge, value: nudgeX)
                .animation(press, value: isLifted)
                .opacity(labelOpacity)
                .opacity(isNormal ? 1 : 0)

            SwipeThumbSurface(isIdle: isNormal, glassNamespace: glassNamespace) {
                thumbIcon
            }
            .animation(press) { $0.scaleEffect(liftScale) }
            .opacity(isLifted && reduceMotion ? SwipeMetrics.pressDim : 1)
            .frame(width: thumbWidth, height: diameter)
            .contentShape(.capsule) // the lens's see-through middle takes the touch too
            .offset(x: position)
            .animation(snap, value: position)
            .offset(x: nudgeX)
            .animation(nudge, value: nudgeX)
            // Sees touch-down even where a sheet holds the drag back until the finger moves.
            .gesture(SwipePressDetector { isPressed = $0 })
            .gesture(
                DragGesture(minimumDistance: 0)
                    .updating($dragOffset) { value, dragState, transaction in
                        transaction.disablesAnimations = true
                        dragState = min(max(value.translation.width, 0), maxX)
                    }
                    .onEnded { value in
                        let offset = min(max(value.translation.width, 0), maxX)
                        let velocity = value.predictedEndLocation.x - value.location.x
                        let percent = maxX > 0 ? offset / maxX : 0
                        guard SwipeControl.shouldCommit(percent: percent, velocity: velocity) else {
                            releaseCount += 1
                            return
                        }
                        onCommit()
                    }
            )
            .disabled(!isNormal)
            // Reduce Motion swaps the thumb by identity at commit and reset, so the park and
            // the return after a send crossfade rather than travel.
            .id(reduceMotion ? isNormal : true)
            .transition(.opacity)
        }
        .animation(reduceMotion ? .easeInOut(duration: SwipeMetrics.reduceMotionFade) : nil, value: isNormal)
        .frame(maxWidth: .infinity, maxHeight: .infinity)
        // A probe of its own, so the progress's animation never reaches the label or thumb.
        .background {
            Color.clear
                .modifier(SwipeProgressReporter(progress: maxX > 0 ? min(max(position / maxX, 0), 1) : 0))
                .animation(reduceMotion ? .easeOut(duration: SwipeMetrics.reduceMotionFade) : snap, value: position)
                .allowsHitTesting(false)
                .accessibilityHidden(true)
        }
        .onChange(of: wantsLift) { _, lift in
            withAnimation(press) { isLifted = lift }
        }
        .sensoryFeedback(SwipeMetrics.pressHaptic, trigger: wantsLift) { wasLifted, lift in
            !wasLifted && lift
        }
        .sensoryFeedback(SwipeMetrics.releaseHaptic, trigger: releaseCount)
        .task {
            for await _ in NotificationCenter.default.notifications(named: .NSProcessInfoPowerStateDidChange) {
                isLowPower = ProcessInfo.processInfo.isLowPowerModeEnabled
            }
        }
        // Each nudge moves the lens, which redraws the label under it, so the loop only runs
        // while the motion does.
        .task(id: motion == .running) {
            guard motion == .running else { return }
            do {
                try await Task.delay(seconds: 3)
                while true {
                    isNudging = true
                    try await Task.delay(milliseconds: 150)
                    isNudging = false
                    try await Task.delay(seconds: 4)
                }
            } catch {
                isNudging = false
            }
        }
    }

    private var loadingLook: SwipeLoadingLook {
        SwipeLoadingLook.resolve(loadsStill: loadsStill, reduceMotion: reduceMotion)
    }

    /// Every swap of the thumb's icon snaps, except a still loading glyph's to the success check.
    private var iconSwap: Animation? {
        state == .success ? loadingLook.checkFade : nil
    }

    private var thumbIcon: some View {
        ZStack {
            switch state {
            case .normal:
                Image.icon(.arrowRight)
                    .iconSize(SwipeMetrics.arrowSize)
                    .foregroundStyle(.textMain)
            case .loading:
                switch loadingLook {
                case .spinner:
                    ButtonStateLabel(text, state: .loading)
                        .tint(.textSecondary)
                case .still:
                    Image.system(.ellipsis)
                        .foregroundStyle(.textSecondary)
                }
            case .success:
                Image.asset(.checkmark)
                    .renderingMode(.template)
                    .foregroundStyle(successTint)
            case .failure:
                Image.icon(.crossMedium)
                    .iconSize(SwipeMetrics.arrowSize)
                    .foregroundStyle(.textMain)
            }
        }
        .animation(iconSwap, value: state)
    }
}

/// How far a ``SwipeControl``'s thumb has travelled along its track, from 0 at rest to 1 at the end,
/// which it holds through loading, success and failure. Read it with `onPreferenceChange` to drive
/// visuals around the control; it follows the finger while dragging and the thumb's own motion after.
public struct SwipeControlProgressKey: PreferenceKey {
    public static let defaultValue: CGFloat = 0

    public static func reduce(value: inout CGFloat, nextValue: () -> CGFloat) {
        value = max(value, nextValue())
    }
}

/// Publishes `progress` as ``SwipeControlProgressKey`` on every frame it animates through, so a
/// reader moves on the thumb's spring rather than jumping to the end value.
private struct SwipeProgressReporter: ViewModifier, Animatable {

    var progress: CGFloat

    nonisolated var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    func body(content: Content) -> some View {
        content.preference(key: SwipeControlProgressKey.self, value: progress)
    }
}

nonisolated private enum Layout {
    static let commitFraction: CGFloat = 0.7
    static let velocityAssistFraction: CGFloat = 0.5
    static let velocityAssistMinimum: CGFloat = 200
}

/// Whether a ``SwipeControl`` below has a send under way, from its commit until its check clears;
/// a tray reads it to hold its X and its drag-down while a payment is out.
struct SwipeControlInFlightKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// Whether a ``SwipeControl`` below holds its tray: its send's action is running, or its last send
/// failed; a tray holds a hand-off to a queued tray until a send succeeds or its X lets it go.
struct SwipeControlHoldsTrayKey: PreferenceKey {
    static let defaultValue = false

    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

#Preview {
    Background(color: .backgroundMain) {
        VStack(spacing: 32) {
            SwipeControl(text: "Swipe to Send") {
                try await Task.delay(seconds: 2)
            }

            SwipeControl(text: "Swipe to Fail") {
                try await Task.delay(seconds: 1)
                throw SwipeControlFailure()
            }

            SwipeControl(text: "Swipe to Send") {
                try await Task.delay(seconds: 1)
            }
            .disabled(true)
        }
        .padding(20)
    }
}
