//
//  ChatTranscriptSyncTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// Opening a chat fetches only what ``ChatTranscriptSync/plan(trigger:cursor:feedHead:)`` asks for: a
/// chat whose stored transcript reaches the feed's head reads from disk and refreshes reactions alone.
@MainActor
@Suite("Chat transcript sync")
struct ChatTranscriptSyncTests {

    private let id = ConversationID.test(1)

    private func makeController(_ mock: MockConversations, database: Database = try! Database.makeTemp().database) -> ConversationController {
        ConversationController(
            fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
            contactNaming: MockDMContactNaming(),
            database: database,
            owner: .generate()!, selfUserID: UUID()
        )
    }

    private func message(_ id: UInt64) -> ConversationMessage {
        ConversationMessage(id: MessageID(value: id), senderID: nil, content: .text("m\(id)"), date: Date(timeIntervalSince1970: TimeInterval(id)), unreadSeq: id, eventSequence: id)
    }

    /// A controller whose feed reports `head` for the chat (0 for none) and whose transcript holds
    /// 1...40 with its cursor at 40, loaded by the feed's backfill. The page that backfill fetched is
    /// forgotten, so the counts that follow are the sync's own.
    private func makeLoadedController(_ mock: MockConversations, head: UInt64) async throws -> ConversationController {
        mock.feed = [Conversation(id: id, members: [], lastMessage: nil, lastActivity: Date(timeIntervalSince1970: 100), latestEventSequence: head)]
        mock.messages = (1...40).map(message)
        let controller = makeController(mock)
        await controller.loadFeed()
        try #require(controller.messages(for: id).last?.id.value == 40)
        mock.clearLatestPageQueries()
        return controller
    }

    @Test("a chat stored up to its feed head opens from disk with one reaction refresh")
    func currentChatFetchesNoMessages() async throws {
        let mock = MockConversations()
        let controller = try await makeLoadedController(mock, head: 40)

        #expect(await controller.syncTranscript(for: id, trigger: .open))

        #expect(mock.latestPageQueries.isEmpty)
        #expect(mock.deltaAfterSequences.isEmpty)
        #expect(mock.reactionSummaryRequests.count == 1)
    }

    @Test("a chat behind its feed head catches up from the cursor, not with a newest page")
    func behindChatFetchesDelta() async throws {
        let mock = MockConversations()
        let controller = try await makeLoadedController(mock, head: 45)
        mock.deltaBatches = [MockConversations.DeltaBatch(messages: (41...45).map(message), checkpoint: 45)]
        mock.deltaHead = 45

        #expect(await controller.syncTranscript(for: id, trigger: .open))

        #expect(mock.latestPageQueries.isEmpty)
        #expect(mock.deltaAfterSequences == [40])
        #expect(mock.reactionSummaryRequests.count == 1)
        #expect(controller.messages(for: id).last?.id.value == 45)
    }

    @Test("a chat with no feed head catches up from the cursor")
    func unknownHeadFetchesDelta() async throws {
        let mock = MockConversations()
        let controller = try await makeLoadedController(mock, head: 0)
        mock.deltaHead = 40

        #expect(await controller.syncTranscript(for: id, trigger: .open))

        #expect(mock.latestPageQueries.isEmpty)
        #expect(mock.deltaAfterSequences == [40])
    }

    @Test("an open while the event stream is quiet asks the server even when the held head matches the cursor")
    func quietStreamFetchesDelta() async throws {
        let mock = MockConversations()
        let controller = try await makeLoadedController(mock, head: 40)
        mock.streamIsHealthy = false
        mock.deltaHead = 40

        #expect(await controller.syncTranscript(for: id, trigger: .open))

        #expect(mock.latestPageQueries.isEmpty)
        #expect(mock.deltaAfterSequences == [40])
        #expect(mock.reactionSummaryRequests.count == 1)
    }

    @Test("backgrounding drops the held transcript head even when the stream still appears healthy")
    func backgroundDropsHeldHead() async throws {
        let mock = MockConversations()
        let controller = try await makeLoadedController(mock, head: 40)
        mock.deltaBatches = [.init(messages: [message(41)], checkpoint: 41)]
        mock.deltaHead = 41

        controller.handleBackground()

        #expect(await controller.syncTranscript(for: id, trigger: .open))
        #expect(controller.messages(for: id).last?.id.value == 41)
        #expect(mock.deltaAfterSequences == [40])
        #expect(mock.latestPageQueries.isEmpty)
    }

