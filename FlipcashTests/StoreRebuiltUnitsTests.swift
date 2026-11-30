//
//  StoreRebuiltUnitsTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// Design test 12: what the session does differently for a store unit this launch rebuilt empty.
@MainActor
@Suite("Store rebuilt units")
struct StoreRebuiltUnitsTests {

    private let verified = Profile(displayName: "Test User", phone: .mock, email: nil)

    // MARK: - profile -

    @Test("12a: with profile rebuilt, the first fetch of a phone-verified profile doesn't report a linked phone")
    func profileRebuiltSkipsFirstPhoneLinked() {
        var event = PhoneLinkedEvent(profileRebuilt: true)

        let reported = event.shouldReport(fetched: verified, stored: nil)
        #expect(!reported)
    }

    @Test("12a: the skip covers one fetch; a phone linked after it reports")
    func profileRebuiltSkipsOnlyOneFetch() {
        var event = PhoneLinkedEvent(profileRebuilt: true)
        let unverified = Profile(displayName: "Test User", phone: nil as Phone?, email: nil)

        let first = event.shouldReport(fetched: unverified, stored: nil)
        let second = event.shouldReport(fetched: verified, stored: unverified)
        #expect(!first)
        #expect(second)
    }

    @Test("12a: without a rebuild, a phone first seen on a fetch reports")
    func keptProfileReportsNewPhone() {
        var event = PhoneLinkedEvent(profileRebuilt: false)

        let first = event.shouldReport(fetched: verified, stored: nil)
        let second = event.shouldReport(fetched: verified, stored: verified)
        #expect(first)
        #expect(!second)
    }

    // MARK: - blocklist -

    @Test("12b: with blocklist rebuilt, a blocked DM stays hidden until the refresh lands")
    func blocklistRebuiltKeepsBlockedDMHidden() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let me = UUID()
        let blocked = UUID()
        let (controller, blocklist, fake, _) = try await makeHiddenDM(me: me, blocked: blocked, database: database)

        controller.followBlocklist(blocklist, blocklistRebuilt: true)
        #expect(controller.conversations.map(\.isHidden) == [true])

        fake.page = [BlockedUserProfile(userID: blocked, blockedAt: .init(timeIntervalSince1970: 1), displayName: "Blocked", avatarBlurhash: nil)]
        await blocklist.refresh()
        #expect(controller.conversations.map(\.isHidden) == [true])
    }

    @Test("12b: with blocklist rebuilt, a DM feed load before the refresh keeps the server's hidden flag")
    func blocklistRebuiltFeedLoadKeepsHidden() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let me = UUID()
        let blocked = UUID()
        let (controller, blocklist, _, mock) = try await makeHiddenDM(me: me, blocked: blocked, database: database)
        controller.followBlocklist(blocklist, blocklistRebuilt: true)

        mock.feed = [hiddenDM(me: me, blocked: blocked)]
        _ = await controller.loadFeed(type: .tipDm)

        #expect(controller.conversations.map(\.isHidden) == [true])
        #expect(try database.getConversations().map(\.isHidden) == [true])
    }

    @Test("12b: with blocklist rebuilt, a block before the refresh hides that DM and un-hides none")
    func blocklistRebuiltBlockBeforeRefreshOnlyHides() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let me = UUID()
        let others = [UUID(), UUID(), UUID()]
        for (index, other) in others.enumerated() {
            _ = try database.upsertConversation(dm(me: me, with: other, id: .test(UInt8(index + 1)), hidden: index < 2))
        }
        let (controller, blocklist, fake, _) = try await makeController(me: me, database: database)
        controller.followBlocklist(blocklist, blocklistRebuilt: true)

        try await blocklist.block(userID: others[2], displayName: "Third", avatarBlurhash: nil)

        #expect(controller.conversations.allSatisfy { $0.isHidden })
        // `setHidden` lands in the store on the conversation's next write; the two the server hid stay hidden.
        let stored = try database.getConversations()
        #expect(stored.count == 3)
        #expect(stored.filter { $0.isHidden }.count == 2)

        fake.page = []
        await blocklist.refresh()
        #expect(controller.conversations.allSatisfy { !$0.isHidden })
    }

    @Test("12b: without a rebuild, the reconcile runs now against the cached blocklist")
    func keptBlocklistReconcilesNow() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let me = UUID()
        let blocked = UUID()
        let (controller, blocklist, _, _) = try await makeHiddenDM(me: me, blocked: blocked, database: database)

        // The cached list is empty here, so this shows the un-hide the rebuilt path skips.
        controller.followBlocklist(blocklist, blocklistRebuilt: false)
        #expect(controller.conversations.map(\.isHidden) == [false])
    }

    // MARK: - Helpers -

    /// A controller hydrated from `database` holding one hidden DM with `blocked`, and a blocklist
    /// controller over the same store whose cached list is empty, as after a `blocklist` rebuild.
    private func makeHiddenDM(
        me: UserID,
        blocked: UserID,
        database: Database
    ) async throws -> (ConversationController, BlocklistController, BlocklistControllerTests.FakeBlocklisting, MockConversations) {
        _ = try database.upsertConversation(hiddenDM(me: me, blocked: blocked))
        let made = try await makeController(me: me, database: database)
        try #require(made.0.conversations.map(\.isHidden) == [true])
        return made
    }

    /// A controller hydrated from `database`, and a blocklist controller over the same store whose
    /// cached list is empty, as after a `blocklist` rebuild.
    private func makeController(
        me: UserID,
        database: Database
    ) async throws -> (ConversationController, BlocklistController, BlocklistControllerTests.FakeBlocklisting, MockConversations) {
        let mock = MockConversations()
        let controller = ConversationController(
            fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
            contactNaming: MockDMContactNaming(),
            database: database,
            owner: .generate()!, selfUserID: me
        )
        await controller.hydrateFromDatabase()

        let fake = BlocklistControllerTests.FakeBlocklisting()
        return (controller, BlocklistController(fetching: fake, database: database), fake, mock)
    }

    /// The DM with `blocked`, hidden as the server sends and the store keeps it.
    private func hiddenDM(me: UserID, blocked: UserID) -> Conversation {
        dm(me: me, with: blocked, id: .test(1), hidden: true)
    }

    private func dm(me: UserID, with other: UserID, id: ConversationID, hidden: Bool) -> Conversation {
        Conversation(
            id: id,
            members: [
                ConversationMember(userID: me, displayName: "", readPointer: nil),
                ConversationMember(userID: other, displayName: "", readPointer: nil),
            ],
            lastMessage: nil, lastActivity: Date(timeIntervalSince1970: 100), type: .tipDm, isHidden: hidden
        )
    }
}
