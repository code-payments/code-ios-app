//
//  ConversationMembershipTests.swift
//  FlipcashTests
//

import Testing
import Foundation
import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// Group membership as the controller derives it: from the group feed, from an explicit join or
/// leave, and from a roster update naming the signed-in user.
@MainActor
@Suite("ConversationController group membership", .serialized)
struct ConversationMembershipTests {

    private func makeController(
        _ mock: MockConversations,
        selfUserID: UserID = UUID(),
        database: Database
    ) -> ConversationController {
        ConversationController(
            fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
            contactNaming: MockDMContactNaming(),
            database: database,
            owner: .generate()!, selfUserID: selfUserID
        )
    }

    private func group(
        _ byte: UInt8,
        lastActivity: TimeInterval = 0,
        members: [ConversationMember] = [],
        memberCount: UInt64 = 0,
        version: UInt64 = 0
    ) -> Conversation {
        Conversation(
            id: .test(byte),
            members: members,
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: lastActivity),
            type: .group,
            title: "Group \(byte)",
            rosterSummary: ConversationRosterSummary(memberCount: memberCount, version: version)
        )
    }

    // MARK: - Group feed

    @Test("The group feed seats membership and lists the groups")
    func groupFeedSeatsMembership() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        mock.groupFeed = [group(1, lastActivity: 100), group(2, lastActivity: 200)]
        let controller = makeController(mock, database: database)

        await controller.loadGroupFeed()

        #expect(controller.joinedGroups.map(\.id) == [.test(2), .test(1)])
        #expect(try database.getGroupMemberships() == [.test(1), .test(2)])
    }

    @Test("A group missing from a later feed leaves the list and the cache")
    func departedGroupDropsOut() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        mock.groupFeed = [group(1, lastActivity: 100), group(2, lastActivity: 200)]
        let controller = makeController(mock, database: database)

        await controller.loadGroupFeed()
        mock.groupFeed = [group(2, lastActivity: 200)]
        await controller.loadGroupFeed()

        #expect(controller.joinedGroups.map(\.id) == [.test(2)])
        #expect(try database.getGroupMemberships() == [.test(2)])
    }

    @Test("A group the feed doesn't carry stays in the store, unjoined")
    func linkedGroupSurvivesTheFeed() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        let controller = makeController(mock, database: database)
        controller.start()
        try await waitUntil { mock.streamOpened }

        // Reached by a /chat/{id} link rather than the feed.
        mock.emit(.metadataRefresh(group(9, lastActivity: 50)))
        try await waitUntil { controller.conversation(withID: .test(9)) != nil }

        mock.groupFeed = [group(1, lastActivity: 100)]
        await controller.loadGroupFeed()

        let linked = try #require(controller.conversation(withID: .test(9)))
        #expect(!controller.isMember(of: linked))
        #expect(controller.joinedGroups.map(\.id) == [.test(1)])
    }

    // MARK: - Hydration by id

    @Test("A chat hydrated by its id records no membership, in the store or the cache")
    func hydrationByIDRecordsNoMembership() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        // Reachable by `GetChat` and absent from the group feed: an invite link or a push tap into
        // a group this device has never synced.
        mock.feed = [group(9, lastActivity: 50)]
        let controller = makeController(mock, database: database)

        let hydrated = try #require(await controller.hydratedConversation(withID: .test(9)))

        // `GetChat` returns the chat, not the caller's relationship to it, so there is nothing here
        // to record. Writing the absence as a negative is the trap: it would gate a member whose
        // feed has not landed yet, and it would outlive the round trip that could correct it.
        // Membership is a positive set precisely so an unanswered question stays unanswered.
        #expect(!controller.isMember(of: hydrated))
        #expect(try database.getGroupMemberships().isEmpty)
    }

    @Test("The group feed, not the hydration, answers membership for a chat opened by id")
    func groupFeedAnswersForAHydratedChat() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        mock.feed = [group(9, lastActivity: 50)]
        let controller = makeController(mock, database: database)
        _ = await controller.hydratedConversation(withID: .test(9))

        // The viewer was already in this group — joined on another device, or reinstalled. The
        // hydration could not say so; the feed can, and does, without the screen asking again.
        mock.groupFeed = [group(9, lastActivity: 50)]
        await controller.loadGroupFeed()

        let hydrated = try #require(controller.conversation(withID: .test(9)))
        #expect(controller.isMember(of: hydrated))
        #expect(try database.getGroupMemberships() == [.test(9)])
    }

    @Test("Reopening a group held but not joined weighs it against the server's current rules")
    func reopeningUnjoinedGroupRefreshesRules() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        let minimum = { (value: Decimal) in
            ConversationRules(listener: [.minimumBalance(MinimumBalanceRequirement(amount: .usd(value)))])
        }
        var held = group(9, lastActivity: 50)
        held.rules = minimum(5)
        mock.feed = [held]
        let controller = makeController(mock, database: database)
        _ = await controller.hydratedConversation(withID: .test(9))

        // Raised while the viewer was outside the group, so no stream event carried it here.
        held.rules = minimum(50)
        mock.feed = [held]
        let reopened = try #require(await controller.hydratedConversation(withID: .test(9)))

        #expect(reopened.rules == minimum(50))
    }

    // MARK: - Reading from outside

    @Test("A non-member the listener rules admit reads the transcript without marking it read")
    func eligibleNonMemberReadsWithoutAdvancingPointer() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        mock.feed = [group(9, lastActivity: 50)]
        mock.messages = [
            ConversationMessage(id: MessageID(value: 1), senderID: nil, content: .text("hi"), date: Date(timeIntervalSince1970: 0), unreadSeq: 0),
        ]
        let controller = makeController(mock, database: database)
        controller.gateConversation = { _ in
            ConversationGate(listener: .satisfied, speaker: .satisfied, headline: .staff)
        }
        _ = await controller.hydratedConversation(withID: .test(9))
        mock.clearLatestPageQueries()

        await controller.loadMessages(for: .test(9))
        controller.advanceReadPointer(to: MessageID(value: 1), in: .test(9))

        // `AdvancePointer` is a member's write, so reading from outside leaves the pointer where it is.
        #expect(mock.latestPageQueries == [.test(9)])
        #expect(controller.readPointerSyncTasks.isEmpty)
        #expect(controller.store.unsyncedSelfReadPointers.isEmpty)
        #expect(mock.markedRead.isEmpty)
    }

    @Test("A non-member of a group with no listener rule fetches nothing")
    func nonMemberOfUnruledGroupFetchesNothing() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        mock.feed = [group(9, lastActivity: 50)]
        let controller = makeController(mock, database: database)
        _ = await controller.hydratedConversation(withID: .test(9))
        mock.clearLatestPageQueries()

        await controller.loadMessages(for: .test(9))

        // The contract gives this viewer no read, so the round trip would only come back DENIED.
        #expect(mock.latestPageQueries.isEmpty)
    }

    // MARK: - Join and leave

    @Test("A join seats membership, metadata, and the cache")
    func joinSeatsMembership() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        mock.groupFeed = [group(1, lastActivity: 100, memberCount: 7, version: 2)]
        let controller = makeController(mock, database: database)

        try await controller.join(conversationID: .test(1))

        #expect(mock.joined == [.test(1)])
        let joined = try #require(controller.conversation(withID: .test(1)))
        #expect(controller.isMember(of: joined))
        #expect(joined.rosterSummary.memberCount == 7)
        #expect(try database.getGroupMemberships() == [.test(1)])
    }

    @Test("A refused join moves nothing")
    func refusedJoinChangesNothing() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        mock.groupFeed = [group(1, lastActivity: 100)]
        mock.joinError = ErrorJoinChat.rulesNotSatisfied
        let controller = makeController(mock, database: database)

        await #expect(throws: ErrorJoinChat.rulesNotSatisfied) {
            try await controller.join(conversationID: .test(1))
        }
        #expect(controller.joinedGroups.isEmpty)
        #expect(try database.getGroupMemberships().isEmpty)
    }

    @Test("A leave drops the group from the list but keeps the chat")
    func leaveKeepsTheChat() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        mock.groupFeed = [group(1, lastActivity: 100)]
        let controller = makeController(mock, database: database)
        try await controller.join(conversationID: .test(1))

        try await controller.leave(conversationID: .test(1))

        #expect(mock.left == [.test(1)])
        // The screen the user left from is still on top, so the chat has to stay readable.
        let chat = try #require(controller.conversation(withID: .test(1)))
        #expect(!controller.isMember(of: chat))
        #expect(controller.joinedGroups.isEmpty)
        #expect(try database.getGroupMemberships().isEmpty)
    }

    @Test("A refused leave keeps membership")
    func refusedLeaveKeepsMembership() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        mock.groupFeed = [group(1, lastActivity: 100)]
        mock.leaveError = ErrorLeaveChat.unknown
        let controller = makeController(mock, database: database)
        try await controller.join(conversationID: .test(1))

        await #expect(throws: ErrorLeaveChat.unknown) {
            try await controller.leave(conversationID: .test(1))
        }
        #expect(controller.joinedGroups.map(\.id) == [.test(1)])
    }

    @Test("A leave the server has no record of still clears membership")
    func notFoundLeaveClearsMembership() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        mock.groupFeed = [group(1, lastActivity: 100)]
        mock.leaveError = ErrorLeaveChat.notFound
        let controller = makeController(mock, database: database)
        try await controller.join(conversationID: .test(1))

        try await controller.leave(conversationID: .test(1))

        // The server holds no membership to remove, so the local flag is the stale one.
        #expect(controller.joinedGroups.isEmpty)
        #expect(try database.getGroupMemberships().isEmpty)
    }

    @Test("A DM is a member chat without ever joining")
    func dmIsAlwaysAMember() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let controller = makeController(MockConversations(), database: database)
        let dm = Conversation(id: .test(4), members: [], lastMessage: nil, lastActivity: .distantPast, type: .tipDm)

        #expect(controller.isMember(of: dm))
    }

    // MARK: - Roster updates naming the user

    @Test("A roster join naming the user seats membership and the metadata it carries")
    func rosterJoinSeatsMembership() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let me = UUID()
        let mock = MockConversations()
        let controller = makeController(mock, selfUserID: me, database: database)
        controller.start()
        try await waitUntil { mock.streamOpened }
        // start()'s feed load applies an empty group feed, which drops any membership it finds, so a
        // join emitted before that load lands would be wiped.
        try await waitUntil { controller.hasResolvedFeed && !controller.isLoadingFeed }

        mock.emit(.rosterChanged(conversationID: .test(1), updates: [
            DecodedRosterUpdate(
                rosterSummary: ConversationRosterSummary(memberCount: 3, version: 1),
                change: .joined(
                    member: ConversationMember(userID: me, displayName: "me"),
                    chat: group(1, lastActivity: 100, memberCount: 3, version: 1)
                )
            )
        ]))

        try await waitUntil { controller.joinedGroups.count == 1 }
        #expect(controller.joinedGroups.map(\.id) == [.test(1)])
        #expect(try database.getGroupMemberships() == [.test(1)])
    }

    @Test("A roster leave naming the user clears membership")
    func rosterLeaveClearsMembership() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let me = UUID()
        let mock = MockConversations()
        mock.groupFeed = [group(1, lastActivity: 100, version: 1)]
        let controller = makeController(mock, selfUserID: me, database: database)
        try await controller.join(conversationID: .test(1))
        // A later activity than the joined copy's, so the feed can be told from the cache.
        mock.groupFeed = [group(1, lastActivity: 200, version: 1)]
        controller.start()
        try await waitUntil { mock.streamOpened }
        // start()'s feed load still lists the group. A leave applied before that load is marked as
        // requested would read as older than the feed, which would join the group again. The cached
        // chat sets `hasResolvedFeed` before the load begins, so wait for what only the feed carries.
        try await waitUntil { controller.conversation(withID: .test(1))?.lastActivity == Date(timeIntervalSince1970: 200) }

        mock.emit(.rosterChanged(conversationID: .test(1), updates: [
            DecodedRosterUpdate(
                rosterSummary: ConversationRosterSummary(memberCount: 0, version: 2),
                change: .left(userID: me)
            )
        ]))

        try await waitUntil { controller.joinedGroups.isEmpty }
        #expect(try database.getGroupMemberships().isEmpty)
    }

    @Test("Another member's roster change leaves the user's own membership alone")
    func otherMemberRosterChangeIsIgnored() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let me = UUID(), them = UUID()
        let mock = MockConversations()
        mock.groupFeed = [group(1, lastActivity: 100, version: 1)]
        let controller = makeController(mock, selfUserID: me, database: database)
        try await controller.join(conversationID: .test(1))
        // A later activity than the joined copy's, so the feed can be told from the cache.
        mock.groupFeed = [group(1, lastActivity: 200, version: 1)]
        controller.start()
        try await waitUntil { mock.streamOpened }
        // start()'s feed load carries the roster at version 1. Emitted before it lands, the update would
        // race it, and this test is about membership rather than which of the two wins. The cached chat
        // sets `hasResolvedFeed` before the load begins, so wait for what only the feed carries.
        try await waitUntil { controller.conversation(withID: .test(1))?.lastActivity == Date(timeIntervalSince1970: 200) }

        mock.emit(.rosterChanged(conversationID: .test(1), updates: [
            DecodedRosterUpdate(
                rosterSummary: ConversationRosterSummary(memberCount: 1, version: 2),
                change: .left(userID: them)
            )
        ]))

        try await waitUntil { controller.conversation(withID: .test(1))?.rosterSummary.version == 2 }
        #expect(controller.joinedGroups.map(\.id) == [.test(1)])
    }

    @Test("A group feed requested before a roster change keeps the newer roster, on screen and in the cache")
    func staleGroupFeedKeepsNewerRoster() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let me = UUID(), them = UUID()
        let members = [ConversationMember(userID: me, displayName: "me"), ConversationMember(userID: them, displayName: "them")]
        let mock = MockConversations()
        mock.groupFeed = [group(1, lastActivity: 100, members: members, memberCount: 2, version: 1)]
        let controller = makeController(mock, selfUserID: me, database: database)
        try await controller.join(conversationID: .test(1))
        mock.groupFeed = [group(1, lastActivity: 200, members: members, memberCount: 2, version: 1)]
        mock.holdGroupFeed()
        controller.start()
        try await waitUntil { mock.streamOpened && mock.groupFeedCalls == 1 }

        mock.emit(.rosterChanged(conversationID: .test(1), updates: [
            DecodedRosterUpdate(
                rosterSummary: ConversationRosterSummary(memberCount: 1, version: 2),
                change: .left(userID: them)
            )
        ]))
        try await waitUntil { controller.conversation(withID: .test(1))?.rosterSummary.version == 2 }
        mock.releaseGroupFeed()

        // The feed's later activity shows it has landed in both places.
        let landed = Date(timeIntervalSince1970: 200)
        try await waitUntil { try database.getConversations().first?.lastActivity == landed }
        let shown = try #require(controller.conversation(withID: .test(1)))
        let cached = try #require(try database.getConversations().first)
        for conversation in [shown, cached] {
            #expect(conversation.lastActivity == landed)
            #expect(conversation.rosterSummary == ConversationRosterSummary(memberCount: 1, version: 2))
            #expect(conversation.members.map(\.userID) == [me])
        }
    }

    @Test("A join response older than the held roster still seats the viewer on it")
    func staleJoinResponseSeatsViewer() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let me = UUID()
        let mock = MockConversations()
        mock.groupFeed = [group(1, members: [ConversationMember(userID: me, displayName: "me")], memberCount: 2, version: 5)]
        let controller = makeController(mock, selfUserID: me, database: database)
        controller.hold(group(1, memberCount: 3, version: 6))

        try await controller.join(conversationID: .test(1))

        let conversation = try #require(controller.joinedGroups.first)
        #expect(conversation.members.map(\.userID) == [me])
        #expect(conversation.rosterSummary == ConversationRosterSummary(memberCount: 3, version: 6))
    }

    // MARK: - Private group requests

    @Test("A requested group that lists the viewer is seated as joined")
    func refreshSeatsAdmission() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let me = UUID()
        let mock = MockConversations()
        var admitted = group(1, members: [ConversationMember(userID: me, displayName: "me")], memberCount: 2)
        admitted.isPrivate = true
        mock.feed = [admitted]
        let controller = makeController(mock, selfUserID: me, database: database)

        let fresh = await controller.refreshRequestedGroup(.test(1))

        #expect(fresh?.id == .test(1))
        #expect(controller.joinedGroups.map(\.id) == [.test(1)])
    }

    @Test("A requested group still waiting is held without joining")
    func refreshHoldsPending() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        var pending = group(1)
        pending.isPrivate = true
        pending.inLobby = true
        mock.feed = [pending]
        let controller = makeController(mock, database: database)

        let fresh = await controller.refreshRequestedGroup(.test(1))

        #expect(fresh?.inLobby == true)
        #expect(controller.conversation(withID: .test(1)) != nil)
        #expect(controller.joinedGroups.isEmpty)
    }

    @Test("A failed refresh returns nil")
    func refreshFailure() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let controller = makeController(MockConversations(), database: database)

        #expect(await controller.refreshRequestedGroup(.test(9)) == nil)
    }

    // MARK: - Approved join analytics

    @Test("Approved lobby admission via refreshRequestedGroup fires Group: Joined once with Approved By")
    func approvedJoinViaRefreshFiresOnce() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let me = UUID()
        let host = UUID()
        let mock = MockConversations()
        let defaults = UserDefaults(suiteName: "approved-refresh-\(UUID())")!
        let lobbyRequests = LobbyRequests(
            defaults: defaults,
            owner: KeyPair.generate()!.publicKey,
            enterLobby: { id in
                Lobby(conversation: Conversation(id: id, members: [], lastMessage: nil, lastActivity: .now, type: .group, isPrivate: true, inLobby: true), enteredAt: .now)
            },
            leaveLobby: { _ in }
        )
        _ = try await lobbyRequests.request(.test(1))

        var admitted = group(1, members: [ConversationMember(userID: me, displayName: "me")], memberCount: 5)
        admitted.isPrivate = true
        admitted.lastMessage = ConversationMessage(
            id: MessageID(value: 1),
            senderID: nil,
            content: .system(fallbackText: "Host added you", event: .userJoined(userID: me, admittedBy: host)),
            date: .now,
            unreadSeq: 1
        )
        mock.feed = [admitted]

        let controller = makeController(mock, selfUserID: me, database: database)
        controller.lobbyRequests = lobbyRequests

        let first = await Analytics.recordingSendsAsync {
            _ = await controller.refreshRequestedGroup(.test(1))
        }
        let event = try first.single
        #expect(event.name == "Group: Joined")
        #expect(event.properties["State"] as? String == "Success")
        #expect(event.properties["Error"] == nil)
        #expect(event.properties["Member Count"] as? Double == 4)
        #expect(event.properties["Gated"] as? Bool == false)
        #expect(event.properties["Chat ID"] as? String == ConversationID.test(1).data.hexString())
        #expect(event.properties["Join Method"] as? String == "Approved")
        #expect(event.properties["Source"] == nil)
        #expect(event.properties["Inviter ID"] == nil)
        #expect(event.properties["Approved By"] as? String == host.data.hexString())
        #expect(lobbyRequests.requestedAt(.test(1)) == nil)

        // A second refresh does not fire again.
        let second = await Analytics.recordingSendsAsync {
            _ = await controller.refreshRequestedGroup(.test(1))
        }
        #expect(second.isEmpty)
    }

    @Test("Approved lobby admission via roster stream fires Group: Joined once and omits self admitter")
    func approvedJoinViaRosterStreamFiresOnce() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let me = UUID()
        let host = UUID()
        let mock = MockConversations()

        var pending = group(2, memberCount: 3, version: 1)
        pending.isPrivate = true
        pending.inLobby = true
        mock.feed = [pending]

        let controller = makeController(mock, selfUserID: me, database: database)

        var admitted = group(2, members: [ConversationMember(userID: me, displayName: "me")], memberCount: 4, version: 2)
        admitted.isPrivate = true
        admitted.lastMessage = ConversationMessage(
            id: MessageID(value: 2),
            senderID: nil,
            content: .system(fallbackText: "Host added you", event: .userJoined(userID: me, admittedBy: host)),
            date: .now,
            unreadSeq: 1
        )

        let sent = await Analytics.recordingSendsAsync {
            controller.start()
            do {
                try await waitUntil { mock.streamOpened }
                _ = await controller.refreshRequestedGroup(.test(2))
                mock.emit(.rosterChanged(conversationID: .test(2), updates: [
                    DecodedRosterUpdate(
                        rosterSummary: ConversationRosterSummary(memberCount: 4, version: 2),
                        change: .joined(member: ConversationMember(userID: me, displayName: "me"), chat: admitted)
                    )
                ]))
                try await waitUntil { controller.joinedGroups.contains { $0.id == .test(2) } }
                // A duplicate roster update does not fire Group: Joined a second time.
                mock.emit(.rosterChanged(conversationID: .test(2), updates: [
                    DecodedRosterUpdate(
                        rosterSummary: ConversationRosterSummary(memberCount: 4, version: 3),
                        change: .joined(member: ConversationMember(userID: me, displayName: "me"), chat: admitted)
                    )
                ]))
                try await waitUntil { controller.conversation(withID: .test(2))?.rosterSummary.version == 3 }
            } catch {
                Issue.record(error)
            }
        }

        let joinedEvents = sent.filter { $0.name == "Group: Joined" }
        let event = try joinedEvents.single
        #expect(event.properties["State"] as? String == "Success")
        #expect(event.properties["Member Count"] as? Double == 3)
        #expect(event.properties["Gated"] as? Bool == false)
        #expect(event.properties["Chat ID"] as? String == ConversationID.test(2).data.hexString())
        #expect(event.properties["Join Method"] as? String == "Approved")
        #expect(event.properties["Approved By"] as? String == host.data.hexString())

        // Self-admitter is ignored by helper.
        var selfAdmitted = admitted
        selfAdmitted.lastMessage = ConversationMessage(
            id: MessageID(value: 3),
            senderID: nil,
            content: .system(fallbackText: "You joined", event: .userJoined(userID: me, admittedBy: me)),
            date: .now,
            unreadSeq: 3
        )
        #expect(ConversationController.admitterID(from: selfAdmitted, selfUserID: me) == nil)
    }

    @Test("Non-lobby roster join, community join, and seatCreatedGroup do not fire approved Group: Joined")
    func nonLobbyJoinsDoNotFireApproved() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let me = UUID()
        let mock = MockConversations()
        mock.groupFeed = [group(3, memberCount: 2, version: 1)]
        let controller = makeController(mock, selfUserID: me, database: database)

        let sent = await Analytics.recordingSendsAsync {
            do {
                try await controller.join(conversationID: .test(3))
            } catch {
                Issue.record(error)
            }
            controller.seatCreatedGroup(group(4, memberCount: 1, version: 1))
        }
        #expect(sent.filter { $0.name == "Group: Joined" }.isEmpty)
    }

    @Test("Stream .joined during an in-flight invite join does not emit Approved and failed invite keeps pending request")
    func inFlightInviteJoinSuppressesApproved() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let me = UUID()
        let inviter = UUID()
        let mock = MockConversations()

        let defaults = UserDefaults(suiteName: "inflight-invite-\(UUID())")!
        let lobbyRequests = LobbyRequests(
            defaults: defaults,
            owner: KeyPair.generate()!.publicKey,
            enterLobby: { id in
                Lobby(conversation: Conversation(id: id, members: [], lastMessage: nil, lastActivity: .now, type: .group, isPrivate: true, inLobby: true), enteredAt: .now)
            },
            leaveLobby: { _ in }
        )
        _ = try await lobbyRequests.request(.test(5))

        var pending = group(5, memberCount: 3, version: 1)
        pending.isPrivate = true
        pending.inLobby = true
        mock.feed = [pending]

        let controller = makeController(mock, selfUserID: me, database: database)
        controller.lobbyRequests = lobbyRequests
        controller.start()
        try await waitUntil { mock.streamOpened }
        _ = await controller.refreshRequestedGroup(.test(5))

        var joinedViaInvite = group(5, members: [ConversationMember(userID: me, displayName: "me")], memberCount: 4, version: 2)
        joinedViaInvite.isPrivate = true
        joinedViaInvite.lastMessage = ConversationMessage(
            id: MessageID(value: 5),
            senderID: nil,
            content: .system(fallbackText: "You joined with invite", event: .userJoinedViaInvite(userID: me, invitedBy: inviter)),
            date: .now,
            unreadSeq: 1
        )

        @MainActor
        final class JoinGate {
            var started = false
            var continuation: CheckedContinuation<Conversation, Error>?
        }

        let gate = JoinGate()
        mock.joinChatHandler = { _ in
            try await withCheckedThrowingContinuation { continuation in
                Task { @MainActor in
                    gate.started = true
                    gate.continuation = continuation
                }
            }
        }

        let invite = InviteJoinParameters(
            token: InviteToken(data: Data(repeating: 1, count: 32)),
            secretEnvelope: InviteSecretEnvelope(scheme: 1, nonce: Data([1]), ciphertext: Data([2]))
        )

        let sent = await Analytics.recordingSendsAsync {
            let joinTask = Task {
                try await controller.join(conversationID: .test(5), invite: invite)
            }
            do {
                try await waitUntil { gate.started }
                mock.emit(.rosterChanged(conversationID: .test(5), updates: [
                    DecodedRosterUpdate(
                        rosterSummary: ConversationRosterSummary(memberCount: 4, version: 2),
                        change: .joined(member: ConversationMember(userID: me, displayName: "me"), chat: joinedViaInvite)
                    )
                ]))
                try await waitUntil { controller.joinedGroups.contains { $0.id == .test(5) } }
                // Pending request was not consumed by the stream event while invite join was in flight.
                #expect(lobbyRequests.requestedAt(.test(5)) != nil)

                gate.continuation?.resume(returning: joinedViaInvite)
                _ = try await joinTask.value
            } catch {
                Issue.record(error)
            }
        }

        #expect(sent.filter { $0.name == "Group: Joined" }.isEmpty)
        // Settled invite join consumed the pending request via seatJoined.
        #expect(lobbyRequests.requestedAt(.test(5)) == nil)

        // A failed invite join leaves a pending lobby request intact even if a group feed arrives mid-flight.
        _ = try await lobbyRequests.request(.test(6))
        var group6 = group(6, members: [ConversationMember(userID: me, displayName: "me")], memberCount: 3, version: 1)
        group6.isPrivate = true
        mock.groupFeed = [group6]
        let failGate = JoinGate()
        mock.joinChatHandler = { _ in
            try await withCheckedThrowingContinuation { continuation in
                Task { @MainActor in
                    failGate.started = true
                    failGate.continuation = continuation
                }
            }
        }
        let failTask = Task {
            try await controller.join(conversationID: .test(6), invite: invite)
        }
        try await waitUntil { failGate.started }
        await controller.loadGroupFeed()
        #expect(lobbyRequests.requestedAt(.test(6)) != nil)
        failGate.continuation?.resume(throwing: ErrorJoinChat.inviteExpired)
        _ = try? await failTask.value
        #expect(lobbyRequests.requestedAt(.test(6)) != nil)

        // Even outside an in-flight invite join, a .userJoinedViaInvite lastMessage or non-private
        // group never emits Approved.
        _ = try await lobbyRequests.request(.test(10))
        var crossDeviceInvite = group(10, members: [ConversationMember(userID: me, displayName: "me")], memberCount: 3, version: 1)
        crossDeviceInvite.isPrivate = true
        crossDeviceInvite.lastMessage = ConversationMessage(
            id: MessageID(value: 10),
            senderID: nil,
            content: .system(fallbackText: "You joined with invite", event: .userJoinedViaInvite(userID: me, invitedBy: inviter)),
            date: .now,
            unreadSeq: 1
        )
        _ = try await lobbyRequests.request(.test(11))
        let publicGroup = group(11, members: [ConversationMember(userID: me, displayName: "me")], memberCount: 3, version: 1)
        mock.groupFeed = [crossDeviceInvite, publicGroup]
        let guarded = await Analytics.recordingSendsAsync {
            await controller.loadGroupFeed()
        }
        #expect(guarded.filter { $0.name == "Group: Joined" }.isEmpty)
    }

    @Test("AlreadyMember from enterLobby followed by refreshRequestedGroup emits Approved Group: Joined once")
    func alreadyMemberFollowedByRefreshEmitsApproved() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let me = UUID()
        let host = UUID()
        let mock = MockConversations()
        let defaults = UserDefaults(suiteName: "already-member-\(UUID())")!
        var enterCalls = 0
        let lobbyRequests = LobbyRequests(
            defaults: defaults,
            owner: KeyPair.generate()!.publicKey,
            enterLobby: { id in
                enterCalls += 1
                if enterCalls == 1 {
                    return Lobby(conversation: Conversation(id: id, members: [], lastMessage: nil, lastActivity: .now, type: .group, isPrivate: true, inLobby: true), enteredAt: .now)
                }
                throw ErrorEnterLobby.alreadyMember
            },
            leaveLobby: { _ in }
        )
        _ = try await lobbyRequests.request(.test(7))

        var admitted = group(7, members: [ConversationMember(userID: me, displayName: "me")], memberCount: 6)
        admitted.isPrivate = true
        admitted.lastMessage = ConversationMessage(
            id: MessageID(value: 7),
            senderID: nil,
            content: .system(fallbackText: "Host added you", event: .userJoined(userID: me, admittedBy: host)),
            date: .now,
            unreadSeq: 1
        )
        mock.feed = [admitted]

        let controller = makeController(mock, selfUserID: me, database: database)
        controller.lobbyRequests = lobbyRequests

        let outcome = try await lobbyRequests.request(.test(7))
        #expect(outcome == .alreadyMember)
        #expect(lobbyRequests.requestedAt(.test(7)) != nil)

        let sent = await Analytics.recordingSendsAsync {
            _ = await controller.refreshRequestedGroup(.test(7))
        }
        let event = try sent.filter { $0.name == "Group: Joined" }.single
        #expect(event.properties["Join Method"] as? String == "Approved")
        #expect(event.properties["Approved By"] as? String == host.data.hexString())
        #expect(lobbyRequests.requestedAt(.test(7)) == nil)
    }

    @Test("Cancelling a lobby request clears held inLobby so a later join emits no Approved Group: Joined")
    func cancelClearsHeldInLobby() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let me = UUID()
        let mock = MockConversations()
        let defaults = UserDefaults(suiteName: "cancel-clears-\(UUID())")!
        let lobbyRequests = LobbyRequests(
            defaults: defaults,
            owner: KeyPair.generate()!.publicKey,
            enterLobby: { id in
                Lobby(conversation: Conversation(id: id, members: [], lastMessage: nil, lastActivity: .now, type: .group, isPrivate: true, inLobby: true), enteredAt: .now)
            },
            leaveLobby: { _ in }
        )
        _ = try await lobbyRequests.request(.test(8))

        var pending = group(8, memberCount: 3, version: 1)
        pending.isPrivate = true
        pending.inLobby = true
        mock.feed = [pending]

        let controller = makeController(mock, selfUserID: me, database: database)
        controller.lobbyRequests = lobbyRequests
        _ = await controller.refreshRequestedGroup(.test(8))
        #expect(controller.conversation(withID: .test(8))?.inLobby == true)

        try await lobbyRequests.cancel(.test(8))
        #expect(controller.conversation(withID: .test(8))?.inLobby == false)

        var laterJoined = group(8, members: [ConversationMember(userID: me, displayName: "me")], memberCount: 4, version: 2)
        laterJoined.isPrivate = true
        mock.groupFeed = [laterJoined]

        let sent = await Analytics.recordingSendsAsync {
            await controller.loadGroupFeed()
        }
        #expect(sent.filter { $0.name == "Group: Joined" }.isEmpty)
    }

    @Test("Duplicate group IDs in a feed do not crash and emit Approved Group: Joined once")
    func duplicateGroupFeedIDsEmitOnce() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let me = UUID()
        let mock = MockConversations()
        let defaults = UserDefaults(suiteName: "dup-feed-\(UUID())")!
        let lobbyRequests = LobbyRequests(
            defaults: defaults,
            owner: KeyPair.generate()!.publicKey,
            enterLobby: { id in
                Lobby(conversation: Conversation(id: id, members: [], lastMessage: nil, lastActivity: .now, type: .group, isPrivate: true, inLobby: true), enteredAt: .now)
            },
            leaveLobby: { _ in }
        )
        _ = try await lobbyRequests.request(.test(9))

        var admitted = group(9, members: [ConversationMember(userID: me, displayName: "me")], memberCount: 4, version: 1)
        admitted.isPrivate = true
        mock.groupFeed = [admitted]
        mock.archivedGroupFeed = [admitted]

        let controller = makeController(mock, selfUserID: me, database: database)
        controller.lobbyRequests = lobbyRequests

        let sent = await Analytics.recordingSendsAsync {
            await controller.loadGroupFeed()
        }
        let event = try sent.filter { $0.name == "Group: Joined" }.single
        #expect(event.properties["Join Method"] as? String == "Approved")
        #expect(event.properties["Chat ID"] as? String == ConversationID.test(9).data.hexString())
    }
}
