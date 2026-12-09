//
//  GroupListSearchHeader.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashUI

// A search lifts the whole list past the card rather than shrinking the card's row as Android does,
// because `List` sets a row's new height in one step and the rows jumped under the rising field.

/// The list's scroll and the header's heights, kept apart from the screen so a scroll frame redraws
/// only the views in the header.
@MainActor
@Observable
final class GroupListHeaderScroll {

    /// How far the list is scrolled from its top, negative while pulled past it. Capped just past
    /// the card and the field: there the field has scrolled away and nothing here changes.
    var scrolled: CGFloat = 0
    /// The card's row height, its margins included; nil until it is first laid out.
    var cardHeight: CGFloat?
    /// The field's height, its margins included; nil until it is first laid out.
    var fieldHeight: CGFloat?
    /// How far an open search lifts the list: the card's visible height when it opened, so the slot
    /// meets the docked field. Negative when the field had begun to scroll away, which lowers the list
    /// instead. Zero with no search open.
    var lift: CGFloat = 0
    /// Whether the open search's first query took the card out, which keeps it out until the search
    /// closes even once the query is cleared.
    var cardLeftForSearch = false
}

/// Where the header's field sits for a scroll and a search.
nonisolated enum GroupListHeaderLayout {

    /// The field's height before it is first measured: the pill with 8 pt above and below.
    @MainActor static let fieldHeightEstimate: CGFloat = Metrics.buttonHeightThin + 2 * 8

    /// How far below the list's top the field sits; negative once it has begun to scroll away. At rest
    /// (`rise` 0) it is on the slot, right under the card, moving with the rows and scrolling off the
    /// top as the Archived row does; a pull past the top carries it down with them. As a search opens
    /// (`rise` to 1) it moves with the slot to the top, and once open it stays docked there while the
    /// results scroll under it.
    ///
    /// The list's frame is lifted by `lift × rise` for the search, so the offset adds that back: the
    /// field docks at the top of the unlifted list, where the bar's hide leaves it.
    static func fieldOffset(scrolled: CGFloat, cardHeight: CGFloat, lift: CGFloat, rise: CGFloat) -> CGFloat {
        let rest = max(cardHeight, 0) - scrolled
        return lift * rise + (1 - rise) * rest
    }

    /// How far a search opened at `scrolled` lifts the list: the part of the card still in sight, so
    /// the card leaves the screen with the bar and the rows rise with the field. Once the card has
    /// scrolled away it is negative, the part of the field scrolled off, so the list comes down with
    /// the field as it slides back into sight.
    static func lift(scrolled: CGFloat, cardHeight: CGFloat, fieldHeight: CGFloat) -> CGFloat {
        max(cardHeight, 0) - min(max(scrolled, 0), max(cardHeight, 0) + max(fieldHeight, 0))
    }

    /// How far above the field's frame its cut sits, so the field never draws above the dock, the top of
    /// the unlifted list: at rest that is the frame's top, and through a search's rise it is `lift × rise`
    /// below it, so a field that scrolled away during the search leaves under the bar on Cancel.
    static func fieldClipExtent(lift: CGFloat, rise: CGFloat) -> CGFloat {
        -lift * rise
    }

    /// The scroll the header keeps: a point past the card and the field, the field has scrolled away,
    /// so further scrolling need not redraw it.
    static func headerScroll(_ scrolled: CGFloat, cardHeight: CGFloat, fieldHeight: CGFloat) -> CGFloat {
        min(scrolled, max(cardHeight, 0) + max(fieldHeight, 0) + 1)
    }

    /// Whether the list rests at its top. A list that has just laid out can sit a fraction of a
    /// point past it, which still counts.
    static func isAtTop(_ scrolled: CGFloat) -> Bool {
        scrolled < 1
    }

    /// Whether the card has scrolled out of sight above the list's top, so VoiceOver skips it.
    static func cardIsOutOfSight(scrolled: CGFloat, cardHeight: CGFloat) -> Bool {
        cardHeight > 0 && scrolled >= cardHeight
    }
}

/// The card's row. It fades out for a search while the list lifts it away, and leaves VoiceOver for
/// the search and once it has scrolled out of sight.
struct GroupListCardRow<Card: View>: View {

    let scroll: GroupListHeaderScroll
    /// Whether a search is open.
    let isSearching: Bool
    @ViewBuilder let card: () -> Card

    var body: some View {
        card()
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { scroll.cardHeight = $0 }
            .opacity(isSearching ? 0 : 1)
            .accessibilityHidden(
                isSearching
                    || GroupListHeaderLayout.cardIsOutOfSight(scrolled: scroll.scrolled, cardHeight: scroll.cardHeight ?? 0)
            )
    }
}

/// The row the field rests on, as tall as the field, which starts the search on a tap. Outside a search
/// it draws the field, so the field scrolls and passes under the bar's edge as the rows do, and stands
/// in for it with VoiceOver, so the card above reads first.
struct GroupListFieldSlot: View {

