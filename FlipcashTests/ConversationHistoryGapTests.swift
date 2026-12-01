//
//  ConversationHistoryGapTests.swift
//  FlipcashTests
//

import Testing
import Foundation
import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// A newest page that does not overlap the stored rows leaves a gap between them. The rows below are
/// kept, the transcript reads only from the page up, and paging back fills the gap.
@MainActor
@Suite("Conversation history gap")
struct ConversationHistoryGapTests {

    private let id = ConversationID.test(1)

    /// A controller whose catch-up cursor is `heldCursor`, the cursor the stored rows were written under.
    private func makeController(_ server: MockConversations, database: Database, heldCursor: UInt64 = 0) -> ConversationController {
        let controller = ConversationController(
            fetching: server, membership: server, viewerSettings: server, messaging: server, streaming: server,
            contactNaming: MockDMContactNaming(),
            database: database,
            owner: .generate()!, selfUserID: UUID(),
            typingHeartbeatInterval: .seconds(3), incomingTypingExpiry: .seconds(10)
        )
        if heldCursor > 0 { controller.store.setAppliedCursor(heldCursor, for: id) }
        return controller
    }

    /// Writes `id` as the chat's feed preview, the way a feed refresh does: one row, no history under it.
    private func storeFeedPreview(_ id: UInt64, in database: Database) throws {
        try database.upsertConversation(Conversation(id: self.id, members: [], lastMessage: message(id), lastActivity: Date(timeIntervalSince1970: TimeInterval(id)), latestEventSequence: id))
    }

    private func message(_ id: UInt64) -> ConversationMessage {
        ConversationMessage(id: MessageID(value: id), senderID: nil, content: .text("m\(id)"), date: Date(timeIntervalSince1970: TimeInterval(id)), unreadSeq: id, eventSequence: id)
    }

    private func messages(_ ids: ClosedRange<UInt64>) -> [ConversationMessage] {
        ids.map(message)
    }

    private func storedIDs(_ database: Database) throws -> [UInt64] {
        try database.getConversationMessages(conversationID: id).map(\.id.value).sorted()
    }

    /// Stores 1...200, then opens the chat to a server whose newest page is 301...350: 100 missed.
    private func openAfterMissing(_ database: Database) async throws -> (MockConversations, ConversationController) {
        try database.upsertConversationMessages(messages(1...200), conversationID: id)
        let server = MockConversations()
        server.messages = messages(301...350)
        server.olderHistory = messages(1...350)
        let controller = makeController(server, database: database, heldCursor: 200)
        #expect(await controller.loadMessages(for: id))
        return (server, controller)
    }

