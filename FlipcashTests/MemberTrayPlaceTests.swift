//
//  MemberTrayPlaceTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// Which tray a tap opens, and what a tray opened from a DM may offer.
@MainActor
@Suite("Member tray place")
struct MemberTrayPlaceTests {

    private let viewer = UserID()
    private let other = UserID()
    /// In the private group with the viewer, with no DM between them.
    private let stranger = UserID()
    private let groupID = ConversationID.test(1)
    private let dmID = ConversationID.test(2)
    private let otherDMID = ConversationID.test(3)

    // MARK: - Taps on a face, a name or a Group Info row

    @Test("Another member in a public or a private group opens the tray, carrying the tapped portrait")
    func otherInGroup_tray() {
        let portrait = GroupPortrait(userID: other, name: "Ada", picture: nil, isHost: false)
        let route = MemberTapRoute.resolve(userID: other, viewerID: viewer, groupID: groupID, portrait: portrait)
        #expect(route == .tray(MemberTrayTarget(groupID: groupID, userID: other, portrait: portrait)))
    }

    @Test("The viewer's own face or row opens the full profile")
    func selfInGroup_profile() {
        #expect(MemberTapRoute.resolve(userID: viewer, viewerID: viewer, groupID: groupID) == .profile)
    }

    @Test("A face in a DM opens the full profile")
    func faceInDM_profile() {
        #expect(MemberTapRoute.resolve(userID: other, viewerID: viewer, groupID: nil) == .profile)
    }

    // MARK: - Mentions

    @Test("A mention in a group opens the tray in that group")
    func mentionInGroup() {
        let target = MemberTapRoute.mention(of: other, in: groupID, isGroup: true, counterpart: nil)
        #expect(target.place == .group(groupID))
        #expect(target.userID == other)
        #expect(target.groupID == groupID)
    }

    @Test("A mention in a DM opens the tray in that DM, with no group to act in")
    func mentionInDM() {
        let target = MemberTapRoute.mention(of: other, in: dmID, isGroup: false, counterpart: viewer)
        #expect(target.place == .directMessage(dmID, counterpart: viewer))
        #expect(target.userID == other)
        #expect(target.groupID == nil)
    }

    @Test("The same person mentioned in a group and in a DM gets two different trays")
    func mentionTargets_differByPlace() {
        let inGroup = MemberTapRoute.mention(of: other, in: groupID, isGroup: true, counterpart: nil)
        let inDM = MemberTapRoute.mention(of: other, in: groupID, isGroup: false, counterpart: nil)
        #expect(inGroup.id != inDM.id)
    }

    // MARK: - Profile origin

    @Test("View Profile from a group's tray returns to the group")
    func origin_group() {
        let target = MemberTrayTarget(groupID: groupID, userID: other)
        #expect(target.profileOrigin(heldDMID: dmID) == .groupMember(groupID))
    }

    @Test("View Profile for the person the DM is with opens as the DM's own profile")
    func origin_counterpart() {
        let byCounterpart = MemberTrayTarget(dmID: dmID, counterpart: other, userID: other)
        #expect(byCounterpart.profileOrigin(heldDMID: nil) == .directMessage)
        let byHeldDM = MemberTrayTarget(dmID: dmID, counterpart: nil, userID: other)
        #expect(byHeldDM.profileOrigin(heldDMID: dmID) == .directMessage)
    }

    @Test("View Profile for someone else mentioned in a DM opens as a mention")
    func origin_mentionInDM() {
        let target = MemberTrayTarget(dmID: dmID, counterpart: viewer, userID: other)
        #expect(target.profileOrigin(heldDMID: otherDMID) == .mention)
        #expect(target.profileOrigin(heldDMID: nil) == .mention)
    }

    // MARK: - Capsule in a DM

    @Test("The person the DM is with reads View Profile, so the DM never pushes itself")
    func dmCapsule_counterpart() {
        #expect(MemberTrayCapsule.resolveInDM(block: .notBlocked, dmID: dmID, currentDMID: dmID, isCounterpart: true) == .viewProfile)
        #expect(MemberTrayCapsule.resolveInDM(block: .notBlocked, dmID: dmID, currentDMID: dmID, isCounterpart: false) == .viewProfile)
        #expect(MemberTrayCapsule.resolveInDM(block: .notBlocked, dmID: nil, currentDMID: dmID, isCounterpart: true) == .viewProfile)
    }