    let scroll: GroupListHeaderScroll
    /// Whether a search is open.
    let isSearching: Bool
    /// Whether the field is drawn here rather than over the list.
    let drawsField: Bool
    /// Whether the list is in select mode, which dims the field, so VoiceOver reads Search as unavailable.
    let isSelecting: Bool
    let onBegin: () -> Void

    @FocusState private var neverFocused: Bool

    var body: some View {
        // The same view as the floating field, so the two match where they swap. It takes no touches
        // or keyboard focus, so it never focuses; the row's tap starts the search.
        GroupListSearchField(
            query: .constant(""),
            isFocused: $neverFocused,
            isSearching: false,
            onBegin: {},
            onCancel: {}
        )
            .disabled(true)
            .padding(GroupListSearchField.insets)
            .allowsHitTesting(false)
            .opacity(drawsField ? 1 : 0)
            .frame(height: scroll.fieldHeight ?? GroupListHeaderLayout.fieldHeightEstimate)
            .contentShape(Rectangle())
            .onTapGesture(perform: onBegin)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel("Search")
            .accessibilityAddTraits(.isSearchField)
            .accessibilityAction { onBegin() }
            .accessibilityIdentifier("group-list-search-field")
            .accessibilityHidden(isSearching)
            // Last, so it reaches the tap, the action and the traits above.
            .disabled(isSelecting)
    }
}

/// The background behind the field over the list. Docked, it runs past the field's bottom in a fade, so
/// rows scrolling under the field fade out before they reach it, as they do under the title.
struct GroupListFieldBackdrop: View {

    /// Whether the fade below the field shows, while the field is docked for a search.
    let fadesBelow: Bool

    /// How far the fade runs below the field, as far as the fade under the chat search chips.
    private static let fadeHeight: CGFloat = 32

    var body: some View {
        Color.backgroundMain
            .overlay(alignment: .bottom) {
                LinearGradient(colors: [.backgroundMain, .backgroundMain.opacity(0)], startPoint: .top, endPoint: .bottom)
                    .frame(height: Self.fadeHeight)
                    .offset(y: Self.fadeHeight)
                    .opacity(fadesBelow ? 1 : 0)
                    .allowsHitTesting(false)
            }
            .accessibilityHidden(true)
    }
}

/// The field over the list, which holds the text field and its keyboard while results replace the
/// rows: it moves from the slot to the top as a search opens, stays docked there for the search, and
/// moves back as it closes. Outside a search the slot row draws the field and this one is hidden.
/// While the search lifts the list, a strip of the background covers the lifted part, so no row shows
/// above the field under the status bar.
struct GroupListFloatingField<Field: View>: View {

    let scroll: GroupListHeaderScroll
    /// Whether the card's row is in the list.
    let showsCard: Bool
    /// Whether a search is open.
    let isSearching: Bool
    /// Whether the slot row draws the field, which hides this one.
    let fieldIsOnSlot: Bool
    @ViewBuilder let field: () -> Field

    var body: some View {
        let cardHeight = showsCard ? scroll.cardHeight ?? 0 : 0
        field()
            .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { scroll.fieldHeight = $0 }
            .opacity(fieldIsOnSlot ? 0 : 1)
            // Outside a search the field passes touches to the slot's row so a drag scrolls the list.
            .allowsHitTesting(isSearching)
            .accessibilityHidden(!isSearching)
            .modifier(FieldPlacement(
                rise: isSearching ? 1 : 0,
                cardHeight: cardHeight,
                lift: scroll.lift,
                scrolled: scroll.scrolled
            ))
    }

    /// Animates on the search's rise and on the card's height, not on the offset they give, so the
    /// field reads the same frame of the move as the list's lift and the card's row.
    private struct FieldPlacement: ViewModifier, Animatable {
        var rise: CGFloat
        var cardHeight: CGFloat
        let lift: CGFloat
        let scrolled: CGFloat

        var animatableData: AnimatablePair<CGFloat, CGFloat> {
            get { AnimatablePair(rise, cardHeight) }
            set {
                rise = newValue.first
                cardHeight = newValue.second
            }
        }

        func body(content: Content) -> some View {
            ZStack(alignment: .top) {
                Color.backgroundMain
                    .frame(height: max(0, lift * rise))
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
                content
                    .offset(y: GroupListHeaderLayout.fieldOffset(
                        scrolled: scrolled,
                        cardHeight: cardHeight,
                        lift: lift,
                        rise: rise
                    ))
                    // Cut flat at the dock, so the field never draws over the bar. The strip stays uncut,
                    // since it covers the lifted rows above the dock.
                    .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .top)
                    .clipShape(TopExtendedRect(extent: GroupListHeaderLayout.fieldClipExtent(lift: lift, rise: rise)))
            }
        }
    }

    /// The frame with its top edge raised by `extent`, or lowered when it is negative.
    private nonisolated struct TopExtendedRect: Shape {
        let extent: CGFloat

        func path(in rect: CGRect) -> Path {
            Path(CGRect(x: rect.minX, y: rect.minY - extent, width: rect.width, height: rect.height + extent))
        }
    }
}