    @Test("a feed read begun before backgrounding cannot restore the old transcript head")
    func interruptedFeedCannotRestoreHeldHead() async throws {
        let mock = MockConversations()
        mock.groupFeed = [Conversation(id: id, members: [], lastMessage: nil, lastActivity: Date(timeIntervalSince1970: 40), type: .group, latestEventSequence: 40)]
        mock.messages = (1...40).map(message)
        let controller = makeController(mock)
        await controller.loadFeed()
        try #require(controller.messages(for: id).last?.id.value == 40)

        let groupFeedCalls = mock.groupFeedCalls
        mock.holdGroupFeed()
        defer { mock.releaseGroupFeed() }
        let oldFeed = Task { await controller.loadGroupFeed() }
        try await waitUntil { mock.groupFeedCalls > groupFeedCalls }
        controller.handleBackground()
        mock.releaseGroupFeed()
        _ = await oldFeed.value

        mock.deltaBatches = [.init(messages: [message(41)], checkpoint: 41)]
        mock.deltaHead = 41
        #expect(await controller.syncTranscript(for: id, trigger: .open))
        #expect(controller.messages(for: id).last?.id.value == 41)
        #expect(mock.deltaAfterSequences == [40])
    }

    @Test("reconnecting drops the held transcript head while the refreshed feed is pending")
    func reconnectDropsHeldHead() async throws {
        let mock = MockConversations()
        mock.groupFeed = [Conversation(id: id, members: [], lastMessage: nil, lastActivity: Date(timeIntervalSince1970: 40), type: .group, latestEventSequence: 40)]
        mock.messages = (1...40).map(message)
        let controller = makeController(mock)
        controller.start()
        defer { controller.stop() }
        try await waitUntil { mock.connectionStateStreamOpened }
        mock.emitConnectionState(.live)
        await controller.loadFeed()
        try #require(controller.messages(for: id).last?.id.value == 40)

        let groupFeedCalls = mock.groupFeedCalls
        mock.holdGroupFeed()
        defer { mock.releaseGroupFeed() }
        mock.deltaBatches = [.init(messages: [message(41)], checkpoint: 41)]
        mock.deltaHead = 41
        mock.emitConnectionState(.disconnected)
        mock.emitConnectionState(.live)
        try await waitUntil { mock.groupFeedCalls > groupFeedCalls }

        #expect(await controller.syncTranscript(for: id, trigger: .open))
        #expect(controller.messages(for: id).last?.id.value == 41)
        #expect(mock.deltaAfterSequences == [40])
    }

    @Test("a feed read begun after backgrounding seats the held transcript head again")
    func feedAfterBackgroundRestoresHeldHead() async throws {
        let mock = MockConversations()
        let controller = try await makeLoadedController(mock, head: 40)

        controller.handleBackground()
        await controller.loadFeed()

        #expect(await controller.syncTranscript(for: id, trigger: .open))
        #expect(mock.deltaAfterSequences.isEmpty)
        #expect(mock.latestPageQueries.isEmpty)
        #expect(mock.reactionSummaryRequests.count == 1)
    }

    @Test("an open before the feed cache lands plans from the stored cursor, not with a newest page")
    func openBeforeHydratePlansFromStoredCursor() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertConversation(Conversation(id: id, members: [], lastMessage: nil, lastActivity: Date(timeIntervalSince1970: 40), latestEventSequence: 40))
        try database.persistMessages((1...40).map(message), cursor: 40, conversationID: id)
        try #require(try database.catchupCursor(conversationID: id) == 40)
        let mock = MockConversations()
        mock.deltaHead = 40
        let controller = makeController(mock, database: database)

        #expect(await controller.syncTranscript(for: id, trigger: .open))

