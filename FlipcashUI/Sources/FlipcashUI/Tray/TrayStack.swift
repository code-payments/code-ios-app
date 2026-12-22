//
//  TrayStack.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI

/// A multi-step tray: the card around the page for its flow's current step, with the icon, the
/// X and the actions.
///
/// Only the page swaps between steps, blur-crossfading in place, while the card resizes on one
/// spring with its content and actions, so the actions hold still on screen. The X goes back a
/// step from the second step on and dismisses on the root, where it is hidden for a tray
/// presented with `isDismissable: false`.
///
/// When the flow queues another tray, the X on the root or a finished send hands off to it: in a
/// `.tray(…)` sheet, the sheet slides off with this tray as a dismiss does and comes back up with
/// the next as a present does, so the two are never on screen together, and a hand-off waits for a
/// swipe's running action to return. Outside one, the whole card crossfades and resizes in place,
/// and ignores taps until it settles. While a swipe's send is out, the X is held at 20% opacity.
public struct TrayStack<Step: Hashable, Page: View>: View {

    private let flow: TrayFlow<Step>
    private let icon: (Step) -> TrayIcon?
    private let headerTitle: (Step) -> String?
    /// Whether the icon was given per step; one icon for the whole flow never swaps.
    private var iconVaries = true
    private let style: TrayStyle
    private let actions: (Step) -> [TrayAction]
    private let page: (Step) -> Page
    /// Whether a step brings the keyboard up, for a tray that says; nil for one that doesn't.
    private let expectsKeyboard: ((Step) -> Bool)?
    /// Which steps share one page, for a tray that says; nil gives each step its own.
    private let pageIdentity: ((Step) -> AnyHashable)?

