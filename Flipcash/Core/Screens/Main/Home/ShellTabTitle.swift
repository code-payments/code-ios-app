//
//  ShellTabTitle.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI

/// A Group Money shell tab's title (Groups frame, node 13729:421), the first item of the tab's
/// content. At rest it sits in the navigation bar's band, on the line of the bar's pinned
/// buttons, and it scrolls away with the content. A switch into `tab` fades it in over the title
/// of the tab it left.
///
/// It is the bar band's height, the title on the item row at its top. Content that starts where
/// the bar ends takes it with ``SwiftUI/View/shellTitleOverlapsBar(barHeight:)`` so it takes no
/// height. A `List` takes it with ``SwiftUI/View/shellTitle(_:scrollingWith:)`` instead, since a
/// list row would stand for the title to VoiceOver with the row's whole frame.
struct ShellTabTitle: View {

    let tab: HomeTab
    let title: String
    let accessibilityIdentifier: String
    /// The height of the band the title draws in: the navigation bar's, above where the content starts.
    let barHeight: CGFloat
    /// Whether the title has faded out of the way, as it does for the Groups search.
    var isHidden = false
    /// The timing of the fade, or nil to hide or show it at once.
    var hidingAnimation: Animation? = nil

    /// Where the title starts from the screen's leading edge: the bar's leading slot, where it drew
    /// when it was a bar item.
    static let leadingInset: CGFloat = 16

    /// The height of the bar's item row, at the top of the bar, which the title is centred on.
    fileprivate static let itemRowHeight: CGFloat = 44

    /// The band the title fills, `barHeight` but never shorter than the bar's item row.
    static func bandHeight(barHeight: CGFloat) -> CGFloat {
        max(barHeight, itemRowHeight)
    }

    /// How much of the title shows once its content has scrolled `scrolled` points from rest: all
    /// of it at rest or pulled down, fading out over its row's height.
    static func shownFraction(scrolled: CGFloat) -> Double {
        1 - min(max(scrolled, 0) / itemRowHeight, 1)
    }

    @Environment(\.shellTabSwitch) private var tabSwitch

    var body: some View {
        ShellHeaderCrossfade(tab: tab, alignment: .leading) {
            Self.text(title)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier(accessibilityIdentifier)
        } outgoing: { from in
            // As much as showed in the tab left, so a title scrolled away there stays away.
            Self.text(HomeTabLayout.groupMoney.title(for: from))
                .opacity(tabSwitch?.fromTitleShown ?? 1)
        }
        .frame(maxWidth: .infinity, minHeight: Self.itemRowHeight, maxHeight: Self.itemRowHeight, alignment: .leading)
        .padding(.leading, Self.leadingInset)
        .frame(height: Self.bandHeight(barHeight: barHeight), alignment: .top)
        .shellChromeHidden(isHidden, animation: hidingAnimation)
    }

    private static func text(_ title: String) -> some View {
        Text(title)
            .font(.appTitleLarge)
            // The app's bold lands on Semibold; tab titles take true Bold.
            .fontWeight(.bold)
            .foregroundStyle(Color.textMain)
            .fixedSize()
    }
}

/// How much of each shell tab's title shows, from 1 at rest to 0 once its content has scrolled it
/// away. Held by `HomeTabView`, which reads it into a ``ShellTabSwitch`` as the switch starts, and
/// written by each tab's scroll view through ``SwiftUI/View/reportsShellTitleShown(for:)``.
@Observable
final class ShellTitleVisibility {
    private var fractions: [HomeTab: Double] = [:]

    func shown(for tab: HomeTab) -> Double {
        fractions[tab] ?? 1
    }

    func set(_ fraction: Double, for tab: HomeTab) {
        fractions[tab] = fraction
    }
}

extension EnvironmentValues {
    /// The top safe area just outside the tab's `NavigationStack`, the status bar's alone, which a
    /// shell tab's root subtracts from its own to get the bar's height. Set by
    /// ``SwiftUI/View/measuresShellStatusBarInset()``.
    @Entry var shellStatusBarInset: CGFloat = 0
}

