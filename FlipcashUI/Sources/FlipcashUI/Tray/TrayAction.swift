//
//  TrayAction.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI

/// One of a tray's actions: its title, its weight, its progress, and what it does.
///
/// A tray holds one or two capsule buttons, side by side with the secondary on the left, or
/// stacked with the primary on top when a title wouldn't fit whole in its half. The right-hand
/// action keeps its place across a flow's steps, and a change of title crossfades in place. A
/// swipe action stands alone in the bar in place of the buttons.
public struct TrayAction {

    /// How an action is weighted against the other action in its tray.
    public enum Role: Hashable, Sendable {
        /// The filled capsule on the right: the action the tray exists for.
        case primary
        /// The quiet capsule on the left: the alternative, such as declining.
        case secondary
        /// The primary's place in a solid red capsule: an action that can't be undone.
        case destructive
        /// A ``SwipeControl`` across the whole bar, for a send that moves money; the X is the only
        /// way out of its tray.
        case swipe
    }

    /// A failed tap the button shows: it shakes, relabels itself, and VoiceOver announces it.
    /// Each new value plays once; the caller clears it when the user tries again.
    public struct Failure: Equatable {
        let id = UUID()
        let title: String
        let announcement: String

        /// Creates a failure that relabels the button `title` and announces `announcement`, both
        /// already localized.
        public init(title: String, announcement: String) {
            self.title = title
            self.announcement = announcement
        }
    }

    /// What the action runs: a tap's closure, or a swipe's send and its completion.
    enum Perform {
        case tap(() -> Void)
        case swipe(retry: SwipeControl.Retry?, action: ThrowingAction, completion: ThrowingAction?)
    }

    let title: String
    let role: Role
    let state: ButtonState
    let isEnabled: Bool
    let failure: Failure?
    let perform: Perform

    /// Creates a button; `state` shows progress through ``ButtonStateLabel`` and disables the
    /// action while it is not `.normal`, and a `failure` shows while `state` is `.normal`.
    public init(
        _ title: String,
        role: Role = .primary,
        state: ButtonState = .normal,
        isEnabled: Bool = true,
        failure: Failure? = nil,
        action: @escaping () -> Void
    ) {
        self.title = title
        // A tap is never a swipe; the swipe has its own initializer.
        self.role = role == .swipe ? .primary : role
        self.state = state
        self.isEnabled = isEnabled
        self.failure = failure
        self.perform = .tap(action)
    }

    /// Creates a swipe that runs `action` on commit and `completion` once its check has shown for
    /// a second; with a `retry`, a ``SwipeControlFailure`` relabels it instead of showing the cross.
    public init(
        swipe title: String,
        retry: SwipeControl.Retry? = nil,
        isEnabled: Bool = true,
        action: @escaping ThrowingAction,
        completion: ThrowingAction? = nil
    ) {
        self.title = title
        self.role = .swipe
        self.state = .normal
        self.isEnabled = isEnabled
        self.failure = nil
        self.perform = .swipe(retry: retry, action: action, completion: completion)
    }

    /// The action's place in the bar, left to right; the primary and the destructive share one,
    /// so a step that swaps them keeps the same capsule.
    var slot: Int {
        switch role {
        case .secondary: 0
        case .primary, .destructive, .swipe: 1
        }
    }

    /// Whether the action takes taps: enabled, and not showing progress.
    var isInteractive: Bool {
        isEnabled && state.isNormal
    }

    /// `actions` in the bar's left-to-right order.
    static func ordered(_ actions: [TrayAction]) -> [TrayAction] {
        actions.sorted { $0.slot < $1.slot }
    }
}

/// A tray's actions side by side at equal widths, the secondary on the left, or stacked full
/// width, the primary on top, when a title wouldn't fit whole beside the other. A swipe takes the
/// whole bar.
struct TrayActionBar: View {

    let actions: [TrayAction]

    /// Whether the flow last moved forward; a step back reverses the title's rise.
    var movesForward = true

    /// The tray step showing the bar; a swipe starts at rest on each new one.
    var stepIdentity: AnyHashable = 0

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    var body: some View {
        if let swipe = actions.first(where: { $0.role == .swipe }) {
            swipeControl(for: swipe)
        } else {
            TrayActionLayout(spacing: TrayMetrics.actionGap) {
                ForEach(TrayAction.ordered(actions), id: \.slot) { action in
                    TrayActionButton(action: action, movesForward: movesForward)
                        .transition(.opacity)
                }
            }
            .preference(key: TrayActionInFlightKey.self, value: actions.contains { !$0.state.isNormal })
        }
    }

