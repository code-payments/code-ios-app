//
//  ConversationUnreadCountTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import Foundation
import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// A row's unread count through the controller: read from the stored READ-watermark message, or,
/// when the device doesn't store it, from that one message fetched by id.
@MainActor
@Suite("ConversationController unread count")
struct ConversationUnreadCountTests {

    private let me = UUID()
    private let them = UUID()

    private func makeController(_ mock: MockConversations, database: Database) -> ConversationController {
        ConversationController(
            fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
            contactNaming: MockDMContactNaming(),
            database: database,
            owner: .generate()!, selfUserID: me
        )
    }

    private func message(_ id: UInt64, seq: UInt64) -> ConversationMessage {
        ConversationMessage(
            id: MessageID(value: id), senderID: them, content: .text("m\(id)"),
            date: Date(timeIntervalSince1970: TimeInterval(id)), unreadSeq: seq
        )
    }

    /// A DM whose newest message is 20 (stamp 12), with the viewer's READ watermark at message 8.
    private func unreadDM() -> Conversation {
        Conversation(
            id: .test(1),
            members: [
                ConversationMember(userID: me, displayName: "me", readPointer: MessageID(value: 8)),
                ConversationMember(userID: them, displayName: "them"),
            ],
            lastMessage: message(20, seq: 12),
            lastActivity: Date(timeIntervalSince1970: 20)
        )
    }

    @Test("A stored watermark message gives the count without a fetch")
    func storedWatermarkNeedsNoFetch() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        let controller = makeController(mock, database: database)
        let conversation = unreadDM()
        try database.upsertConversation(conversation)
        try database.upsertConversationMessages([message(8, seq: 5)], conversationID: conversation.id)

        await controller.resolveUnreadCount(for: conversation)

        #expect(controller.unreadCount(for: conversation) == 7)
        #expect(mock.singleMessageQueries.isEmpty)
    }

    @Test("An unstored watermark message is fetched by id, then counted")
    func unstoredWatermarkIsFetched() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        mock.singleMessages = [MessageID(value: 8): message(8, seq: 5)]
        let controller = makeController(mock, database: database)
        let conversation = unreadDM()
        #expect(controller.unreadCount(for: conversation) == nil)

        await controller.resolveUnreadCount(for: conversation)
        await controller.resolveUnreadCount(for: conversation)

        #expect(controller.unreadCount(for: conversation) == 7)
        #expect(mock.singleMessageQueries == [MessageID(value: 8)])
    }

    @Test("A watermark the server has no message for stays unknown and isn't fetched again")
    func missingWatermarkIsNotRefetched() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        let controller = makeController(mock, database: database)
        let conversation = unreadDM()

        await controller.resolveUnreadCount(for: conversation)
        await controller.resolveUnreadCount(for: conversation)

        #expect(controller.unreadCount(for: conversation) == nil)
        #expect(mock.singleMessageQueries == [MessageID(value: 8)])
    }

    @Test("A failed fetch stays unknown and tries again next time")
    func failedFetchRetries() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        mock.singleMessageError = ErrorGetMessage.transportFailure
        let controller = makeController(mock, database: database)
        let conversation = unreadDM()

        await controller.resolveUnreadCount(for: conversation)
        #expect(controller.unreadCount(for: conversation) == nil)

        mock.singleMessageError = nil
        mock.singleMessages = [MessageID(value: 8): message(8, seq: 5)]
        await controller.resolveUnreadCount(for: conversation)

        #expect(controller.unreadCount(for: conversation) == 7)
        #expect(mock.singleMessageQueries == [MessageID(value: 8), MessageID(value: 8)])
    }

    // MARK: - Memoized reads

    /// Lets the main queue run what it holds, ending the current run-loop turn's memo.
    private func endTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test("A read is reused within a turn, and redone after a confirmed write")
    func readIsReusedUntilAWrite() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let controller = makeController(MockConversations(), database: database)
        let conversation = unreadDM()
        #expect(controller.unreadCount(for: conversation) == nil)

        // Stored behind the controller's back: the same turn still sees the read it already made.
        try database.upsertConversationMessages([message(8, seq: 5)], conversationID: conversation.id)
        #expect(controller.unreadCount(for: conversation) == nil)

        controller.bumpMessageRevision()
        #expect(controller.unreadCount(for: conversation) == 7)
    }

    @Test("A read is redone in the next turn")
    func readIsRedoneNextTurn() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let controller = makeController(MockConversations(), database: database)
        let conversation = unreadDM()
        #expect(controller.unreadCount(for: conversation) == nil)

        try database.upsertConversationMessages([message(8, seq: 5)], conversationID: conversation.id)
        await endTurn()

        #expect(controller.unreadCount(for: conversation) == 7)
    }

    @Test("A reused read still observes a confirmed write")
    func reusedReadObservesWrites() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let controller = makeController(MockConversations(), database: database)
        let conversation = unreadDM()
        try database.upsertConversationMessages([message(8, seq: 5)], conversationID: conversation.id)
        #expect(controller.unreadCount(for: conversation) == 7)

        let changed = Flag()
        withObservationTracking {
            _ = controller.unreadCount(for: conversation)
        } onChange: {
            changed.set()
        }
        controller.bumpMessageRevision()

        #expect(changed.isSet)
    }

    @Test("A reused unknown count still observes its watermark's fetch")
    func reusedUnknownObservesStamp() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let mock = MockConversations()
        mock.singleMessages = [MessageID(value: 8): message(8, seq: 5)]
        let controller = makeController(mock, database: database)
        let conversation = unreadDM()
        #expect(controller.unreadCount(for: conversation) == nil)

        let changed = Flag()
        withObservationTracking {
            _ = controller.unreadCount(for: conversation)
        } onChange: {
            changed.set()
        }
        await controller.resolveUnreadCount(for: conversation)

        #expect(changed.isSet)
        #expect(controller.unreadCount(for: conversation) == 7)
    }
}

/// Set from an observation's `onChange`, which may run off the main actor.
private final class Flag: @unchecked Sendable {
    private let lock = NSLock()
    private var value = false
    var isSet: Bool { lock.withLock { value } }
    func set() { lock.withLock { value = true } }
}
