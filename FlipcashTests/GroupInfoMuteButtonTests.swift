//
//  GroupInfoMuteButtonTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

@Suite("Group info mute button")
struct GroupInfoMuteButtonTests {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    @Test("A visible tip DM without viewer state opens the tray, but a muted DM unmutes")
    func tipDMTap() {
        var dm = Conversation(id: .test(1), members: [], lastMessage: nil, lastActivity: now, type: .tipDm)
        #expect(GroupInfoMuteButtonState(tapping: dm, now: now) == .unmuted)

        dm.viewerState = ConversationViewerState(mute: .forever)
        #expect(GroupInfoMuteButtonState(tapping: dm, now: now) == .mutedAlways)
        dm.isHidden = true
        #expect(GroupInfoMuteButtonState(tapping: dm, now: now) == nil)
    }

    @Test("A missing conversation or a group still loading viewer state ignores a tap")
    func unavailableTap() {
        var group = Conversation(id: .test(2), members: [], lastMessage: nil, lastActivity: now, type: .group)
        #expect(GroupInfoMuteButtonState(tapping: nil, now: now) == nil)
        #expect(GroupInfoMuteButtonState(tapping: group, now: now) == nil)

        group.viewerState = ConversationViewerState()
        #expect(GroupInfoMuteButtonState(tapping: group, now: now) == .unmuted)
    }

    @Test("No mute reads Mute, and a tap opens the tray")
    func unmuted() {
        let state = GroupInfoMuteButtonState(nil, now: now)
        #expect(state == .unmuted)
        #expect(!state.isMuted)
        #expect(state.title == "Mute")
        #expect(state.accessibilityLabel == "Mute")
        #expect(state.accessibilityHint == nil)
    }

    @Test("A timed mute that has ended reads as unmuted")
    func lapsed() {
        let state = GroupInfoMuteButtonState(.until(now.addingTimeInterval(-1)), now: now)
        #expect(state == .unmuted)
        #expect(GroupInfoMuteButtonState(.until(now), now: now) == .unmuted)
    }

    @Test("A timed mute reads Until its end, and a tap unmutes")
    func until() {
        let expiry = now.addingTimeInterval(3_600)
        let state = GroupInfoMuteButtonState(.until(expiry), now: now)
        let end = expiry.formattedRelatively(useTimeForToday: true)
        #expect(state == .mutedUntil(expiry))
        #expect(state.isMuted)
        #expect(state.title == "Until \(end)")
        #expect(state.accessibilityLabel == "Muted until \(end)")
        #expect(state.accessibilityHint == "Unmutes")
    }

    @Test("A mute with no end reads Muted")
    func forever() {
        let state = GroupInfoMuteButtonState(.forever, now: now)
        #expect(state == .mutedAlways)
        #expect(state.isMuted)
        #expect(state.title == "Muted")
        #expect(state.accessibilityLabel == "Muted")
        #expect(state.accessibilityHint == "Unmutes")
    }
}
