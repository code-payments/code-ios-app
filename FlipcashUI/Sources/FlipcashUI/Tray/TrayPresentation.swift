//
//  TrayPresentation.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI

extension View {

    /// Presents a tray for `item` while it is non-nil: a floating panel sized to its content on
    /// iOS 26, an edge-attached partial sheet on iOS 18.
    ///
    /// The card follows its content's height as steps change. With `isDismissable` false it can't
    /// be dragged away and its root step shows no X; nor can it while a swipe in it has a send out.
    /// `onDismiss` runs however the tray leaves. An item that asks for it through
    /// ``TrayCloseButtonOption``, such as a ``DialogItem`` made with ``DialogItem/closeButton()``,
    /// keeps the X beside its Cancel.
    public func tray<Item: Identifiable, Content: View>(
        item: Binding<Item?>,
        isDismissable: Bool = true,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping (Item) -> Content
    ) -> some View {
        sheet(item: item, onDismiss: onDismiss) { item in
            TrayHost(isDismissable: isDismissable) {
                content(item)
                    .environment(
                        \.trayShowsCloseWithSecondary,
                        (item as? any TrayCloseButtonOption)?.showsCloseButton ?? false
                    )
            }
        }
    }

    /// Presents a tray while `isPresented` is true, as `tray(item:)` does for an item.
    public func tray<Content: View>(
        isPresented: Binding<Bool>,
        isDismissable: Bool = true,
        onDismiss: (() -> Void)? = nil,
        @ViewBuilder content: @escaping () -> Content
    ) -> some View {
        sheet(isPresented: isPresented, onDismiss: onDismiss) {
            TrayHost(isDismissable: isDismissable, content: content)
        }
    }
}

/// An item presented with `tray(item:)` that can ask for the root step's X beside a secondary
/// action.
public protocol TrayCloseButtonOption {
    /// Whether the X shows beside a secondary action on a dismissable tray.
    var showsCloseButton: Bool { get }
}

/// The sheet's root: hangs the tray's card from the sheet's bottom edge once the sheet lands,
/// measures it, and hands the height to the UIKit seam, which keeps the sheet invisible and tall
/// enough.
///
/// A tray that declares its keyboard steps (``TrayKeyboardCard``) is laid out the other way up:
/// its card hangs from the sheet's top edge, and the host draws the card's surface over the whole
/// sheet, down under the keyboard, so the sheet's edge is the card's edge at every height the
/// seam gives it.
private struct TrayHost<Content: View>: View {

    let isDismissable: Bool
    @ViewBuilder let content: Content

    @State private var cardHeight: CGFloat = 0
    /// Whether the sheet has finished sliding in; until then the card hangs from the sheet's top.
    @State private var isPresented = false
    /// Whether a swipe or button action in the card is in flight, which holds the sheet against a drag down.
    @State private var isSwipeSending = false
    @State private var isActionBusy = false
    /// The tallest the card can be, once the sheet has said; a taller page scrolls inside the card.
    @State private var maximumCardHeight: CGFloat?
    /// Slides the sheet off and back up when the card hands off to a queued tray.
    @State private var cycle = TraySheetCycle()
    /// The card of a tray that declares its keyboard steps, whose surface the host draws.
    @State private var keyboardCard: TrayKeyboardCard?

    private var isSending: Bool { isSwipeSending || isActionBusy }

    private var cardAlignment: Alignment { isPresented && keyboardCard == nil ? .bottom : .top }

    /// The floating sheet's bottom safe area covers nothing, so the card sits on its bottom edge;
    /// the iOS 18 sheet keeps the card's content above the home indicator.
    private static var floatingEdges: Edge.Set {
        if #available(iOS 26, *) { .bottom } else { [] }
    }