    @Test("A different DM the viewer holds reads Message to it")
    func dmCapsule_otherDM_opensIt() {
        #expect(MemberTrayCapsule.resolveInDM(block: .notBlocked, dmID: otherDMID, currentDMID: dmID, isCounterpart: false) == .openChat(otherDMID))
    }

    @Test("A blocked or unknown block state, or no DM, reads View Profile", arguments: [
        (MemberTrayBlockState.blocked, true), (.unknown, true), (.notBlocked, false),
    ])
    func dmCapsule_viewProfile(_ block: MemberTrayBlockState, hasDM: Bool) {
        let capsule = MemberTrayCapsule.resolveInDM(block: block, dmID: hasDM ? otherDMID : nil, currentDMID: dmID, isCounterpart: false)
        #expect(capsule == .viewProfile)
    }

    // MARK: - A DM reads no group

    /// The viewer hosts a private group with `other` in it and holds a DM with them, so a tray that
    /// borrowed the group would show host rows or offer a chat on the group's roster.
    private func controllers() async throws -> (ConversationController, BlocklistController, SessionContainer) {
        let database = Database.mock
        _ = try database.upsertConversation(Conversation(
            id: groupID,
            members: [
                ConversationMember(userID: viewer, displayName: "", readPointer: nil),
                ConversationMember(userID: other, displayName: "", readPointer: nil),
                ConversationMember(userID: stranger, displayName: "", readPointer: nil),
            ],
            lastMessage: nil, lastActivity: Date(timeIntervalSince1970: 100), type: .group,
            viewerState: ConversationViewerState(canSilence: true, canBan: true),
            creator: viewer, isPrivate: true
        ))
        _ = try database.upsertConversation(Conversation(
            id: dmID,
            members: [
                ConversationMember(userID: viewer, displayName: "", readPointer: nil),
                ConversationMember(userID: other, displayName: "", readPointer: nil),
            ],
            lastMessage: nil, lastActivity: Date(timeIntervalSince1970: 100), type: .tipDm
        ))
        let mock = MockConversations()
        let controller = ConversationController(
            fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
            contactNaming: MockDMContactNaming(),
            database: database,
            owner: .generate()!, selfUserID: viewer
        )
        await controller.hydrateFromDatabase()
        let blocklist = BlocklistController(fetching: BlocklistControllerTests.FakeBlocklisting(), database: database)
        await blocklist.refresh()
        return (controller, blocklist, .mock)
    }

    @Test("A host's tray in a DM shows only Report, and Message only opens a DM already held, though they host a group with that person")
    func dmTray_ignoresSharedGroup() async throws {
        let (controller, blocklist, container) = try await controllers()
        try #require(controller.tipDMID(withUserID: other) == dmID)

        let inGroup = MemberTrayTarget(groupID: groupID, userID: other)
        let groupMenu = MemberTrayContent.live(for: inGroup, viewerID: viewer, sessionContainer: container, conversationController: controller, at: Date())
        try #require(groupMenu.isHostSection)

        let inThirdDM = MemberTrayTarget(dmID: otherDMID, counterpart: UserID(), userID: other)
        let menu = MemberTrayContent.live(for: inThirdDM, viewerID: viewer, sessionContainer: container, conversationController: controller, at: Date())
        #expect(menu == .directMessage)
        #expect(menu.menuRows == [.report])
        #expect(!menu.isHostSection)
        let capsule = MemberTrayCapsule.live(for: inThirdDM, viewerID: viewer, sessionContainer: container, conversationController: controller, blocklistController: blocklist)
        #expect(capsule == .openChat(dmID))

        let inThirdDMNoDM = MemberTrayTarget(dmID: otherDMID, counterpart: UserID(), userID: stranger)
        let noDMCapsule = MemberTrayCapsule.live(for: inThirdDMNoDM, viewerID: viewer, sessionContainer: container, conversationController: controller, blocklistController: blocklist)
        #expect(noDMCapsule == .viewProfile, "A DM's tray started a chat with someone the viewer has no DM with")

        let inTheirDM = MemberTrayTarget(dmID: dmID, counterpart: other, userID: other)
        let theirCapsule = MemberTrayCapsule.live(for: inTheirDM, viewerID: viewer, sessionContainer: container, conversationController: controller, blocklistController: blocklist)
        #expect(theirCapsule == .viewProfile)
    }
}
