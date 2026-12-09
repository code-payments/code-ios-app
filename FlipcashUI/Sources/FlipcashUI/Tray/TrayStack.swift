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
/// When the flow queues another tray, the X on the root swaps it in instead: the whole card
/// crossfades and resizes in the same sheet, and ignores taps until it settles. While a swipe's
/// send is out, the X is held at 20% opacity.
public struct TrayStack<Step: Hashable, Page: View>: View {

    private let flow: TrayFlow<Step>
    private let icon: (Step) -> TrayIcon?
    private let headerTitle: (Step) -> String?
    /// Whether the icon was given per step; one icon for the whole flow never swaps.
    private var iconVaries = true
    private let style: TrayStyle
    private let actions: (Step) -> [TrayAction]
    private let page: (Step) -> Page

    @State private var title: String?
    @State private var isSending = false
    /// Set while a tray that just took the old one's place resizes, so a tap meant for the old one
    /// can't land on the new one.
    @State private var isSettling = false

    @Environment(\.dismiss) private var dismiss
    @Environment(\.trayIsDismissable) private var isDismissable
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
    public init(
        flow: TrayFlow<Step>,
        icon: @escaping (Step) -> TrayIcon?,
        headerTitle: @escaping (Step) -> String? = { _ in nil },
        style: TrayStyle = .standard,
        actions: @escaping (Step) -> [TrayAction],
        @ViewBuilder page: @escaping (Step) -> Page
    ) {
        self.flow = flow
        self.icon = icon
        self.headerTitle = headerTitle
        self.style = style
        self.actions = actions
        self.page = page
    }

    public var body: some View {
        VStack(alignment: .leading, spacing: 0) {
            header

            // A page taller than the screen allows, as at accessibility sizes, scrolls between the
            // header and the actions.
            ViewThatFits(in: .vertical) {
                pageRegion
                ScrollView { pageRegion }
                    .scrollBounceBehavior(.basedOnSize)
            }
            .padding(.top, TrayMetrics.iconToTitle)
            // VoiceOver reads the title first, then the actions, then the X.
            .accessibilitySortPriority(3)

            // A tray whose content is its own set of choices has no bar.
            if !actions(flow.current).isEmpty {
                TrayActionBar(
                    actions: actions(flow.current),
                    movesForward: flow.direction == .forward,
                    stepIdentity: TrayStepIdentity(generation: flow.generation, step: flow.current)
                )
                    .padding(.top, TrayMetrics.contentToActions)
                    .accessibilitySortPriority(2)
            }
        }
        .padding(TrayMetrics.padding)
        // Inside the resize animation with the content: outside it, the surface snaps to the new
        // height while the content springs.
        .background { TrayFill(style: style) }
        .animation(TrayMotion.resize.animation, value: flow.path)
        .animation(TrayMotion.resize.animation, value: flow.generation)
        .allowsHitTesting(!isSettling)
        .environment(\.traySendInFlight, isSending)
        .onPreferenceChange(TrayTitleKey.self) { title = $0 }
        .onPreferenceChange(SwipeControlInFlightKey.self) { isSending = $0 }
        .task(id: flow.generation) { await settleAfterSwap() }
        // UI tests find a dialog by its title, and the tray stands in for dialogs.
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier(title ?? headerTitle(flow.current) ?? "Tray")
    }

    private var pageRegion: some View {
        ZStack(alignment: .topLeading) {
            page(flow.current)
                .id(TrayStepIdentity(generation: flow.generation, step: flow.current))
                .transition(pageTransition)
        }
        .frame(maxWidth: .infinity, alignment: .topLeading)
        // Pages fading in and out move with the region as the tray resizes, not on their own.
        .geometryGroup()
    }

    // MARK: - Header

    private var header: some View {
        HStack(alignment: .top, spacing: 0) {
            ZStack(alignment: .topLeading) {
                if let icon = icon(flow.current) {
                    TrayIconView(icon: icon, color: style.iconColor)
                        // The same icon on the next step stays put; only a change swaps it.
                        // A queued tray's icon crossfades in with it.
                        .id(TrayStepIdentity(generation: flow.generation, step: iconVaries ? icon.identity ?? AnyHashable(flow.current) : AnyHashable(0)))
                        .transition(pageTransition)
                } else if let title = headerTitle(flow.current) {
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
                        .id(TrayStepIdentity(generation: flow.generation, step: "title:" + title))
                        .transition(headerTitleTransition)
                }
            }
            // An icon or title fading in or out rides the card's moving top edge with the rest of
            // the header, as the pages do, instead of standing at its own ends of the resize.
            .geometryGroup()
            Spacer(minLength: 0)
            closeButton
        }
    }

    private var closeButton: some View {
        let isVisible = flow.canGoBack || isDismissable
        return ZStack {
            TrayCloseButton(accessibilityLabel: flow.canGoBack ? "Back" : "Close") {
                flow.close { dismiss() }
            }
            .opacity(isVisible ? (isSending ? TrayMetrics.closeSendingOpacity : 1) : 0)
            .disabled(isSending)
            .allowsHitTesting(isVisible)
            .accessibilityHidden(!isVisible)
            // Each queued tray brings its own X, fading in with its page.
            .id(flow.generation)
            .transition(pageTransition)
        }
        .accessibilitySortPriority(1)
    }

    /// Holds taps off a tray that just took the old one's place until its resize settles, then
    /// moves VoiceOver to it.
    private func settleAfterSwap() async {
        guard flow.generation > 0 else { return }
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
    /// Whether the presented tray can be dismissed; set by `.tray(…)`.
    @Entry var trayIsDismissable = true

    /// Whether the tray's swipe has a send out, from its commit until its check clears; a page
    /// disables its own controls, such as a token selector, while it is.
    @Entry public var traySendInFlight = false
}
