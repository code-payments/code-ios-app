//
//  GroupListSearchHeader.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI

/// The notifications card and the search field above the Groups list, card first. Both scroll with the
/// list until the field reaches the top, where it pins and the card scrolls on out of sight.
///
/// It sits in the list's top inset rather than among its rows, so results replacing the rows never
/// rebuild the field and take its keyboard.
struct GroupListSearchHeader<Card: View, Field: View>: View {

    /// How far the list is scrolled, and how tall the card is.
    let scroll: GroupListHeaderScroll
    /// Whether the card is shown at all.
    let showsCard: Bool
    /// Whether a search is open, which collapses the card.
    let isSearching: Bool
    @ViewBuilder let card: () -> Card
    @ViewBuilder let field: () -> Field

    var body: some View {
        let fraction = GroupListHeaderLayout.cardFraction(isSearching: isSearching)
        let cardHeight = showsCard ? (scroll.cardHeight ?? 0) * fraction : 0
        let lift = GroupListHeaderLayout.lift(scrolled: scroll.scrolled, cardHeight: cardHeight)
        VStack(spacing: 0) {
            if showsCard {
                card()
                    // At its own height whatever is offered, so the measure never sees the collapse.
                    .fixedSize(horizontal: false, vertical: true)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { scroll.cardHeight = $0 }
                    // Collapses on the open's own animation, so it closes with the field's rise and
                    // never overlaps it.
                    .frame(height: scroll.cardHeight.map { $0 * fraction }, alignment: .bottom)
                    .clipped()
                    .opacity(fraction)
                    // Out of VoiceOver while a search is open, and once it has scrolled out of sight.
                    .accessibilityHidden(isSearching || (cardHeight > 0 && lift >= cardHeight))
                    // The cadence shows and hides it in place; the field moves on the same animation.
                    .transition(.opacity)
            }
            field()
        }
        .offset(y: -lift)
        // Clips the lifted card to the header's own frame, so it slides out under the title bar
        // instead of drawing over it. The clip above only trims the card while it collapses.
        .clipped()
    }
}

/// The list's scroll and the card's height, read by the header alone, so a scroll frame redraws the
/// header rather than the whole screen.
@MainActor
@Observable
final class GroupListHeaderScroll {

    /// How far the list is scrolled from its top, clamped to the card's height: past that only the
    /// list moves.
    var scrolled: CGFloat = 0
    /// The card's height at rest, nil until it is first laid out.
    var cardHeight: CGFloat?
}

/// Where the header's card and field sit for a scroll and a search.
nonisolated enum GroupListHeaderLayout {

    /// How far the card and field rise for a list scrolled by `scrolled`: with the rows until the card
    /// is out of sight, then no further, so the field pins. A pull past the top leaves them in place.
    static func lift(scrolled: CGFloat, cardHeight: CGFloat) -> CGFloat {
        min(max(scrolled, 0), max(cardHeight, 0))
    }

    /// The share of the card's height and opacity shown: all of it at rest, none while a search is
    /// open. Set inside the search's move, so it runs on the field's rise.
    static func cardFraction(isSearching: Bool) -> CGFloat {
        isSearching ? 0 : 1
    }
}
