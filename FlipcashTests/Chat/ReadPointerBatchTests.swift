//
//  ReadPointerBatchTests.swift
//  FlipcashTests
//

import Testing
import Foundation
import FlipcashCore
import FlipcashStore
@testable import Flipcash

@MainActor
@Suite("Read pointer batching")
struct ReadPointerBatchTests {

    private let me = UUID()
    private let them = UUID()

    // MARK: - Fixtures

    private func message(_ id: UInt64) -> ConversationMessage {
        ConversationMessage(
            id: MessageID(value: id),
            senderID: them,
            content: .text("m\(id)"),
            date: Date(timeIntervalSince1970: TimeInterval(id)),
            unreadSeq: id
        )
    }

    /// A tip DM whose newest message is `last` and whose READ sits at `pointer`: read when they match.
    private func chat(_ n: UInt8, pointer: UInt64, last: UInt64 = 5) -> Conversation {
        Conversation(
            id: .test(n),
            members: [
                ConversationMember(userID: me, displayName: "", readPointer: MessageID(value: pointer)),
                ConversationMember(userID: them, displayName: "Them"),
            ],
            lastMessage: message(last),
            lastActivity: Date(timeIntervalSince1970: TimeInterval(1_000 - Int(n))),
            type: .tipDm
        )
    }

    private func unreadChats(_ count: Int) -> [Conversation] {
        (1...count).map { chat(UInt8($0), pointer: 2) }
    }

    private struct Fixture {
        let mock: MockConversations
        let controller: ConversationController
        let database: Database
    }