    var body: some View {
        // The root takes the sheet's size whatever the card's. A root sized by a card taller than
        // the sheet is centred by the hosting controller, which moved the card by half the change
        // on every grow; an overlay lets the card overhang instead.
        //
        // The presentation lays the sheet out at SwiftUI's `.medium` detent before the card has a
        // height, then animates it down to the seam's detent as it slides in. A card hung from the
        // bottom of that shrinking sheet trails its top edge by the difference, so until the sheet
        // lands it hangs from the top, as far down as it will rest: the sheet's height less the
        // card's, which the seam makes the top safe area.
        Color.clear
            .background(alignment: .top) {
                if let keyboardCard {
                    // Until the sheet lands it is taller than the card (see above).
                    TrayFill(style: keyboardCard.style, onSheetGlass: true)
                        .frame(height: isPresented ? nil : cardHeight)
                        // The driver sets the sheet's rect frame by frame, and this surface takes
                        // each one as it comes. Measured: when the keyboard leaves, SwiftUI animates
                        // the surface towards the rect over the keyboard's 0.38 s instead, and
                        // leaves it up to 209 pt short of the sheet's bottom edge on the way.
                        .transaction { $0.animation = nil }
                }
            }
            .overlay(alignment: cardAlignment) {
                content
                    // Its full height until the sheet's limit is known, then offered that limit.
                    .fixedSize(horizontal: false, vertical: maximumCardHeight == nil)
                    .onGeometryChange(for: CGFloat.self) { proxy in
                        proxy.size.height
                    } action: { height in
                        cardHeight = height
                    }
                    .environment(\.trayIsDismissable, isDismissable)
                    .environment(\.traySheetCycle, cycle)
                    // A tap meant for the outgoing tray can't land on the next one.
                    .allowsHitTesting(!cycle.isRunning)
                    .frame(height: maximumCardHeight, alignment: cardAlignment)
            }
            .onPreferenceChange(SwipeControlInFlightKey.self) { isSwipeSending = $0 }
            .onPreferenceChange(TrayActionInFlightKey.self) { isActionBusy = $0 }
            .onPreferenceChange(TrayKeyboardCardKey.self) { keyboardCard = $0 }
            // Such a card runs under the keyboard, and the seam sizes the sheet to hold both.
            .ignoresSafeArea(keyboardCard == nil ? .container : .all, edges: Self.floatingEdges)
            .background {
                TraySheetSeam(
                    cardHeight: cardHeight,
                    dimsBackground: TrayMetrics.dimsBackground,
                    expectsKeyboard: keyboardCard?.expectsKeyboard,
                    cycle: cycle,
                    onMaximumCardHeight: { maximumCardHeight = $0 },
                    onPresented: { isPresented = true }
                )
                .frame(width: 0, height: 0)
                .accessibilityHidden(true)
            }
            // The card draws its own surface; the sheet stays clear (see `TrayFill`).
            .presentationBackground(.clear)
            // Never changes, so SwiftUI never re-applies it over the seam's detent. The sheet starts
            // at it before the card is measured, and stays at it only if the seam can't reach it.
            .presentationDetents([.medium])
            .presentationDragIndicator(.hidden)
            // Reaching the bottom in a hand-off isn't a dismissal, and nothing can dismiss mid-way.
            .interactiveDismissDisabled(!isDismissable || isSending || cycle.isRunning)
    }
}

/// The card of a tray that declares which of its steps bring the keyboard up, as a ``TrayStack``
/// in a floating sheet reports it: the host draws its surface, and the seam resizes its sheet on
/// one spring.
struct TrayKeyboardCard: Equatable {
    let style: TrayStyle
    /// Whether the step on screen brings the keyboard up.
    let expectsKeyboard: Bool
}

struct TrayKeyboardCardKey: PreferenceKey {
    static let defaultValue: TrayKeyboardCard? = nil
    static func reduce(value: inout TrayKeyboardCard?, nextValue: () -> TrayKeyboardCard?) {
        value = value ?? nextValue()
    }
}

/// Whether any button in ``TrayActionBar`` is showing progress or success, holding the sheet
/// against drag-to-dismiss while the action settles.
struct TrayActionInFlightKey: PreferenceKey {
    static let defaultValue = false
    static func reduce(value: inout Bool, nextValue: () -> Bool) {
        value = value || nextValue()
    }
}

/// The tray card's surface: our own Liquid Glass (a material on iOS 18) or the flat fill, under
/// the error style's red fade.
///
/// The sheet behind the card is clear. The seam clears the floating sheet's system glass through
/// the detent's background effect (iOS 26.1+), so the flat fill keeps a glass layer of its own
/// beneath it, as the system glass sat beneath it before; on iOS 18 a material stands in for the
/// glass.
///
/// A tray that declares its keyboard steps keeps the system glass instead (see the sheet driver's
/// `keepsSheetGlass`), so its fill draws no glass of its own and the card has one glass layer, not
/// two. The system glass is lighter than the fill's own: measured on the card (iPhone 17 Pro
/// simulator, iOS 26.2, dark, 0–255 gray), own glass alone 30, both 35, system glass alone 36.
struct TrayFill: View {

    let style: TrayStyle
    /// Whether the sheet's own glass lies under the card, standing in for the fill's.
    var onSheetGlass = false

    var body: some View {
        if #available(iOS 26, *) {
            let shape = ConcentricRectangle(
                uniformTopCorners: .fixed(TrayMetrics.topRadius),
                uniformBottomCorners: .concentric(minimum: .fixed(TrayMetrics.topRadius))
            )
            shape
                .fill(flat ?? .clear)
                .overlay { errorFade.clipShape(shape) }
                .background {
                    if !onSheetGlass { Color.clear.glassEffect(.regular, in: shape) }
                }
        } else {
            // The edge-attached sheet: its rounded top, and a square bottom running under the home
            // indicator.
            let shape = UnevenRoundedRectangle(
                topLeadingRadius: TrayMetrics.edgeAttachedTopRadius,
                topTrailingRadius: TrayMetrics.edgeAttachedTopRadius,
                style: .continuous
            )
            shape
                .fill(flat ?? .clear)
                .overlay { errorFade.clipShape(shape) }
                .background(.thinMaterial, in: shape)
                .ignoresSafeArea(.container, edges: .bottom)
        }
    }

    /// The flat colour over the glass, or nil for glass alone.
    private var flat: Color? {
        TrayMetrics.usesGlass ? nil : TrayMetrics.surface
    }

    /// Red fading down from the card's top edge, over a darker card in dark, for the error style.
    @ViewBuilder
    private var errorFade: some View {
        if style.fadesRed {
            ZStack {
                TrayMetrics.errorDarken
                LinearGradient(
                    colors: [TrayMetrics.errorFadeTop, Color.bannerError.opacity(0)],
                    startPoint: .top,
                    endPoint: UnitPoint(x: 0.5, y: TrayMetrics.errorFadeLength)
                )
            }
        }
    }
}
