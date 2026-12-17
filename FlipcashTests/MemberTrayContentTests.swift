//
//  MemberTrayContentTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// What the member tray offers, by who is looking, at whom, and what the roster says.
@MainActor
@Suite("Member tray content")
struct MemberTrayContentTests {

    private let dmID = ConversationID(data: Data(repeating: 7, count: 32))
    private let fee = FiatAmount(value: 5, currency: .usd)

    private func member(isCreator: Bool = false) -> MemberModerationOptions {
        .resolve(canSilence: false, canBan: false, isCreator: isCreator, isSelf: false, isRestricted: false)
    }

    private func host(canSilence: Bool = true, canBan: Bool = true, isCreator: Bool = false, isRestricted: Bool = false) -> MemberModerationOptions {
        .resolve(canSilence: canSilence, canBan: canBan, isCreator: isCreator, isSelf: false, isRestricted: isRestricted)
    }

    // MARK: - Message

    @Test("Message opens an existing DM")
    func existingDM_messageEnabled() {
        let content = MemberTrayContent.resolve(pinned: .openChat(dmID), options: member(), membership: .confirmed)
        #expect(content.message == .enabled)
    }

    @Test("Message stays disabled until the member's fee is known, so no unpriced path opens")
    func unpriced_messageDisabled() {
        let content = MemberTrayContent.resolve(pinned: .startChattingUnpriced, options: member(), membership: .confirmed)
        #expect(content.message == .disabled)
    }

    @Test("Message prices the chat with the member's fee")
    func priced_messageEnabled() {
        let content = MemberTrayContent.resolve(pinned: .startChatting(fee), options: member(), membership: .confirmed)
        #expect(content.message == .enabled)
    }

    @Test("Message waits for the profile, so the fee isn't guessed")
    func loading_messageDisabled() {
        let content = MemberTrayContent.resolve(pinned: nil, options: member(), membership: .confirmed)
        #expect(content.message == .disabled)
    }

    @Test("A blocked member gets no Message")
    func blocked_noMessage() {
        let content = MemberTrayContent.resolve(pinned: .unblock, options: member(), membership: .confirmed)
        #expect(content.message == .hidden)
    }

    // MARK: - ⋯ menu

    @Test("A member sees Report, outside any group section")
    func member_report() {
        let content = MemberTrayContent.resolve(pinned: .openChat(dmID), options: member(), membership: .confirmed)
        #expect(content.menuRows == [.report])
        #expect(!content.isHostSection)
    }

    @Test("A host sees Restrict and Remove, in the group's section")
    func host_restrictAndRemove() {
        let content = MemberTrayContent.resolve(pinned: .openChat(dmID), options: host(), membership: .confirmed)
        #expect(content.menuRows == [.restrict, .remove])
        #expect(content.isHostSection)
        #expect(content.hostRowsEnabled)
    }

    @Test("A host sees Lift Restriction on a restricted member")
    func host_restricted_lift() {
        let content = MemberTrayContent.resolve(pinned: .openChat(dmID), options: host(isRestricted: true), membership: .confirmed)
        #expect(content.menuRows == [.lift, .remove])
    }

    @Test("A host who can only restrict gets no Remove")
    func silenceOnly_noRemove() {
        let content = MemberTrayContent.resolve(pinned: .openChat(dmID), options: host(canBan: false), membership: .confirmed)
        #expect(content.menuRows == [.restrict])
    }

    @Test("A host who can only remove gets no Restrict")
    func banOnly_noRestrict() {
        let content = MemberTrayContent.resolve(pinned: .openChat(dmID), options: host(canSilence: false), membership: .confirmed)
        #expect(content.menuRows == [.remove])
    }

    @Test("The group's creator can't be moderated, so a host sees Report")
    func creator_report() {
        let content = MemberTrayContent.resolve(pinned: .openChat(dmID), options: host(isCreator: true), membership: .confirmed)
        #expect(content.menuRows == [.report])
        #expect(!content.isHostSection)
    }

    @Test(
        "Host rows wait until the roster confirms the member is in the group",
        arguments: [MembershipCheck.pending, .notMember, .failed]
    )
    func unconfirmed_hostRowsDisabled(_ membership: MembershipCheck) {
        let content = MemberTrayContent.resolve(pinned: .openChat(dmID), options: host(), membership: membership)
        #expect(content.menuRows == [.restrict, .remove])
        #expect(!content.hostRowsEnabled)
    }

    @Test("A blocked member's ⋯ still holds the same rows")
    func blocked_menuUnchanged() {
        let asMember = MemberTrayContent.resolve(pinned: .unblock, options: member(), membership: .confirmed)
        let asHost = MemberTrayContent.resolve(pinned: .unblock, options: host(), membership: .confirmed)
        #expect(asMember.menuRows == [.report])
        #expect(asHost.menuRows == [.restrict, .remove])
    }

    // MARK: - Route

    @Test("Another member's face in a group opens the tray")
    func otherInGroup_tray() {
        let viewer = UserID()
        let other = UserID()
        let route = TranscriptAvatarRoute.resolve(userID: other, viewerID: viewer, groupID: .test(1))
        #expect(route == .tray(MemberSheetTarget(conversationID: .test(1), userID: other)))
    }

    @Test("The viewer's own face opens the full profile")
    func selfInGroup_profile() {
        let viewer = UserID()
        #expect(TranscriptAvatarRoute.resolve(userID: viewer, viewerID: viewer, groupID: .test(1)) == .profile)
    }

    @Test("A face in a DM opens the full profile")
    func dm_profile() {
        #expect(TranscriptAvatarRoute.resolve(userID: UserID(), viewerID: UserID(), groupID: nil) == .profile)
    }
}