    @ViewBuilder
    private func swipeControl(for swipe: TrayAction) -> some View {
        switch swipe.perform {
        case .swipe(let retry, let action, let completion):
            SwipeControl(text: swipe.title, retry: retry, action: action, completion: completion)
                .disabled(!swipe.isEnabled)
                .id(stepIdentity)
                .transition(.opacity)
        case .tap(let action):
            // Unreachable: only the swipe initializer makes a swipe.
            TrayActionButton(action: TrayAction(swipe.title, action: action), movesForward: movesForward)
        }
    }
}

/// One capsule button of the bar, with the shake, red wash and announcement of its failure.
private struct TrayActionButton: View {

    let action: TrayAction
    let movesForward: Bool

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.colorScheme) private var colorScheme
    @Environment(\.trayPrimaryColorScheme) private var primaryColorScheme

    @State private var shakePhase: Double = 0
    @State private var isWashed = false

    var body: some View {
        Button(action: tap) {
            label
        }
        .buttonStyle(TrayButtonStyle(role: action.role, isWashed: isWashed, edge: edge))
        .environment(\.colorScheme, scheme)
        .disabled(!action.isInteractive)
        .modifier(SwipeShake(phase: shakePhase, distance: SwipeMetrics.shakeDistance, count: SwipeMetrics.shakeCount))
        .sensoryFeedback(.error, trigger: action.failure) { _, failure in failure != nil }
        .task(id: action.failure) { await play(action.failure) }
    }

    private var scheme: ColorScheme {
        switch action.role {
        case .primary: primaryColorScheme ?? colorScheme
        case .secondary, .destructive, .swipe: colorScheme
        }
    }

    private var edge: ColorScheme? {
        TrayButtonStyle.edge(for: action.role, primary: primaryColorScheme, tray: colorScheme)
    }

    private func tap() {
        if case .tap(let run) = action.perform {
            stopShake()
            run()
        }
    }

    /// Plays a new failure: the shake (skipped under Reduce Motion), the wash and the announcement.
    private func play(_ failure: TrayAction.Failure?) async {
        guard let failure else {
            stopShake()
            isWashed = false
            return
        }
        AccessibilityNotification.Announcement(failure.announcement).post()
        if !reduceMotion {
            withAnimation(.linear(duration: SwipeMetrics.shakeDuration)) {
                shakePhase += 1
            }
        }
        withAnimation(.easeOut(duration: SwipeMetrics.failureTintFade)) { isWashed = true }
        try? await Task.sleep(for: .seconds(SwipeMetrics.failureHold))
        withAnimation(.easeOut(duration: SwipeMetrics.failureTintFade)) { isWashed = false }
    }

    /// Settles a shake still playing, as a tap on Try Again does.
    private func stopShake() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            shakePhase += 1
        }
    }

    @ViewBuilder
    private var label: some View {
        switch action.state {
        case .normal:
            ZStack {
                // Keeps the wider of the two titles' widths, so a failure never resizes the bar.
                if let failure = action.failure {
                    Text(failure.title)
                        .lineLimit(1)
                        .hidden()
                        .accessibilityHidden(true)
                    Text(action.title)
                        .lineLimit(1)
                        .hidden()
                        .accessibilityHidden(true)
                }
                Text(action.failure?.title ?? action.title)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                    .id(action.failure?.title ?? action.title)
                    .transition(titleTransition)
            }
        case .loading, .success, .successText:
            ZStack {
                // Keeps the title's width, so progress doesn't unstack a bar the title stacked.
                Text(action.title)
                    .lineLimit(1)
                    .hidden()
                    .accessibilityHidden(true)
                ButtonStateLabel(action.title, state: action.state)
            }
        }
    }

    // Old and new titles overlap in place: the old clears while the new lands in the same spot, so
    // the capsule never reads as empty.
    private var titleTransition: AnyTransition {
        let moves = !reduceMotion
        let sign: CGFloat = (movesForward || !TrayMotion.labelFollowsDirection) ? 1 : -1
        let rise = moves ? TrayMotion.labelRise * sign : 0
        let blur = moves ? TrayMotion.labelBlur : 0
        let scale = moves ? TrayMotion.labelScale : 1
        return .trayFade(
            insertion: TrayFade(opacity: 0, blur: blur, scale: scale, offset: rise),
            insertionAnimation: TrayMotion.labelIn.animation.delay(TrayMotion.labelInDelay),
            removal: TrayFade(opacity: 0, blur: blur, scale: scale, offset: -rise),
            removalAnimation: TrayMotion.labelOut.animation
        )
    }
}

/// Lays the bar's buttons, given left to right, side by side at equal widths when every one fits
/// whole in its share, and otherwise stacked full width with the last, the primary, on top.
private struct TrayActionLayout: Layout {