    @State private var title: String?
    @State private var isSending = false
    /// Whether a swipe's send is running or failed, which holds a hand-off to a queued tray.
    @State private var isHeldBySend = false
    @State private var handOff: TrayHandOff<Step>
    /// Set while a tray that just took the old one's place resizes, so a tap meant for the old one
    /// can't land on the new one.
    @State private var isSettling = false
    /// Whether the step last on screen brought the keyboard up.
    @State private var keyboardWasExpected = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.trayIsDismissable) private var isDismissable
    @Environment(\.trayShowsCloseWithSecondary) private var showsCloseWithSecondary
    @Environment(\.traySheetCycle) private var cycle
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Creates a tray for `flow`, with `actions` and a `page` (a ``TrayPage``) for each step.
    public init(
        flow: TrayFlow<Step>,
        icon: TrayIcon? = nil,
        style: TrayStyle = .standard,
        actions: @escaping (Step) -> [TrayAction],
        @ViewBuilder page: @escaping (Step) -> Page
    ) {
        self.init(flow: flow, icon: { _ in icon }, headerTitle: { _ in nil }, style: style, actions: actions, page: page)
        iconVaries = false
    }

    /// Creates a tray whose icon can change or drop away per step, such as a keypad step that
    /// needs the height; a change of icon crossfades with the page, and no icon closes its space.
    /// A step with no icon and a `headerTitle` shows that title in the icon's corner, level with
    /// the X, over a page made with ``TrayPage/init(content:)``.
    ///
    /// A tray with a step whose page takes the keyboard as it shows says which with
    /// `expectsKeyboard`. In a floating `.tray(…)` sheet its card then runs down under the
    /// keyboard and resizes with it on the keyboard's own spring, instead of riding above it.
    ///
    /// Steps that `pageIdentity` maps to the same value share one page: moving between them keeps
    /// its views and changes their layout in place, on the tray's resize, instead of crossfading
    /// to a new page. Their `page` must build the same view for each of them. The header and the
    /// actions still change per step.
    public init(
        flow: TrayFlow<Step>,
        icon: @escaping (Step) -> TrayIcon?,
        headerTitle: @escaping (Step) -> String? = { _ in nil },
        style: TrayStyle = .standard,
        expectsKeyboard: ((Step) -> Bool)? = nil,
        pageIdentity: ((Step) -> AnyHashable)? = nil,
        actions: @escaping (Step) -> [TrayAction],
        @ViewBuilder page: @escaping (Step) -> Page
    ) {
        self.flow = flow
        self._handOff = State(initialValue: TrayHandOff(flow: flow))
        self.icon = icon
        self.headerTitle = headerTitle
        self.style = style
        self.actions = actions
        self.page = page
        self.expectsKeyboard = expectsKeyboard
        self.pageIdentity = pageIdentity
    }

    /// The card a floating sheet's host draws and resizes for a tray that declares its keyboard
    /// steps, or nil where the tray draws its own.
    private func keyboardCard(at step: Step) -> TrayKeyboardCard? {
        guard let expectsKeyboard, cycle != nil, #available(iOS 26, *) else { return nil }
        return TrayKeyboardCard(style: style, expectsKeyboard: expectsKeyboard(step))
    }

    /// The tray on screen: in a sheet, the outgoing tray until its hand-off swaps the next one in.
    private var shown: TrayFlowFrame<Step> {
        cycle == nil ? TrayFlowFrame(flow) : handOff.frame(of: flow)
    }

    public var body: some View {
        let shown = shown
        let currentActions = actions(shown.current)
        let currentIcon = icon(shown.current)
        let currentHeaderTitle = headerTitle(shown.current)
        let closeVisible = Self.showsCloseButton(
            canGoBack: shown.canGoBack,
            isDismissable: isDismissable,
            actions: currentActions,
            alongsideSecondary: showsCloseWithSecondary
        )
        let showsHeader = currentIcon != nil || currentHeaderTitle != nil || closeVisible
        let keyboardCard = keyboardCard(at: shown.current)
        let expectsKeyboard = keyboardCard?.expectsKeyboard ?? false
        // A step that brings the keyboard up or sends it away resizes on the keyboard's spring,
        // as its sheet does, so the keyboard can't pass the actions.
        let resize = expectsKeyboard != keyboardWasExpected ? TrayMotion.keyboardShow : TrayMotion.resize
        return VStack(alignment: .leading, spacing: 0) {
            if showsHeader {
                header(
                    shown: shown,
                    icon: currentIcon,
                    headerTitle: currentHeaderTitle,
                    closeVisible: closeVisible,
                    actions: currentActions
                )
            }

            TrayFittingPage(hasKeyboardSteps: self.expectsKeyboard != nil) { pageRegion }
            .padding(.top, showsHeader ? TrayMetrics.iconToTitle : 0)
            // VoiceOver reads the title first, then the actions, then the X.
            .accessibilitySortPriority(3)

            // A tray whose content is its own set of choices has no bar.
            if !currentActions.isEmpty {
                TrayActionBar(
                    actions: currentActions,
                    movesForward: shown.direction == .forward,
                    stepIdentity: TrayStepIdentity(generation: shown.generation, step: shown.current)
                )
                    .padding(.top, TrayMetrics.contentToActions)
                    .accessibilitySortPriority(2)
            }
        }
        // A hand-off swaps the whole tray while the sheet is off screen, with none of the in-tray
        // transitions; in place, the pages and chrome crossfade by their own identities.
        .id(cycle == nil ? 0 : shown.generation)
        .padding(TrayMetrics.padding)
        // Inside the resize animation with the content: outside it, the surface snaps to the new
        // height while the content springs.
        .background {
            if keyboardCard == nil { TrayFill(style: style) }
        }
        .preference(key: TrayKeyboardCardKey.self, value: keyboardCard)
        .animation(resize.animation, value: shown.path)
        .animation(TrayMotion.resize.animation, value: shown.generation)
        .onChange(of: expectsKeyboard, initial: true) { keyboardWasExpected = expectsKeyboard }
        .allowsHitTesting(!isSettling)
        .environment(\.traySendInFlight, isSending)
        .onPreferenceChange(TrayTitleKey.self) { title = $0 }
        .onPreferenceChange(SwipeControlInFlightKey.self) { isSending = $0 }
        .onPreferenceChange(SwipeControlHoldsTrayKey.self) { isHeldBySend = $0 }
        .onChange(of: flow.generation) { handOffIfQueued() }
        .onChange(of: isHeldBySend) {
            handOff.isHeldBySend = isHeldBySend
            handOffIfQueued()
        }
        .task(id: shown.generation) { await settleAfterSwap() }
        // UI tests find a dialog by its title, and the tray stands in for dialogs.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(title ?? headerTitle(shown.current) ?? "Tray")
    }

    private var pageRegion: some View {
        ZStack(alignment: .topLeading) {
            page(shown.current)
                .id(TrayStepIdentity(generation: shown.generation, step: pageIdentity?(shown.current) ?? AnyHashable(shown.current)))
                .transition(pageTransition)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        // Pages fading in and out move with the region as the tray resizes, not on their own.
        .geometryGroup()
    }

    // MARK: - Header

    /// Whether the top-right close/back control shows for a step: always on pushed steps, and on
    /// the root step only when the tray is dismissable and does not already offer a secondary
    /// button (such as Cancel or Don't Share) in its action bar, unless `alongsideSecondary` asks
    /// for it there too.
    public static func showsCloseButton(
        canGoBack: Bool,
        isDismissable: Bool,
        actions: [TrayAction],
        alongsideSecondary: Bool = false
    ) -> Bool {
        if canGoBack { return true }
        guard isDismissable else { return false }
        if alongsideSecondary { return true }
        return !actions.contains { $0.role == .secondary }
    }

    private func header(
        shown: TrayFlowFrame<Step>,
        icon currentIcon: TrayIcon?,
        headerTitle currentHeaderTitle: String?,
        closeVisible: Bool,
        actions currentActions: [TrayAction]
    ) -> some View {
        HStack(alignment: .top, spacing: 0) {
            ZStack(alignment: .topLeading) {
                if let icon = currentIcon {
                    TrayIconView(icon: icon, color: style.iconColor)
                        // The same icon on the next step stays put; only a change swaps it.
                        // A queued tray's icon crossfades in with it.
                        .id(TrayStepIdentity(generation: shown.generation, step: iconVaries ? icon.identity ?? AnyHashable(shown.current) : AnyHashable(0)))
                        .transition(pageTransition)
                } else if let title = currentHeaderTitle {
                    Text(title)
                        // SF Pro until type tokens are decided (Phase 2).
                        .font(.system(size: TrayMetrics.scaled(TrayMetrics.headerTitleSize, .headline, dynamicTypeSize), weight: TrayMetrics.titleWeight))
                        .tracking(TrayMetrics.titleTracking)
                        .foregroundStyle(Color.textMain)
                        // Wraps rather than truncating once the text grows past the default size.
                        .lineLimit(dynamicTypeSize > .large ? nil : 1)
                        .frame(minHeight: TrayMetrics.closeSize, alignment: .leading)
                        .accessibilityAddTraits(.isHeader)
                        // The same title on the next step stays put; a new one crossfades in place.
                        .id(TrayStepIdentity(generation: shown.generation, step: "title:" + title))
                        .transition(headerTitleTransition)
                }
            }
            // An icon or title fading in or out rides the card's moving top edge with the rest of
            // the header, as the pages do, instead of standing at its own ends of the resize.
            .geometryGroup()
            Spacer(minLength: 0)
            closeButton(shown: shown, isVisible: closeVisible, actions: currentActions)
        }
    }

    private func closeButton(
        shown: TrayFlowFrame<Step>,
        isVisible: Bool,
        actions currentActions: [TrayAction]
    ) -> some View {
        let isBusy = isSending || currentActions.contains { !$0.state.isNormal }
        return ZStack {
            TrayCloseButton(accessibilityLabel: shown.canGoBack ? "Back" : "Close") {
                handOff.close(flow, cycle: cycle, reduceMotion: reduceMotion) { dismiss() }
            }
            .opacity(isVisible ? (isBusy ? TrayMetrics.closeSendingOpacity : 1) : 0)
            .disabled(isBusy)
            .allowsHitTesting(isVisible)
            .accessibilityHidden(!isVisible)
            // Each queued tray brings its own X, fading in with its page.
            .id(shown.generation)
            .transition(pageTransition)
        }
        .accessibilitySortPriority(1)
    }

    /// In a sheet, starts the hand-off to a queued tray, which waits for a running action.
    private func handOffIfQueued() {
        guard let cycle else { return }
        handOff.advance(flow, cycle: cycle, reduceMotion: reduceMotion)
    }

    /// Holds taps off a tray that just took the old one's place in place until its resize settles,
    /// then moves VoiceOver to it. A sheet's hand-off does both itself.
    private func settleAfterSwap() async {
        guard cycle == nil, flow.generation > 0 else { return }
        isSettling = true
        try? await Task.sleep(for: .seconds(TrayMotion.resize.spring.settlingDuration))
        isSettling = false
        AccessibilityNotification.ScreenChanged(nil).post()
    }

    // MARK: - Transitions

    /// A header title swaps by fading alone, on the page's timing, so it reads as the same line.
    private var headerTitleTransition: AnyTransition {
        .trayFade(
            insertion: TrayFade(opacity: 0, blur: 0, scale: 1),
            insertionAnimation: TrayMotion.contentIn.animation.delay(TrayMotion.contentInDelay),
            removal: TrayFade(opacity: 0, blur: 0, scale: 1),
            removalAnimation: TrayMotion.contentOut.animation
        )
    }

    // Reduce Motion keeps the fade and drops the blur and scale.
    private var pageTransition: AnyTransition {
        let blur = reduceMotion ? 0 : TrayMotion.pageBlur
        let scales = TrayMotion.pageScales && !reduceMotion
        return .trayFade(
            insertion: TrayFade(opacity: 0, blur: blur, scale: scales ? TrayMotion.pageScaleIn : 1),
            insertionAnimation: TrayMotion.contentIn.animation.delay(TrayMotion.contentInDelay),
            removal: TrayFade(opacity: 0, blur: blur, scale: scales ? TrayMotion.pageScaleOut : 1, collapses: true),
            removalAnimation: TrayMotion.contentOut.animation
        )
    }
}

