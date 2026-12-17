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
    private let groupID = ConversationID.test(1)

    private func member(isCreator: Bool = false) -> MemberModerationOptions {
        .resolve(canSilence: false, canBan: false, isCreator: isCreator, isSelf: false, isRestricted: false)
    }

    private func host(canSilence: Bool = true, canBan: Bool = true, isCreator: Bool = false, isRestricted: Bool = false) -> MemberModerationOptions {
        .resolve(canSilence: canSilence, canBan: canBan, isCreator: isCreator, isSelf: false, isRestricted: isRestricted)
    }

    // MARK: - Capsule

    private func capsule(
        block: MemberTrayBlockState = .notBlocked,
        dm: Bool = false,
        isPrivate: Bool = false,
        viewerIsMember: Bool = true,
        memberCheck: MembershipCheck = .confirmed,
        viewerCheck: MembershipCheck = .confirmed
    ) -> MemberTrayCapsule {
        MemberTrayCapsule.resolve(
            block: block,
            dmID: dm ? dmID : nil,
            groupID: groupID,
            isPrivate: isPrivate,
            viewerIsMember: viewerIsMember,
            memberCheck: memberCheck,
            viewerCheck: viewerCheck
        )
    }

    @Test("T1: an existing DM reads Message and opens it, in a public or a private group", arguments: [false, true])
    func existingDM_opensIt(_ isPrivate: Bool) {
        let result = capsule(dm: true, isPrivate: isPrivate)
        #expect(result == .openChat(dmID))
        #expect(result.label == .message)
        #expect(result.label.title == "Message")
    }

    @Test("T2: no DM in a public group reads View Profile")
    func publicGroup_noDM_viewProfile() {
        let result = capsule(isPrivate: false)
        #expect(result == .viewProfile)
        #expect(result.label.title == "View Profile")
    }

    @Test("T9: a viewer who left the group gets Message only with a DM, else View Profile")
    func viewerLeft() {
        #expect(capsule(dm: true, isPrivate: true, viewerIsMember: false, viewerCheck: .notMember) == .openChat(dmID))
        #expect(capsule(isPrivate: true, viewerIsMember: false) == .viewProfile)
        #expect(capsule(isPrivate: true, viewerIsMember: false, viewerCheck: .notMember) == .viewProfile)
    }

    @Test("T13: a blocked member reads View Profile, with or without a DM, in any group", arguments: [
        (false, false), (false, true), (true, false), (true, true),
    ])
    func blocked_viewProfile(_ dm: Bool, _ isPrivate: Bool) {
        #expect(capsule(block: .blocked, dm: dm, isPrivate: isPrivate) == .viewProfile)
    }

    @Test("Unknown block state reads View Profile, even with an existing DM, in any group", arguments: [false, true])
    func blockUnknown_withDM_viewProfile(_ isPrivate: Bool) {
        #expect(capsule(block: .unknown, dm: true, isPrivate: isPrivate) == .viewProfile)
    }

    @Test("Unknown block state reads View Profile in a private group both are confirmed in")
    func blockUnknown_confirmedPrivate_viewProfile() {
        #expect(capsule(block: .unknown, isPrivate: true) == .viewProfile)
    }

    // MARK: - Block state from the block list

    private func blocklist(blocking blocked: [UserID] = [], fails: Bool = false) -> (BlocklistController, BlocklistControllerTests.FakeBlocklisting) {
        let fake = BlocklistControllerTests.FakeBlocklisting()
        fake.page = blocked.map { BlockedUserProfile(userID: $0, blockedAt: Date(), displayName: "Blocked", avatarBlurhash: nil) }
        if fails { fake.error = URLError(.notConnectedToInternet) }
        return (BlocklistController(fetching: fake, database: .mock), fake)
    }

    @Test("The block state is unknown until a refresh lands, then read from the server's list")
    func blockState_unknownUntilRefresh() async {
        let member = UserID()
        let (clear, _) = blocklist()
        #expect(MemberTrayBlockState.of(member, in: clear) == .unknown)
        await clear.refresh()
        #expect(MemberTrayBlockState.of(member, in: clear) == .notBlocked)

        let (blocking, _) = blocklist(blocking: [member])
        #expect(MemberTrayBlockState.of(member, in: blocking) == .unknown)
        await blocking.refresh()
        #expect(MemberTrayBlockState.of(member, in: blocking) == .blocked)
    }

    @Test("A failed refresh leaves the block state unknown, so the capsule stays View Profile")
    func blockState_failedRefresh_staysUnknown() async {
        let member = UserID()
        let (controller, _) = blocklist(fails: true)
        await controller.refresh()
        #expect(MemberTrayBlockState.of(member, in: controller) == .unknown)
        #expect(capsule(block: .of(member, in: controller), dm: true) == .viewProfile)
    }

    @Test("A refresh that lands with the member blocked keeps View Profile; a clear one turns it into Message")
    func blockState_lateRefresh() async {
        let member = UserID()
        let (blocking, _) = blocklist(blocking: [member])
        #expect(capsule(block: .of(member, in: blocking), dm: true) == .viewProfile)
        await blocking.refresh()
        #expect(capsule(block: .of(member, in: blocking), dm: true) == .viewProfile)

        let (clear, _) = blocklist()
        #expect(capsule(block: .of(member, in: clear), dm: true) == .viewProfile)
        await clear.refresh()
        #expect(capsule(block: .of(member, in: clear), dm: true) == .openChat(dmID))
    }

    @Test("A block made after Message was drawn turns the capsule into View Profile")
    func blockState_lateBlock() async throws {
        let member = UserID()
        let (controller, _) = blocklist()
        await controller.refresh()
        #expect(capsule(block: .of(member, in: controller), dm: true) == .openChat(dmID))
        try await controller.block(userID: member, displayName: "Blocked", avatarBlurhash: nil)
        #expect(capsule(block: .of(member, in: controller), dm: true) == .viewProfile)
    }

    @Test("T21, T24: a private group both are confirmed in starts a DM with that group as proof")
    func privateGroup_confirmed_startsChat() {
        let result = capsule(isPrivate: true)
        #expect(result == .startChat(rosterProof: groupID))
        #expect(result.label == .message)
    }

    @Test("T22, T23: no DM in a private group the roster hasn't confirmed reads View Profile", arguments: [
        MembershipCheck.pending, .failed, .notMember,
    ])
    func privateGroup_unconfirmed_viewProfile(_ check: MembershipCheck) {
        #expect(capsule(isPrivate: true, memberCheck: check) == .viewProfile)
        #expect(capsule(isPrivate: true, viewerCheck: check) == .viewProfile)
    }

    @Test("T22: a pending roster that then confirms the member turns View Profile into Message")
    func privateGroup_rosterConfirms_turnsToMessage() {
        #expect(capsule(isPrivate: true, memberCheck: .pending).label == .viewProfile)
        #expect(capsule(isPrivate: true, memberCheck: .confirmed).label == .message)
    }

    @Test("T20: every state yields exactly one capsule, Message or View Profile")
    func everyState_oneCapsule() {
        let checks: [MembershipCheck] = [.confirmed, .pending, .notMember, .failed]
        for block in [MemberTrayBlockState.unknown, .blocked, .notBlocked] {
            for dm in [false, true] {
                for isPrivate in [false, true] {
                    for viewerIsMember in [false, true] {
                        for memberCheck in checks {
                            for viewerCheck in checks {
                                let result = capsule(
                                    block: block,
                                    dm: dm,
                                    isPrivate: isPrivate,
                                    viewerIsMember: viewerIsMember,
                                    memberCheck: memberCheck,
                                    viewerCheck: viewerCheck
                                )
                                #expect(["Message", "View Profile"].contains(result.label.title))
                            }
                        }
                    }
                }
            }
        }
    }

    // MARK: - ⋯ menu

    @Test("A member sees Report, outside any group section")
    func member_report() {
        let content = MemberTrayContent.resolve(options: member(), membership: .confirmed)
        #expect(content.menuRows == [.report])
        #expect(!content.isHostSection)
    }

    @Test("A host sees Restrict and Remove, in the group's section")
    func host_restrictAndRemove() {
        let content = MemberTrayContent.resolve(options: host(), membership: .confirmed)
        #expect(content.menuRows == [.restrict, .remove])
        #expect(content.isHostSection)
        #expect(content.hostRowsEnabled)
    }

    @Test("A host sees Lift Restriction on a restricted member")
    func host_restricted_lift() {
        let content = MemberTrayContent.resolve(options: host(isRestricted: true), membership: .confirmed)
        #expect(content.menuRows == [.lift, .remove])
    }

    @Test("A host who can only restrict gets no Remove")
    func silenceOnly_noRemove() {
        let content = MemberTrayContent.resolve(options: host(canBan: false), membership: .confirmed)
        #expect(content.menuRows == [.restrict])
    }

    @Test("A host who can only remove gets no Restrict")
    func banOnly_noRestrict() {
        let content = MemberTrayContent.resolve(options: host(canSilence: false), membership: .confirmed)
        #expect(content.menuRows == [.remove])
    }

    @Test("The group's creator can't be moderated, so a host sees Report")
    func creator_report() {
        let content = MemberTrayContent.resolve(options: host(isCreator: true), membership: .confirmed)
        #expect(content.menuRows == [.report])
        #expect(!content.isHostSection)
    }

    @Test(
        "Host rows wait until the roster confirms the member is in the group",
        arguments: [MembershipCheck.pending, .notMember, .failed]
    )
    func unconfirmed_hostRowsDisabled(_ membership: MembershipCheck) {
        let content = MemberTrayContent.resolve(options: host(), membership: membership)
        #expect(content.menuRows == [.restrict, .remove])
        #expect(!content.hostRowsEnabled)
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
