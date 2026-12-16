//
//  GroupInfoRosterEntryTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
@testable import Flipcash

@Suite("Group info roster entry")
struct GroupInfoRosterEntryTests {

    @Test("The entry shows the server count while fewer members are rows")
    func partlyListed() {
        #expect(GroupInfoJoinedPrivatePage.unlistedRosterCount(serverCount: 9, listed: 5) == 9)
        #expect(GroupInfoJoinedPrivatePage.unlistedRosterCount(serverCount: 9, listed: 0) == 9)
    }

    @Test("The entry goes once every member is a row")
    func fullyListed() {
        #expect(GroupInfoJoinedPrivatePage.unlistedRosterCount(serverCount: 5, listed: 5) == nil)
        #expect(GroupInfoJoinedPrivatePage.unlistedRosterCount(serverCount: 5, listed: 7) == nil)
    }

    @Test("No server count means no entry, never one counted from the rows")
    func unknownCount() {
        #expect(GroupInfoJoinedPrivatePage.unlistedRosterCount(serverCount: nil, listed: 5) == nil)
    }
}