/// A single-step tray: an optional icon, the X, a title and message, optional content, and one
/// or two actions.
public struct Tray<Content: View>: View {

    private let title: String
    private let message: String?
    private let icon: TrayIcon?
    private let style: TrayStyle
    private let actions: [TrayAction]
    private let content: Content?

    @State private var flow = TrayFlow(root: SingleStep.only)

    /// Creates a tray with `content` under the title and message, localizing literal copy.
    public init(
        title: LocalizedStringResource,
        message: LocalizedStringResource? = nil,
        icon: TrayIcon? = nil,
        style: TrayStyle = .standard,
        actions: [TrayAction],
        @ViewBuilder content: () -> Content
    ) {
        self.init(title: String(localized: title), message: message.map { String(localized: $0) }, icon: icon, style: style, actions: actions, content: content())
    }

    /// Creates a tray with `content` under a title and message that are already localized.
    @_disfavoredOverload
    public init(
        title: String,
        message: String? = nil,
        icon: TrayIcon? = nil,
        style: TrayStyle = .standard,
        actions: [TrayAction],
        @ViewBuilder content: () -> Content
    ) {
        self.init(title: title, message: message, icon: icon, style: style, actions: actions, content: content())
    }

    /// Creates a tray whose content may be absent.
    private init(title: String, message: String?, icon: TrayIcon?, style: TrayStyle, actions: [TrayAction], content: Content?) {
        self.title = title
        self.message = message
        self.icon = icon
        self.style = style
        self.actions = actions
        self.content = content
    }