extension View {
    /// Draws a ``ShellTabTitle`` up into the bar's band, taking no height, so the content under it
    /// starts where the bar ends.
    func shellTitleOverlapsBar(barHeight: CGFloat) -> some View {
        padding(.top, -ShellTabTitle.bandHeight(barHeight: barHeight))
    }

    /// Draws `title` over this scroll view's top edge, as its content's first item would sit, and
    /// moves it with the scroll offset, so it scrolls away with the content.
    ///
    /// The title leaves the accessibility tree once it has faded out, and whenever
    /// `accessibilityHidden` is set. Pass that here instead of hiding the title itself: this
    /// modifier's own `accessibilityHidden` would override one set inside `title`.
    func shellTitle(_ title: some View, scrollingWith barHeight: CGFloat, accessibilityHidden: Bool = false) -> some View {
        modifier(ShellTitleScrollingOverlay(title: title, barHeight: barHeight, hidden: accessibilityHidden))
    }

    /// Writes how much of `tab`'s title this scroll view's offset leaves showing into the
    /// environment's ``ShellTitleVisibility``.
    func reportsShellTitleShown(for tab: HomeTab) -> some View {
        modifier(ShellTitleShownReporter(tab: tab))
    }

    /// Measures this view's top safe area into ``EnvironmentValues/shellStatusBarInset`` for the
    /// views inside it. Put it on a shell tab's `NavigationStack`.
    func measuresShellStatusBarInset() -> some View {
        modifier(ShellStatusBarInsetReader())
    }
}

private struct ShellTitleScrollingOverlay<Title: View>: ViewModifier {
    let title: Title
    let barHeight: CGFloat
    /// Whether the caller keeps the title out of the accessibility tree, whatever the scroll.
    let hidden: Bool
    /// How far the content has scrolled from rest; negative while it is pulled down.
    @State private var scrolled: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: CGFloat.self) { geometry in
                geometry.contentOffset.y + geometry.contentInsets.top
            } action: { _, offset in
                scrolled = offset
            }
            .overlay(alignment: .top) {
                title
                    .shellTitleOverlapsBar(barHeight: barHeight)
                    .offset(y: -scrolled)
                    // The scroll edge effect softens only the content under the bar, not this
                    // overlay, so the title fades out over its own row's height instead of
                    // crossing the status bar drawn in full.
                    .opacity(ShellTabTitle.shownFraction(scrolled: scrolled))
                    .allowsHitTesting(false)
                    // Read before the content it sits over.
                    .accessibilitySortPriority(1)
                    // Drawn over the list rather than in it, VoiceOver can't scroll it back into
                    // view, so once faded out it leaves the tree instead of being read off screen.
                    .accessibilityHidden(hidden || ShellTabTitle.shownFraction(scrolled: scrolled) == 0)
            }
    }
}

private struct ShellTitleShownReporter: ViewModifier {
    let tab: HomeTab
    @Environment(ShellTitleVisibility.self) private var visibility: ShellTitleVisibility?

    func body(content: Content) -> some View {
        content
            .onScrollGeometryChange(for: Double.self) { geometry in
                ShellTabTitle.shownFraction(scrolled: geometry.contentOffset.y + geometry.contentInsets.top)
            } action: { _, shown in
                visibility?.set(shown, for: tab)
            }
    }
}

private struct ShellStatusBarInsetReader: ViewModifier {
    @State private var inset: CGFloat = 0

    func body(content: Content) -> some View {
        content
            .environment(\.shellStatusBarInset, inset)
            .onGeometryChange(for: CGFloat.self) { $0.safeAreaInsets.top } action: { inset = $0 }
    }
}

extension View {

    /// Fades a shell header item out while `hidden`, leaving it out of taps and VoiceOver. The
    /// timing is set on the item, so it doesn't rely on the caller's transaction crossing into the bar.
    func shellChromeHidden(_ hidden: Bool, animation: Animation?) -> some View {
        opacity(hidden ? 0 : 1)
            .allowsHitTesting(!hidden)
            .accessibilityHidden(hidden)
            .animation(animation, value: hidden)
    }
}
