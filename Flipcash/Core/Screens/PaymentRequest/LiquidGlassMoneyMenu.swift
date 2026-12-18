//
//  LiquidGlassMoneyMenu.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashUI

/// What the money menu offers.
enum GlassMoneyAction {
    case request
    case send
}

/// The money menu: the `$` glass stretches tall, lifts and narrows on its way to the Request and
/// Send panel, then settles, so it reads as liquid rather than a box resizing.
///
/// Place it over the whole screen: it pins the `$` to its bottom-trailing corner and closes on a tap
/// anywhere outside the open panel.
@available(iOS 26, *)
struct LiquidGlassMoneyMenu: View {

    /// Whether the panel is open; the menu animates every change to it.
    @Binding var isOpen: Bool
    /// The currency symbol the closed button shows.
    var symbol = "$"
    /// The closed button's diameter.
    var buttonSize: CGFloat = 50
    /// Where the closed button sits inside the menu's area, from its bottom-trailing corner.
    var buttonInsets = EdgeInsets()
    /// Whether Send can be picked; greyed out when nobody else is in the group.
    var canSend = true
    /// Opens with the open spring as soon as the menu appears, for a menu shown by another button.
    var opensOnAppear = false
    /// Runs once a close has finished animating.
    var onClosed: () -> Void = {}
    /// Runs with the row picked, as the menu starts closing.
    let onPick: (GlassMoneyAction) -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @AccessibilityFocusState private var focusesRequest: Bool

    /// The rows take taps only once they're drawn, so a quick second tap on the `$` can't land on Send.
    @State private var rowsLive = false

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            if isOpen {
                Color.clear
                    .contentShape(.rect)
                    .onTapGesture { setOpen(false) }
                    .accessibilityHidden(true)
            }

            LiquidGlass(
                progress: isOpen ? 1 : 0,
                labelSize: CGSize(width: buttonSize, height: buttonSize),
                cornerRadius: Metrics.panelRadius,
                // Reduce Motion keeps the morph and the crossfade, and drops the lift and the squash.
                lift: reduceMotion ? 0 : Motion.lift,
                narrow: reduceMotion ? 0 : Motion.narrow,
                stretch: reduceMotion ? 0 : Motion.stretch,
                blur: Motion.blur,
                scalesContent: !reduceMotion
            ) {
                rows
                    .allowsHitTesting(rowsLive)
                    // VoiceOver stays inside the open panel rather than walking the transcript under it.
                    .accessibilityElement(children: .contain)
                    .accessibilityAddTraits(.isModal)
            } label: {
                // The composer's Send Cash button: white `$` on blue, over the glass.
                Text(verbatim: symbol)
                    .font(.appTextXL)
                    .foregroundStyle(.white)
                    .frame(width: buttonSize, height: buttonSize)
                    .background(Circle().fill(Color.blue))
                    .accessibilityHidden(true)
            }
            .padding(buttonInsets)

            // The `$`'s tap target stays put at its resting spot: the drawn `$` rides the glass and
            // is faded out mid-close, so a tap there right after closing would otherwise land on nothing.
            Button { setOpen(true) } label: {
                Color.clear
                    .frame(width: buttonSize, height: buttonSize)
                    .contentShape(Circle())
            }
            .buttonStyle(.plain)
            .accessibilityLabel("Send Cash")
            .allowsHitTesting(!isOpen)
            .accessibilityHidden(isOpen)
            .padding(buttonInsets)
        }
        .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .bottomTrailing)
        .sensoryFeedback(.impact(weight: .light), trigger: isOpen)
        .task(id: isOpen) {
            rowsLive = false
            guard isOpen else { return }
            // A designed hold: the rows wait until they've faded in far enough to be seen.
            try? await Task.sleep(for: .seconds(Motion.open.duration * 0.6))
            rowsLive = isOpen
            focusesRequest = isOpen
        }
        .onAppear {
            if opensOnAppear { setOpen(true) }
        }
        .accessibilityAction(.escape) { setOpen(false) }
        .accessibilityIdentifier("money-menu")
    }

    private var rows: some View {
        VStack(spacing: 0) {
            row("Request", icon: .arrowDownLeft, identifier: "money-menu-request") { pick(.request) }
                .accessibilityFocused($focusesRequest)
            row("Send", icon: .arrowUpRight, identifier: "money-menu-send") { pick(.send) }
                .disabled(!canSend)
        }
        .padding(Metrics.panelPadding)
        .frame(width: Metrics.panelWidth)
    }

    private func row(_ title: LocalizedStringKey, icon: Icon, identifier: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack(spacing: 14) {
                Image.icon(icon)
                    .iconSize(20)
                    .frame(width: 40, height: 40)
                    .background(Color.fillControl, in: .circle)
                    .accessibilityHidden(true)
                Text(title)
                    .font(.appTextMenu)
                    .lineLimit(1)
                    .minimumScaleFactor(0.8)
                Spacer(minLength: 0)
            }
            .foregroundStyle(Color.textMain)
            .padding(.leading, 14)
            .padding(.trailing, 24)
            .frame(minHeight: Metrics.rowHeight)
            .contentShape(.rect)
        }
        .buttonStyle(LiquidRowStyle())
        .accessibilityIdentifier(identifier)
    }

    private func pick(_ action: GlassMoneyAction) {
        setOpen(false)
        onPick(action)
    }

    private func setOpen(_ open: Bool) {
        withAnimation(.spring(open ? Motion.open : Motion.close), completionCriteria: .removed) {
            isOpen = open
        } completion: {
            // Waits for the spring to come fully to rest, so the `$` it hands back to matches exactly.
            // A tap on the `$` mid-close reopens it; that close's completion must not end the menu.
            if !open, !isOpen { onClosed() }
        }
    }

    private enum Metrics {
        static let panelWidth: CGFloat = 240
        static let panelPadding: CGFloat = 10
        static let panelRadius: CGFloat = 32
        static let rowHeight: CGFloat = 60
    }

    /// The menu's feel, tuned on device.
    private enum Motion {
        static let open = Spring(duration: 0.29, bounce: 0)
        static let close = Spring(duration: 0.45, bounce: 0)
        /// How far the glass rises half-way through, in points.
        static let lift: CGFloat = 30
        /// How much narrower the glass gets half-way through, as a fraction of its width.
        static let narrow: CGFloat = 0.25
        /// How much taller the glass gets half-way through, as a fraction of its height.
        static let stretch: CGFloat = 0.15
        /// The blur on the crossfading `$` and rows half-way through, in points.
        static let blur: CGFloat = 12
    }
}

