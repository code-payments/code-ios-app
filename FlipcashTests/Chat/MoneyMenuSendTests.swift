//
//  MoneyMenuSendTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import FlipcashCore
@testable import Flipcash

/// When the money menu's Send can be picked: greyed out only in a group of just you.
@MainActor
@Suite struct MoneyMenuSendTests {

    @Test("A member count not yet read leaves Send open")
    func unreadCount() {
        #expect(ConversationRosterSummary(memberCount: 0, version: 0).mayHaveOthers)
    }

    @Test("A group of just you greys Send out")
    func groupOfOne() {
        #expect(!ConversationRosterSummary(memberCount: 1, version: 1).mayHaveOthers)
    }

    @Test("A group with anyone else leaves Send open")
    func groupOfTwo() {
        #expect(ConversationRosterSummary(memberCount: 2, version: 1).mayHaveOthers)
    }
}
