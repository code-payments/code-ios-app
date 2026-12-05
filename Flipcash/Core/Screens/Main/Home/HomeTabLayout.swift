//
//  HomeTabLayout.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI

/// The tab bar the home shell draws: Groups (node 13729:413) and Money
/// (node 13729:744).
///
/// The bar takes Scan and You off, not out of the app. The router still asks
/// for them — a scanned tip card, a `/tab/you` link, the Money avatar — so
/// the shell hosts every ``HomeTab`` and differs only in which of them the bar
/// shows. That keeps `AppRouter.Stack.isTabHosted` and `HomeTab.pushStack`
/// true, with nothing registered at runtime.
enum HomeTabLayout: Hashable {
    case groupMoney

    /// The tabs the bar shows, left to right.
    var barTabs: [HomeTab] { [.chat, .wallet] }

    /// Where the bar sits across the screen: the leading edge with
    /// ``BetaFlags/Option/leftAlignedTabBar`` on, otherwise centred. At the
    /// leading edge the shell draws its own small bar on every OS version,
    /// since the iOS 26 system bar has no public API to place it.
    func barAlignment(leftAligned: Bool) -> HorizontalAlignment {
        leftAligned ? .leading : .center
    }

    /// The tabs behind a system bar holding `itemCount` items, left to right, or
    /// nil when the bar does not hold exactly the shell's tabs. Pairing a bar
    /// that is still being rebuilt with these tabs would put one tab's glyph on
    /// another.
    func barTabs(forItemCount itemCount: Int) -> [HomeTab]? {
        itemCount == barTabs.count ? barTabs : nil
    }

    /// The tab selected on launch. Groups is the Chat tab.
    var initialTab: HomeTab { HomeTab.initial }

    /// Whether `tab` has a slot on the bar.
    func isOnBar(_ tab: HomeTab) -> Bool {
        barTabs.contains(tab)
    }

    /// The tab's label on the bar, which is also its VoiceOver label.
    func title(for tab: HomeTab) -> String {
        switch tab {
        case .chat:
            String(localized: "Groups", comment: "Home tab bar label")
        case .wallet:
            String(localized: "Money", comment: "Home tab bar label")
        case .scan, .tipCard:
            tab.title
        }
    }

    /// The tab's Central glyph. Groups wears the two-people glyph from the
    /// redesign; Money keeps the wallet.
    func icon(for tab: HomeTab, isSelected: Bool) -> Icon {
        switch tab {
        case .chat:
            // Central has no filled two-people glyph, so Groups wears the outline in
            // both states; the unselected dim and the selection platter carry the state.
            .group1
        case .scan, .wallet, .tipCard:
            tab.icon(isSelected: isSelected)
        }
    }
}

/// Closes a tab drawn over the home shell because the bar has no slot for it,
/// going back to the bar tab it covers. In the environment only while one is.
struct HomeTabClose {
    let action: () -> Void
}

extension EnvironmentValues {
    @Entry var homeTabClose: HomeTabClose? = nil
}
