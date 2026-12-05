//
//  HomeTabBarItemsTests.swift
//  FlipcashTests
//

import Testing
@testable import Flipcash

/// Which tabs the system bar's items are paired with when the selected-icon
/// probe gives each item its glyphs. A bar still being rebuilt holds the
/// wrong number of items and is left unpaired.
@Suite("Home tab bar items") @MainActor
struct HomeTabBarItemsTests {

    @Test("The Group Money bar pairs Groups and Money, and has no other item")
    func groupMoneyCounts() {
        #expect(HomeTabLayout.groupMoney.barTabs(forItemCount: 3) == nil)
        #expect(HomeTabLayout.groupMoney.barTabs(forItemCount: 2) == [.chat, .wallet])
    }

    @Test("A bar still holding a stale item count is left unpaired until it rebuilds")
    func staleBar() {
        #expect(HomeTabLayout.groupMoney.barTabs(forItemCount: 5) == nil)
        #expect(HomeTabLayout.groupMoney.barTabs(forItemCount: 4) == nil)
    }

    @Test("A bar with no items yet is left for the retry")
    func emptyBar() {
        #expect(HomeTabLayout.groupMoney.barTabs(forItemCount: 0) == nil)
    }
}
