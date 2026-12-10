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

    /// Where the title starts from the screen's leading edge: the bar's leading slot, where it drew
    /// when it was a bar item.
    static let leadingInset: CGFloat = 16

    /// The height of the bar's item row, at the top of the bar, which the title is centred on.
    fileprivate static let itemRowHeight: CGFloat = 44

    /// The band the title fills, `barHeight` but never shorter than the bar's item row.
    static func bandHeight(barHeight: CGFloat) -> CGFloat {
        max(barHeight, itemRowHeight)
    }

    var body: some View {
        ShellHeaderCrossfade(tab: tab, alignment: .leading) {
            Self.text(title)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier(accessibilityIdentifier)
        } outgoing: { from in
            Self.text(HomeTabLayout.groupMoney.title(for: from))
        }
        .frame(maxWidth: .infinity, minHeight: Self.itemRowHeight, maxHeight: Self.itemRowHeight, alignment: .leading)
        .padding(.leading, Self.leadingInset)
        .frame(height: Self.bandHeight(barHeight: barHeight), alignment: .top)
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
    func shellTitle(_ title: some View, scrollingWith barHeight: CGFloat) -> some View {
        modifier(ShellTitleScrollingOverlay(title: title, barHeight: barHeight))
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
                    .opacity(1 - min(max(scrolled, 0) / ShellTabTitle.itemRowHeight, 1))
                    .allowsHitTesting(false)
                    // Read before the content it sits over.
                    .accessibilitySortPriority(1)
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