        #expect(mock.latestPageQueries.isEmpty)
        #expect(mock.deltaAfterSequences == [40])
    }

    @Test("a chat never loaded opens with the newest page, which carries its reactions")
    func neverLoadedFetchesNewestPage() async {
        let mock = MockConversations()
        mock.messages = (1...40).map(message)
        let controller = makeController(mock)

        #expect(await controller.syncTranscript(for: id, trigger: .open))

        #expect(mock.latestPageQueries == [id])
        #expect(mock.deltaAfterSequences.isEmpty)
        #expect(mock.reactionSummaryRequests.isEmpty)
    }

    @Test("a resume with no cursor fetches the newest page, not a delta from zero")
    func resumeWithoutCursorFetchesNewestPage() async {
        let mock = MockConversations()
        mock.messages = (1...40).map(message)
        let controller = makeController(mock)

        #expect(await controller.syncTranscript(for: id, trigger: .resume))

        #expect(mock.latestPageQueries == [id])
        #expect(mock.deltaAfterSequences.isEmpty)
    }

    @Test("a resume asks the server even when the held head matches the cursor")
    func resumeAlwaysFetchesDelta() async throws {
        let mock = MockConversations()
        let controller = try await makeLoadedController(mock, head: 40)
        mock.deltaHead = 40

        #expect(await controller.syncTranscript(for: id, trigger: .resume))

        #expect(mock.deltaAfterSequences == [40])
        #expect(mock.reactionSummaryRequests.count == 1)
    }

    @Test("an open during a catch-up waits for it and adds no delta once it reached the head")
    func openWaitsForRunningCatchUp() async throws {
        let mock = MockConversations()
        let controller = try await makeLoadedController(mock, head: 45)
        mock.deltaBatches = [MockConversations.DeltaBatch(messages: (41...45).map(message), checkpoint: 45)]
        mock.deltaHead = 45

        mock.holdDelta()
        let running = Task { await controller.catchUp(conversationID: id) }
        try await waitUntil { mock.deltaAfterSequences.count == 1 }

        let open = Task {
            let reachedHead = await controller.syncTranscript(for: id, trigger: .open)
            return (reachedHead, controller.messages(for: id).last?.id.value)
        }
        for _ in 0..<10 { await Task.yield() }
        #expect(mock.reactionSummaryRequests.isEmpty)
        mock.releaseDelta()
        await running.value
        let (reachedHead, newest) = await open.value

        #expect(reachedHead)
        #expect(newest == 45)
        #expect(mock.deltaAfterSequences == [40])
        #expect(mock.reactionSummaryRequests.count == 1)
    }

    @Test("an open whose catch-up must reset lands the newest page instead")
    func resetLandsNewestPage() async throws {
        let mock = MockConversations()
        let controller = try await makeLoadedController(mock, head: 45)
        mock.deltaError = ErrorGetDelta.resetRequired
        let landings = controller.transcriptLandings[id] ?? 0

        #expect(await controller.syncTranscript(for: id, trigger: .open))

        #expect(mock.latestPageQueries == [id])
        #expect(controller.transcriptLandings[id] == landings + 1)
    }

    @Test("a failed catch-up does not reach the head")
    func failedCatchUpDoesNotLand() async throws {
        let mock = MockConversations()
        let controller = try await makeLoadedController(mock, head: 45)
        mock.deltaError = URLError(.notConnectedToInternet)
        let landings = controller.transcriptLandings[id] ?? 0

        #expect(await !controller.syncTranscript(for: id, trigger: .open))

        #expect(controller.transcriptLandings[id] ?? 0 == landings)
        #expect(mock.reactionSummaryRequests.count == 1)
    }

    @Test("a catch-up that reaches the head counts as a landing, so the badge can seat its cutoff")
    func cleanCatchUpLands() async throws {
        let mock = MockConversations()
        let controller = try await makeLoadedController(mock, head: 45)
        mock.deltaBatches = [MockConversations.DeltaBatch(messages: (41...45).map(message), checkpoint: 45)]
        mock.deltaHead = 45
        let landings = controller.transcriptLandings[id] ?? 0

        await controller.catchUp(conversationID: id)

        #expect(controller.transcriptLandings[id] == landings + 1)
    }

    @Test("the reached-head callback runs before the reaction refresh")
    func reachedHeadPrecedesReactions() async throws {
        let mock = MockConversations()
        let controller = try await makeLoadedController(mock, head: 40)
        var requestsAtLanding: Int?

        await controller.syncTranscript(for: id, trigger: .open) {
            requestsAtLanding = mock.reactionSummaryRequests.count
        }

        #expect(requestsAtLanding == 0)
        #expect(mock.reactionSummaryRequests.count == 1)
    }
}