    @Test("a newest page that misses the stored rows keeps them and records the gap")
    func gapKeepsRows() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }

        let (_, controller) = try await openAfterMissing(database)

        #expect(try storedIDs(database) == Array(1...200) + Array(301...350))
        #expect(try database.historyGap(conversationID: id) == HistoryGap(below: MessageID(value: 200), above: MessageID(value: 301)))
        // The transcript reads only the run above the gap.
        #expect(controller.messages(for: id).map(\.id.value) == Array(301...350))
    }

    @Test("the first window over a gap holds only the page, not stored rows from below it")
    func firstWindowStopsAtGap() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }

        let (_, controller) = try await openAfterMissing(database)
        let loader = MessageLoader(conversationID: id, controller: controller)

        // The opening window asks for 60 rows; the 10 below the gap must not stitch on.
        #expect(loader.messages.map(\.id.value) == Array(301...350))
        #expect(!loader.isEntireHistory(windowCount: loader.messages.count))
        #expect(controller.olderAnchor(for: id, before: 301, step: 40) == nil)
    }

    @Test("paging back fills the gap, then clears it, with every message stored once")
    func pagingFillsGap() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }

        let (server, controller) = try await openAfterMissing(database)

        await controller.loadOlderMessages(for: id)
        #expect(try database.historyGap(conversationID: id)?.above == MessageID(value: 251))
        await controller.loadOlderMessages(for: id)
        #expect(try database.historyGap(conversationID: id)?.above == MessageID(value: 201))
        // The next page reaches the stored rows and closes the gap.
        await controller.loadOlderMessages(for: id)

        #expect(server.olderQueries.map(\.value) == [301, 251, 201])
        #expect(try database.historyGap(conversationID: id) == nil)
        #expect(try storedIDs(database) == Array(1...350))
        // The rows below the old gap are readable again, contiguous with the page.
        #expect(controller.olderAnchor(for: id, before: 201, step: 40) == 161)
        #expect(controller.hasMoreOlderMessages(for: id))
    }

    @Test("a failed fill keeps the gap and the next page resumes it")
    func failedFillRetries() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }

        let (server, controller) = try await openAfterMissing(database)
        server.olderError = URLError(.notConnectedToInternet)

        await controller.loadOlderMessages(for: id)
        #expect(try database.historyGap(conversationID: id) == HistoryGap(below: MessageID(value: 200), above: MessageID(value: 301)))
        #expect(try storedIDs(database) == Array(1...200) + Array(301...350))

        server.olderError = nil
        await controller.loadOlderMessages(for: id)
        #expect(server.olderQueries.map(\.value) == [301, 301])
        #expect(try database.historyGap(conversationID: id)?.above == MessageID(value: 251))
    }

    @Test("a page that overlaps the stored rows records no gap and drops nothing")
    func overlapUnchanged() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertConversationMessages(messages(1...200), conversationID: id)
        let server = MockConversations()
        server.messages = messages(180...229)
        let controller = makeController(server, database: database, heldCursor: 200)

        #expect(await controller.loadMessages(for: id))

        #expect(try database.historyGap(conversationID: id) == nil)
        #expect(try storedIDs(database) == Array(1...229))
    }

    @Test("a page that starts right after the stored rows records no gap")
    func adjacentPageJoins() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertConversationMessages(messages(1...200), conversationID: id)
        let server = MockConversations()
        server.messages = messages(201...250)
        let controller = makeController(server, database: database, heldCursor: 200)

        #expect(await controller.loadMessages(for: id))

        #expect(try database.historyGap(conversationID: id) == nil)
        #expect(try storedIDs(database) == Array(1...250))
        #expect(controller.olderAnchor(for: id, before: 201, step: 40) == 161)
    }

    @Test("a newest page that lands before the feed cache counts the rows the stored cursor reaches as history")
    func pageBeforeHydrateUsesStoredCursor() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertConversation(Conversation(id: id, members: [], lastMessage: nil, lastActivity: Date(timeIntervalSince1970: 200), latestEventSequence: 200))
        try database.persistMessages(messages(1...200), cursor: 200, conversationID: id)
        let server = MockConversations()
        server.messages = messages(180...229)
        // The in-memory cursor is still 0: the feed cache that seeds it hasn't been applied.
        let controller = makeController(server, database: database)

        #expect(await controller.loadMessages(for: id))

        #expect(try database.historyGap(conversationID: id) == nil)
        #expect(try storedIDs(database) == Array(1...229))
        #expect(try database.catchupCursor(conversationID: id) == 229)
    }

    @Test("feed previews with no history under them leave the gap open to the server's end")
    func previewsFillToServerEnd() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        // Never opened: two feed refreshes left previews at 30 and 80, and there is no cursor.
        try storeFeedPreview(30, in: database)
        try storeFeedPreview(80, in: database)
        let server = MockConversations()
        server.messages = messages(101...150)
        server.olderHistory = messages(1...150)
        let controller = makeController(server, database: database)

        #expect(await controller.loadMessages(for: id))
        #expect(try database.historyGap(conversationID: id) == HistoryGap(below: MessageID(value: 0), above: MessageID(value: 101)))
        #expect(controller.messages(for: id).map(\.id.value) == Array(101...150))

        // The fill passes the preview at 80 instead of stopping on it.
        await controller.loadOlderMessages(for: id)
        #expect(try database.historyGap(conversationID: id) == HistoryGap(below: MessageID(value: 0), above: MessageID(value: 51)))
        await controller.loadOlderMessages(for: id)

        #expect(server.olderQueries.map(\.value) == [101, 51])
        #expect(try storedIDs(database) == Array(1...150))
    }

    @Test("a reset bounds the gap by the history its old cursor reached, not by a preview above it")
    func resetGapBelowPreview() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try storeFeedPreview(80, in: database)
        _ = try database.persistMessages(messages(1...40), cursor: 40, conversationID: id)
        let server = MockConversations()
        server.deltaError = ErrorGetDelta.resetRequired
        server.messages = messages(51...100)
        server.olderHistory = messages(1...100)
        let controller = makeController(server, database: database, heldCursor: 40)

        await controller.catchUp(conversationID: id)
        #expect(try database.historyGap(conversationID: id) == HistoryGap(below: MessageID(value: 40), above: MessageID(value: 51)))

        await controller.loadOlderMessages(for: id)

        #expect(server.olderQueries.map(\.value) == [51])
        #expect(try database.historyGap(conversationID: id) == nil)
        #expect(try storedIDs(database) == Array(1...100))
    }

    @Test("a page that continues the run above a gap keeps that run and the gap")
    func adjacentPageAboveGapKeepsRun() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }

        let (server, controller) = try await openAfterMissing(database)
        server.messages = messages(351...400)
        #expect(await controller.loadMessages(for: id))

        #expect(try storedIDs(database) == Array(1...200) + Array(301...400))
        #expect(try database.historyGap(conversationID: id) == HistoryGap(below: MessageID(value: 200), above: MessageID(value: 301)))
        #expect(controller.messages(for: id).map(\.id.value) == Array(301...400))
    }

    @Test("a second miss before the gap fills drops the run between the gaps and keeps the oldest rows")
    func secondGapDropsIsland() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }

        let (server, controller) = try await openAfterMissing(database)
        server.messages = messages(501...550)
        #expect(await controller.loadMessages(for: id))

        #expect(try storedIDs(database) == Array(1...200) + Array(501...550))
        #expect(try database.historyGap(conversationID: id) == HistoryGap(below: MessageID(value: 200), above: MessageID(value: 501)))
        #expect(controller.messages(for: id).map(\.id.value) == Array(501...550))
    }

    @Test("an empty page below the gap means the rows under it are not this chat's history")
    func emptyPageBelowGapDropsOrphans() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }

        let (server, controller) = try await openAfterMissing(database)
        server.olderHistory = messages(301...350)

        await controller.loadOlderMessages(for: id)

        #expect(try database.historyGap(conversationID: id) == nil)
        #expect(try storedIDs(database) == Array(301...350))
        #expect(!controller.hasMoreOlderMessages(for: id))
    }

    @Test("a read pointer below the gap counts and places nothing from the rows under it")
    func readPointerBelowGap() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }

        let (_, controller) = try await openAfterMissing(database)

        // 1...200 have no sender, so they count as inbound; only the 50 above the gap may.
        #expect(controller.inboundMessageCount(after: MessageID(value: 100), in: id) == 50)
        #expect(try database.firstInboundMessageID(conversationID: id, after: MessageID(value: 100), excludingSender: UUID()) == 301)
    }

    @Test("revealing a stored message below the gap pages the gap closed first")
    func revealBelowGap() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }

        let (_, controller) = try await openAfterMissing(database)
        let loader = MessageLoader(conversationID: id, controller: controller)

        // Stored, but no window reaches it across the gap.
        #expect(!loader.reveal(MessageID(value: 100)))

        #expect(await loader.revealPaging(MessageID(value: 100)))
        #expect(try database.historyGap(conversationID: id) == nil)
        #expect(loader.messages.contains { $0.id.value == 100 })
        #expect(loader.messages.map(\.id.value).last == 350)
    }
}