/// One glass shape that SwiftUI interpolates through `progress` frame by frame: the size goes from
/// the label's to the content's, the label fades out over the first 35% and the content in over the
/// rest, and mid-way the glass narrows, stretches and lifts before settling.
@available(iOS 26, *)
private struct LiquidGlass<Content: View, Label: View>: View, Animatable {

    var progress: CGFloat
    var labelSize: CGSize
    var cornerRadius: CGFloat
    var lift: CGFloat
    var narrow: CGFloat
    var stretch: CGFloat
    var blur: CGFloat
    /// Whether the content grows from the label's size; off for Reduce Motion, which only crossfades it.
    var scalesContent: Bool
    @ViewBuilder var content: Content
    @ViewBuilder var label: Label

    @State private var contentSize: CGSize = .zero

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    var body: some View {
        ZStack(alignment: .bottomTrailing) {
            content
                .compositingGroup()
                .scaleEffect(contentScale, anchor: .bottomTrailing)
                .blur(radius: blur * midway)
                .opacity(contentOpacity)
                .onGeometryChange(for: CGSize.self) { $0.size } action: { contentSize = $0 }
                .fixedSize()
                .frame(
                    width: labelSize.width + (contentSize.width - labelSize.width) * contentOpacity,
                    height: labelSize.height + (contentSize.height - labelSize.height) * contentOpacity,
                    alignment: .bottomTrailing
                )

            label
                .compositingGroup()
                .blur(radius: blur * midway)
                .opacity(1 - labelOpacity)
                .frame(width: labelSize.width, height: labelSize.height)
        }
        .compositingGroup()
        .clipShape(.rect(cornerRadius: radius, style: .continuous))
        // The glass is a layer behind, not around, the `$` and rows: glass lightens what it holds,
        // which left this `$` a paler blue than the composer's it hands back to.
        .background {
            Color.clear.glassEffect(.regular.interactive(), in: .rect(cornerRadius: radius, style: .continuous))
        }
        .scaleEffect(x: 1 - midway * narrow, y: 1 + midway * stretch, anchor: .bottomTrailing)
        .offset(y: -lift * midway)
    }

    /// A circle while closed, easing to the panel's radius as it opens.
    private var radius: CGFloat {
        let closed = labelSize.height / 2
        return closed + (cornerRadius - closed) * progress
    }

    private var labelOpacity: CGFloat { min(progress / 0.35, 1) }

    private var contentOpacity: CGFloat { max(progress - 0.35, 0) / 0.65 }

    /// From "fits inside the label" at 0 to full size at 1.
    private var contentScale: CGFloat {
        guard scalesContent, contentSize.width > 0, contentSize.height > 0 else { return 1 }
        let fit = min(labelSize.width / contentSize.width, labelSize.height / contentSize.height)
        return fit + (1 - fit) * progress
    }

    /// 0 at both ends, 1 half-way: drives the blur, the stretch and the lift.
    private var midway: CGFloat {
        progress > 0.5 ? (1 - progress) / 0.5 : progress / 0.5
    }
}

/// A pressed row sits on the selected fill; the selection snaps rather than fades.
private struct LiquidRowStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .opacity(isEnabled ? 1 : 0.4)
            .background(configuration.isPressed ? Color.fillSelected : .clear, in: .rect(cornerRadius: 22))
    }
}

/// The money menu laid over a whole screen with its closed button on `anchor`, a button drawn
/// elsewhere (the composer's `$`), so the menu reads as that button opening. It opens on appear.
@available(iOS 26, *)
struct AnchoredMoneyMenu: View {

    /// The button's frame in the global coordinate space.
    let anchor: CGRect
    /// The currency symbol the button shows.
    let symbol: String
    /// Whether Send can be picked.
    let canSend: Bool
    /// Runs with the row picked, as the menu starts closing.
    let onPick: (GlassMoneyAction) -> Void
    /// Runs once the menu has closed, to take the layer away.
    let onClosed: () -> Void

    @State private var isOpen = false

    var body: some View {
        GeometryReader { proxy in
            let frame = proxy.frame(in: .global)
            LiquidGlassMoneyMenu(
                isOpen: $isOpen,
                symbol: symbol,
                buttonSize: anchor.height,
                buttonInsets: EdgeInsets(top: 0, leading: 0, bottom: frame.maxY - anchor.maxY, trailing: frame.maxX - anchor.maxX),
                canSend: canSend,
                opensOnAppear: true,
                onClosed: onClosed,
                onPick: onPick
            )
        }
        .ignoresSafeArea()
    }
}