    let spacing: CGFloat

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        guard !subviews.isEmpty else { return .zero }
        let width = proposal.width.flatMap { $0.isFinite ? $0 : nil } ?? sideBySideWidth(subviews)
        if fitsSideBySide(subviews, in: width) {
            let share = self.share(of: width, among: subviews)
            let height = subviews.map { $0.sizeThatFits(ProposedViewSize(width: share, height: nil)).height }.max() ?? 0
            return CGSize(width: width, height: height)
        }
        let heights = subviews.map { $0.sizeThatFits(ProposedViewSize(width: width, height: nil)).height }
        return CGSize(width: width, height: heights.reduce(0, +) + gaps(subviews))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        guard !subviews.isEmpty else { return }
        if fitsSideBySide(subviews, in: bounds.width) {
            let share = self.share(of: bounds.width, among: subviews)
            var x = bounds.minX
            for subview in subviews {
                subview.place(at: CGPoint(x: x, y: bounds.midY), anchor: .leading, proposal: ProposedViewSize(width: share, height: bounds.height))
                x += share + spacing
            }
        } else {
            var y = bounds.minY
            for subview in subviews.reversed() {
                let height = subview.sizeThatFits(ProposedViewSize(width: bounds.width, height: nil)).height
                subview.place(at: CGPoint(x: bounds.minX, y: y), proposal: ProposedViewSize(width: bounds.width, height: height))
                y += height + spacing
            }
        }
    }

    /// The width that keeps every title whole at equal shares: the widest button's ideal width
    /// for each.
    private func sideBySideWidth(_ subviews: Subviews) -> CGFloat {
        let widest = subviews.map { $0.sizeThatFits(.unspecified).width }.max() ?? 0
        return widest * CGFloat(subviews.count) + gaps(subviews)
    }

    private func fitsSideBySide(_ subviews: Subviews, in width: CGFloat) -> Bool {
        sideBySideWidth(subviews) <= width
    }

    private func share(of width: CGFloat, among subviews: Subviews) -> CGFloat {
        (width - gaps(subviews)) / CGFloat(subviews.count)
    }

    private func gaps(_ subviews: Subviews) -> CGFloat {
        spacing * CGFloat(max(subviews.count - 1, 0))
    }
}

/// The tray's capsule: the action fill and label for the primary, solid red with a white label for
/// the destructive, and the control fill for the secondary, with an optional separator edge.
struct TrayButtonStyle: ButtonStyle {

    let role: TrayAction.Role
    /// Whether the capsule shows the red wash of a failure.
    var isWashed = false
    /// The appearance the capsule's separator edge resolves in; nil draws no edge.
    var edge: ColorScheme? = nil

    /// The appearance a capsule's edge resolves in: the tray's own, for a primary drawn in the other
    /// appearance, so a white capsule keeps an edge on a light tray; nil, drawing none, otherwise.
    nonisolated static func edge(for role: TrayAction.Role, primary: ColorScheme?, tray: ColorScheme) -> ColorScheme? {
        switch role {
        case .primary: primary.flatMap { $0 == tray ? nil : tray }
        case .secondary, .destructive, .swipe: nil
        }
    }

    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    func makeBody(configuration: Configuration) -> some View {
        let press = TrayMetrics.actionPress.resolved(reduceMotion: reduceMotion)
        let isPressed = configuration.isPressed
        return configuration.label
            // SF Pro until type tokens are decided (Phase 2).
            .font(.system(size: TrayMetrics.scaled(TrayMetrics.actionSize, .callout, dynamicTypeSize), weight: .semibold))
            .foregroundStyle(foreground)
            .padding(.horizontal, 16)
            .frame(maxWidth: .infinity, minHeight: TrayMetrics.actionHeight)
            .background {
                // The wash sits under the label so the title keeps its contrast.
                ZStack {
                    Capsule().fill(fill)
                    Capsule().fill(Color.bannerError.opacity(isWashed ? SwipeMetrics.failureTint : 0))
                    if let edge {
                        Capsule()
                            .strokeBorder(Color.rowSeparator, lineWidth: 1)
                            .environment(\.colorScheme, edge)
                    }
                }
            }
            .contentShape(Capsule())
            .animation(Metrics.buttonPressAnimation) { view in
                view
                    .scaleEffect(press == .scale && isPressed ? TrayMetrics.actionPressScale : 1)
                    .opacity(press == .dim && isPressed ? TrayMetrics.actionPressDim : 1)
            }
    }

    private var foreground: Color {
        guard isEnabled else { return .textMain.opacity(0.2) }
        switch role {
        case .primary, .swipe: return .textAction
        case .destructive: return TrayMetrics.destructiveLabel
        case .secondary: return .textMain
        }
    }

    private var fill: Color {
        switch role {
        case .primary, .swipe: isEnabled ? .action : .action.opacity(0.1)
        case .destructive: isEnabled ? .bannerError : .bannerError.opacity(0.1)
        case .secondary: .actionSecondary
        }
    }
}