    private func fixture(feed: [Conversation], receipts: ReceiptSpy? = nil) async throws -> Fixture {
        let mock = MockConversations()
        mock.feed = feed
        let database = try Database.makeTemp().database
        let controller = ConversationController(
            fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
            contactNaming: MockDMContactNaming(),
            database: database,
            owner: .generate()!, selfUserID: me,
            receipts: receipts?.makeReporter(selfUserID: me)
        )
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("read-batch-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        let owner = try PublicKey(Data(repeating: 7, count: 32))
        controller.chatArchive = ChatArchiveStore(directory: directory, owner: owner)
        controller.chatMarkedUnread = LocalChatMarkedUnreadStore(directory: directory, owner: owner)
        await controller.loadFeed()
        return Fixture(mock: mock, controller: controller, database: database)
    }

    private func read(_ n: UInt8, at id: UInt64) -> PointerAdvance {
        PointerAdvance(conversationID: .test(n), kind: .read, messageID: MessageID(value: id))
    }

    private func pointer(_ controller: ConversationController, _ n: UInt8) -> MessageID? {
        controller.conversation(withID: .test(n))?.selfReadPointer(for: me)
    }

    /// Lets every read-pointer RPC the call queued go out and come back.
    private func settle(_ controller: ConversationController) async throws {
        try await waitUntil { controller.readPointerSyncTasks.isEmpty }
    }

    // MARK: - A1: one entry per chat, at most 100 per call

    @Test(
        "Read All on N unread chats sends ceil(N/100) batches of 1-100, each chat once at its newest message",
        arguments: [2, 100, 101, 250]
    )
    func readAllChunksByHundred(count: Int) async throws {
        let f = try await fixture(feed: unreadChats(count))

        #expect(f.controller.readAllChats() == count)
        try await settle(f.controller)

        #expect(f.mock.markedRead.isEmpty)
        #expect(f.mock.pointerBatches.count == (count + 99) / 100)
        #expect(f.mock.pointerBatches.allSatisfy { (1...100).contains($0.count) })
        let sent = f.mock.pointerBatches.flatMap { $0 }
        #expect(sent.count == count)
        #expect(Set(sent) == Set((1...count).map { read(UInt8($0), at: 5) }))
        #expect(f.controller.store.unsyncedSelfReadPointers.isEmpty)
        #expect(f.controller.unreadChatListCount == 0)
    }

    @Test("Read All with nothing unread sends no batch")
    func readAllWithNothingUnreadSendsNothing() async throws {
        let f = try await fixture(feed: [chat(1, pointer: 5), chat(2, pointer: 5)])

        #expect(f.controller.readAllChats() == 0)
        try await settle(f.controller)

        #expect(f.mock.pointerBatches.isEmpty)
        #expect(f.mock.markedRead.isEmpty)
    }

    @Test("Read All while every chat already has an advance in flight sends no batch")
    func readAllWithEveryChatInFlightSendsNoBatch() async throws {
        let f = try await fixture(feed: unreadChats(2))
        f.mock.holdPointerCalls(.single)
        f.controller.advanceReadPointer(to: MessageID(value: 4), in: .test(1))
        f.controller.advanceReadPointer(to: MessageID(value: 4), in: .test(2))
        try await waitUntil { f.mock.markedRead.count == 2 }

        f.controller.readAllChats()
        #expect(f.controller.readPointerSyncTasks.count == 2)

        f.mock.releasePointerCalls(.single)
        try await settle(f.controller)
        #expect(f.mock.pointerBatches.isEmpty)
        #expect(f.mock.markedRead.sorted() == [4, 4, 5, 5].map { MessageID(value: $0) })
        #expect(f.controller.store.unsyncedSelfReadPointers.isEmpty)
    }

    @Test("Stopping before the batch starts sends nothing")
    func stopBeforeBatchSendsNothing() async throws {
        let f = try await fixture(feed: unreadChats(3))

        f.controller.readAllChats()
        f.controller.stop()
        try await settle(f.controller)
        await Task.yield()

        #expect(f.mock.pointerBatches.isEmpty)
        #expect(f.mock.markedRead.isEmpty)
    }

    @Test("Read All on one unread chat sends the single AdvancePointer, not a batch")
    func readAllOnOneChatSendsSingle() async throws {
        let f = try await fixture(feed: [chat(1, pointer: 2), chat(2, pointer: 5)])

        #expect(f.controller.readAllChats() == 1)
        try await settle(f.controller)

        #expect(f.mock.pointerBatches.isEmpty)
        #expect(f.mock.markedRead == [MessageID(value: 5)])
    }

    @Test("A chat whose earlier advance failed goes in the batch once, at its newest pointer")
    func failedEarlierAdvanceCollapsesToMax() async throws {
        let f = try await fixture(feed: unreadChats(2))
        f.mock.markReadError = ErrorAdvancePointer.denied
        f.controller.advanceReadPointer(to: MessageID(value: 4), in: .test(1))
        try await settle(f.controller)
        #expect(f.controller.store.unsyncedSelfReadPointers[.test(1)] == MessageID(value: 4))
        f.mock.markReadError = nil

        f.controller.readAllChats()
        try await settle(f.controller)

        #expect(f.mock.markedRead == [MessageID(value: 4)])
        #expect(f.mock.pointerBatches.map(Set.init) == [[read(1, at: 5), read(2, at: 5)]])
        #expect(f.controller.store.unsyncedSelfReadPointers.isEmpty)
    }

    @Test("Select-mode read with a repeated chat sends that chat once in one batch")
    func selectModeReadDedupes() async throws {
        let f = try await fixture(feed: unreadChats(3))

        f.controller.apply(.read, to: [.test(1), .test(2), .test(1), .test(3)])
        try await settle(f.controller)

        #expect(f.mock.markedRead.isEmpty)
        #expect(f.mock.pointerBatches.count == 1)
        #expect(f.mock.pointerBatches.first?.count == 3)
        #expect(Set(f.mock.pointerBatches.flatMap { $0 }) == [read(1, at: 5), read(2, at: 5), read(3, at: 5)])
    }

    // MARK: - A2: per-entry and batch-level failures

    @Test("A denied entry stays unsynced with no retry while the rest of the batch syncs")
    func deniedEntryStaysUnsynced() async throws {
        let f = try await fixture(feed: unreadChats(3))
        f.mock.failingPointerAdvances = [.test(2): .denied]

        f.controller.readAllChats()
        try await settle(f.controller)

        #expect(f.mock.pointerBatches.count == 1)
        #expect(f.mock.markedRead.isEmpty)
        #expect(f.controller.store.unsyncedSelfReadPointers == [.test(2): MessageID(value: 5)])
        #expect(pointer(f.controller, 2) == MessageID(value: 5))
        #expect(f.controller.unreadChatListCount == 0)
    }

    @Test("A failed batch leaves every entry unsynced with no retry, and the next feed load resends them in one batch")
    func failedBatchIsResentOnFeedLoad() async throws {
        let f = try await fixture(feed: unreadChats(3))
        f.mock.pointerBatchError = ErrorBatchAdvancePointer.transportFailure

        f.controller.readAllChats()
        try await settle(f.controller)

        #expect(f.mock.pointerBatches.count == 1)
        #expect(f.mock.markedRead.isEmpty)
        #expect(f.controller.store.unsyncedSelfReadPointers.count == 3)
        #expect((1...3).allSatisfy { pointer(f.controller, UInt8($0)) == MessageID(value: 5) })
        #expect(f.controller.unreadChatListCount == 0)

        // The feed still reports the server's pointers at 2.
        f.mock.pointerBatchError = nil
        await f.controller.loadFeed()
        try await settle(f.controller)

        #expect(f.mock.markedRead.isEmpty)
        #expect(f.mock.pointerBatches.count == 2)
        #expect(Set(f.mock.pointerBatches.last ?? []) == [read(1, at: 5), read(2, at: 5), read(3, at: 5)])
        #expect(f.controller.store.unsyncedSelfReadPointers.isEmpty)
    }

    // MARK: - A3: one advance in flight per chat

    @Test("A chat with a single advance in flight stays out of the batch and sends its own newer pointer after")
    func inFlightSingleIsLeftOut() async throws {
        let f = try await fixture(feed: unreadChats(3))
        f.mock.holdPointerCalls(.single)
        f.controller.advanceReadPointer(to: MessageID(value: 4), in: .test(1))
        try await waitUntil { f.mock.markedRead.count == 1 }

        f.controller.readAllChats()
        try await waitUntil { f.mock.pointerBatches.count == 1 }
        #expect(Set(f.mock.pointerBatches[0]) == [read(2, at: 5), read(3, at: 5)])

        f.mock.releasePointerCalls(.single)
        try await settle(f.controller)
        #expect(f.mock.markedRead == [MessageID(value: 4), MessageID(value: 5)])
        #expect(f.mock.pointerBatches.count == 1)
        #expect(f.controller.store.unsyncedSelfReadPointers.isEmpty)
    }

    @Test("An advance made while a batch is in flight waits for it, then goes out on its own")
    func advanceDuringBatchWaits() async throws {
        let f = try await fixture(feed: unreadChats(2))
        f.mock.holdPointerCalls(.batch)

        f.controller.readAllChats()
        try await waitUntil { f.mock.pointerBatches.count == 1 }
        f.controller.advanceReadPointer(to: MessageID(value: 6), in: .test(1))
        f.controller.flushReadPointer(in: .test(1))
        #expect(f.mock.markedRead.isEmpty)
        #expect(f.mock.pointerBatches.count == 1)

        f.mock.releasePointerCalls(.batch)
        try await settle(f.controller)
        #expect(Set(f.mock.pointerBatches[0]) == [read(1, at: 5), read(2, at: 5)])
        #expect(f.mock.markedRead == [MessageID(value: 6)])
        #expect(f.mock.pointerBatches.count == 1)
        #expect(pointer(f.controller, 1) == MessageID(value: 6))
        #expect(f.controller.store.unsyncedSelfReadPointers.isEmpty)
    }

    // MARK: - Same side effects as the single path

    @Test("Read All's batch reports the same receipts and clears the same pushes as reading each chat on its own")
    func batchSideEffectsMatchSingle() async throws {
        let feed = [chat(1, pointer: 2), chat(2, pointer: 2)]
        let singleSpy = ReceiptSpy()
        let batchSpy = ReceiptSpy()
        let single = try await fixture(feed: feed, receipts: singleSpy)
        let batched = try await fixture(feed: feed, receipts: batchSpy)
        // Messages 3-5 sit past READ at 2: the window each read crosses.
        for f in [single, batched] {
            for n: UInt8 in [1, 2] {
                try f.database.upsertConversationMessages([3, 4, 5].map { message($0) }, conversationID: .test(n))
            }
        }
        var singleCleared: [Set<ConversationID>] = []
        var batchCleared: [Set<ConversationID>] = []
        single.controller.clearDeliveredNotifications = { singleCleared.append($0) }
        batched.controller.clearDeliveredNotifications = { batchCleared.append($0) }

        for n: UInt8 in [1, 2] { single.controller.markRead(.test(n), source: .swipe) }
        batched.controller.readAllChats()
        try await settle(single.controller)
        try await settle(batched.controller)

        #expect(single.mock.markedRead.count == 2)
        #expect(single.mock.pointerBatches.isEmpty)
        #expect(batched.mock.markedRead.isEmpty)
        #expect(batched.mock.pointerBatches.count == 1)

        #expect(singleSpy.messages == [ConversationType?](repeating: .tipDm, count: 6))
        #expect(batchSpy.messages == singleSpy.messages)
        #expect(batchSpy.tips.isEmpty)
        #expect(singleCleared == [[.test(1)], [.test(2)]])
        #expect(batchCleared == [[.test(1), .test(2)]])
    }
}
