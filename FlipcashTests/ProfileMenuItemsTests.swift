//
//  ProfileMenuItemsTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("ProfileMenuItems")
struct ProfileMenuItemsTests {

    private func dm(useE2Ee: Bool, peer: UserID = UUID()) -> Conversation {
        Conversation(
            id: .test(1),
            members: [ConversationMember(userID: peer, displayName: "Alex")],
            lastMessage: nil,
            lastActivity: .now,
            type: .tipDm,
            useE2Ee: useE2Ee
        )
    }

    @Test("An encrypted DM offers Encryption before Report and Block, with no Mute row")
    func encryptedDM() {
        let items = ProfileMenuItems.resolve(isBlocked: false, dm: dm(useE2Ee: true))
        #expect(items == [.encryption, .report, .block])
        #expect(ProfileMenuItem.encryption.title == "Encryption")
        #expect(ProfileMenuItem.encryption.systemImage == "lock")
    }

    @Test("An unencrypted DM and a profile without a DM offer only Report and Block")
    func noEncryption() {
        #expect(ProfileMenuItems.resolve(isBlocked: false, dm: dm(useE2Ee: false)) == [.report, .block])
        #expect(ProfileMenuItems.resolve(isBlocked: false, dm: nil) == [.report, .block])
    }

    @Test("The exempt Flipcash chat omits Encryption even when the flag is set")
    func exemptDM() throws {
        let peer = try #require(E2eePolicy.flipcashUserID)
        #expect(ProfileMenuItems.resolve(isBlocked: false, dm: dm(useE2Ee: true, peer: peer)) == [.report, .block])
    }

    @Test("A blocked profile offers only Report and Unblock, even with an encrypted DM", arguments: [true, false])
    func blocked(hasDM: Bool) {
        let chat = hasDM ? dm(useE2Ee: true) : nil
        #expect(ProfileMenuItems.resolve(isBlocked: true, dm: chat) == [.report, .unblock])
    }

    @Test("Only Report and Block are destructive in the main menu")
    func destructive() {
        #expect(ProfileMenuItem.report.isDestructive)
        #expect(ProfileMenuItem.block.isDestructive)
        #expect(!ProfileMenuItem.unblock.isDestructive)
        #expect(!ProfileMenuItem.encryption.isDestructive)
    }

    @Test("The host's section follows the viewer's flags")
    func moderation_followsFlags() {
        #expect(ProfileMenuItems.moderation(canSilence: true, canBan: true, isCreator: false, isSelf: false) == [.silence, .removeFromGroup])
        #expect(ProfileMenuItems.moderation(canSilence: true, canBan: false, isCreator: false, isSelf: false) == [.silence])
        #expect(ProfileMenuItems.moderation(canSilence: false, canBan: true, isCreator: false, isSelf: false) == [.removeFromGroup])
        #expect(ProfileMenuItems.moderation(canSilence: false, canBan: false, isCreator: false, isSelf: false).isEmpty)
    }

    @Test("The group's creator and the viewer get no host section")
    func moderation_neverOnCreatorOrSelf() {
        #expect(ProfileMenuItems.moderation(canSilence: true, canBan: true, isCreator: true, isSelf: false).isEmpty)
        #expect(ProfileMenuItems.moderation(canSilence: true, canBan: true, isCreator: false, isSelf: true).isEmpty)
    }
}