    public var body: some View {
        TrayStack(flow: flow, icon: { _ in icon }, style: style, actions: { _ in actions }) { _ in
            TrayPage(title: title, message: message, content: content)
        }
    }

    private enum SingleStep: Hashable {
        case only
    }
}

extension Tray where Content == EmptyView {

    /// Creates a tray of a title, an optional message and its actions, localizing literal copy.
    public init(
        title: LocalizedStringResource,
        message: LocalizedStringResource? = nil,
        icon: TrayIcon? = nil,
        style: TrayStyle = .standard,
        actions: [TrayAction]
    ) {
        self.init(title: String(localized: title), message: message.map { String(localized: $0) }, icon: icon, style: style, actions: actions, content: nil)
    }

    /// Creates a tray of a title and an optional message that are already localized, and its
    /// actions.
    @_disfavoredOverload
    public init(
        title: String,
        message: String? = nil,
        icon: TrayIcon? = nil,
        style: TrayStyle = .standard,
        actions: [TrayAction]
    ) {
        self.init(title: title, message: message, icon: icon, style: style, actions: actions, content: nil)
    }
}

/// One tray's step: the same step in a later queued tray is a new page, so its state starts over.
struct TrayStepIdentity<Step: Hashable>: Hashable {
    let generation: Int
    let step: Step
}

extension EnvironmentValues {
    /// Whether the presented tray can be dismissed; set by `.tray(…)`. A tray's content can turn it
    /// off for a step that must not be closed, which also hides the root step's X.
    @Entry public var trayIsDismissable = true

    /// Whether the root step shows its X even beside a secondary action; set by `.tray(item:…)`
    /// for an item that asks for it.
    @Entry var trayShowsCloseWithSecondary = false

    /// Whether the tray's swipe has a send out, from its commit until its check clears; a page
    /// disables its own controls, such as a token selector, while it is.
    @Entry public var traySendInFlight = false
}
