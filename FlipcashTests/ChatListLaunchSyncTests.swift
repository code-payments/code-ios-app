//
//  ChatListLaunchSyncTests.swift
//  FlipcashTests
//

import Testing
import Foundation
import Observation
import FlipcashCore
import FlipcashStore
@testable import Flipcash

@MainActor
@Suite("Chat list launch sync")
struct ChatListLaunchSyncTests {

    private let me = UUID()

    private func makeController(
        _ mock: MockConversations,
        database: Database? = nil,
        timing: FeedReconcileTiming = .launch
    ) -> ConversationController {
        ConversationController(
            fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
            contactNaming: MockDMContactNaming(),
            database: database ?? (try! Database.makeTemp().database),
            owner: .generate()!, selfUserID: me,
            reconcileTiming: timing
        )
    }

    private func message(_ id: UInt64, seq: UInt64? = nil, at: TimeInterval = 0) -> ConversationMessage {
        ConversationMessage(
            id: MessageID(value: id), senderID: nil, content: .text("m\(id)"),
            date: Date(timeIntervalSince1970: at), unreadSeq: seq ?? id, eventSequence: seq ?? id
        )
    }

    private func tipDm(
        _ n: UInt8, activity: TimeInterval, last: ConversationMessage? = nil, readPointer: UInt64? = nil, pointerSeq: UInt64? = nil
    ) -> Conversation {
        Conversation(
            id: .test(n),
            members: [ConversationMember(
                userID: me, displayName: "",
                readPointer: readPointer.map(MessageID.init(value:)), readPointerUnreadSeq: pointerSeq
            )],
            lastMessage: last, lastActivity: Date(timeIntervalSince1970: activity), type: .tipDm
        )
    }

    private func group(_ n: UInt8, activity: TimeInterval) -> Conversation {
        Conversation(id: .test(n), members: [], lastMessage: nil, lastActivity: Date(timeIntervalSince1970: activity), type: .group)
    }

    private func cached(_ rows: [Conversation]) throws -> Database {
        let db = try Database.makeTemp().database
        try db.replaceConversationFeed(rows, type: .tipDm)
        return db
    }

    private func ids(_ controller: ConversationController) -> [ConversationID] {
        controller.chatListConversations.map(\.id)
    }

    // MARK: - One reconcile

    @Test("three feeds land as one update with unread counts already populated")
    func feedsApplyAsOneUpdate() async throws {
        let unread = tipDm(2, activity: 200, last: message(5), readPointer: 1)
        let db = try cached([tipDm(1, activity: 100), tipDm(2, activity: 50, last: message(5), readPointer: 1)])
        let mock = MockConversations()
        mock.feed = [tipDm(1, activity: 100), unread]
        mock.groupFeed = [group(9, activity: 300)]
        mock.feedDelay = .milliseconds(150)
        mock.singleMessages = [MessageID(value: 1): message(1, seq: 3)]
        let controller = makeController(mock, database: db)

        let observer = ListObserver(controller, unreadFor: unread)
        controller.start()
        try await waitUntil { ids(controller) == [.test(1), .test(2)] }
        observer.start()

        await controller.loadFeed()
        try await Task.sleep(for: .milliseconds(50))

        #expect(ids(controller) == [.test(9), .test(2), .test(1)])
        let first = try #require(observer.shown.first)
        #expect(first.ids == [.test(9), .test(2), .test(1)])
        #expect(first.unread != nil)
        #expect(observer.shown.allSatisfy { $0.ids == first.ids && $0.unread == first.unread })
        controller.stop()
    }

    @Test("a slow feed is capped: the others apply, and the slow one applies when it lands", .timingSensitive)
    func slowFeedIsCapped() async throws {
        let db = try cached([tipDm(1, activity: 100)])
        let mock = MockConversations()
        mock.feed = [tipDm(1, activity: 100), tipDm(2, activity: 200)]
        mock.groupFeed = [group(9, activity: 300)]
        mock.holdGroupFeed()
        let controller = makeController(mock, database: db, timing: .init(feedCap: .milliseconds(100), unreadCap: .milliseconds(100)))
        controller.start()

        try await waitUntil { ids(controller) == [.test(2), .test(1)] }
        try await waitUntil { mock.groupFeedCalls == 1 }
        mock.releaseGroupFeed()
        try await waitUntil { ids(controller) == [.test(9), .test(2), .test(1)] }
        controller.stop()
    }

    @Test("slow unread lookups don't hold the list past their cap", .timingSensitive)
    func unreadIsCapped() async throws {
        let unread = tipDm(2, activity: 200, last: message(5), readPointer: 1)
        let db = try cached([tipDm(1, activity: 100)])
        let mock = MockConversations()
        mock.feed = [tipDm(1, activity: 100), unread]
        mock.singleMessages = [MessageID(value: 1): message(1, seq: 3)]
        mock.singleMessageDelay = .milliseconds(800)
        let controller = makeController(mock, database: db, timing: .init(feedCap: .seconds(2), unreadCap: .milliseconds(100)))
        controller.start()

        try await waitUntil { ids(controller) == [.test(2), .test(1)] }
        #expect(controller.unreadCount(for: unread) == nil)
        try await waitUntil { controller.unreadCount(for: unread) != nil }
        controller.stop()
    }

    // A lookup would hold the reconcile for the whole cap, so the time limit fails the test if one queues.
    @Test("READ pointers that carry their stamp count without a GetMessage or the unread wait", .timeLimit(.minutes(1)))
    func stampedPointersSkipTheUnreadWait() async throws {
        let unread = tipDm(2, activity: 200, last: message(5), readPointer: 1, pointerSeq: 1)
        // Unread by id but not by stamp: the newest message didn't move the stamp.
        let level = tipDm(3, activity: 150, last: message(6, seq: 4), readPointer: 2, pointerSeq: 4)
        // A listed chat routes the feed through the reconcile rather than applying each feed as it lands.
        let db = try cached([tipDm(1, activity: 100)])
        let mock = MockConversations()
        mock.feed = [tipDm(1, activity: 100), unread, level]
        mock.singleMessageDelay = .seconds(3600)
        let controller = makeController(mock, database: db, timing: .init(feedCap: .seconds(2), unreadCap: .seconds(3600)))
        controller.start()
        // Seated by the cache, or already by the start task's feed load, which runs only after it.
        try await waitUntil { controller.conversation(withID: .test(1)) != nil }

        await controller.loadFeed()

        #expect(ids(controller) == [.test(2), .test(3), .test(1)])
        #expect(mock.singleMessageQueries.isEmpty)
        #expect(controller.unreadCount(for: unread) == 4)
        controller.stop()
    }

    // A lookup would hold the reconcile for the whole cap, so the time limit fails the test if one queues.
    @Test("a cached pointer without its stamp takes the stamp from the feed's copy at the same message", .timeLimit(.minutes(1)))
    func equalStampedCopyFillsTheCachedPointer() async throws {
        let db = try cached([tipDm(2, activity: 200, last: message(5), readPointer: 1)])
        let mock = MockConversations()
        mock.feed = [tipDm(2, activity: 200, last: message(5), readPointer: 1, pointerSeq: 1)]
        mock.singleMessageDelay = .seconds(3600)
        let controller = makeController(mock, database: db, timing: .init(feedCap: .seconds(2), unreadCap: .seconds(3600)))
        controller.start()
        // Seated by the cache, or already by the start task's feed load, which runs only after it.
        try await waitUntil { controller.conversation(withID: .test(2)) != nil }

        await controller.loadFeed()

        let row = try #require(controller.conversation(withID: .test(2)))
        #expect(mock.singleMessageQueries.isEmpty)
        #expect(controller.unreadCount(for: row) == 4)
        let persisted = try #require(try db.getConversations().first { $0.id == .test(2) })
        #expect(persisted.members.first?.readPointerState == ReadPointerState(value: MessageID(value: 1), unreadSeq: 1))
        controller.stop()
    }

    @Test("the reconcile does not wait on backfill")
    func reconcileDoesNotWaitOnBackfill() async throws {
        let db = try cached([tipDm(1, activity: 100)])
        let mock = MockConversations()
        mock.feed = [tipDm(1, activity: 100), tipDm(2, activity: 200)]
        mock.messagesDelay = .seconds(30)
        let controller = makeController(mock, database: db)
        controller.start()

        try await waitUntil { ids(controller) == [.test(2), .test(1)] }
        try await waitUntil { !mock.latestPageQueries.isEmpty }
        controller.stop()
    }

    @Test("the cached list is ready before any feed answers")
    func cacheIsInstant() async throws {
        let db = try cached([tipDm(1, activity: 100)])
        let mock = MockConversations()
        mock.feed = [tipDm(1, activity: 100), tipDm(2, activity: 200)]
        mock.feedDelay = .seconds(30)
        let controller = makeController(mock, database: db)
        controller.start()

        try await waitUntil { ids(controller) == [.test(1)] && mock.dmFeedCalls > 0 }
        controller.stop()
    }

    // MARK: - Idempotence

    @Test("backfill and a feed with older data leave rows, previews and order alone")
    func olderDataDoesNotMutate() async throws {
        let db = try cached([
            tipDm(1, activity: 200, last: message(5, at: 200)),
            tipDm(2, activity: 100, last: message(4, at: 100)),
        ])
        let mock = MockConversations()
        // A feed behind what is stored, and a transcript page behind it too.
        mock.feed = [
            tipDm(1, activity: 150, last: message(3, at: 150)),
            tipDm(2, activity: 100, last: message(4, at: 100)),
        ]
        mock.messages = [message(2, at: 50)]
        let controller = makeController(mock, database: db)
        controller.start()
        try await waitUntil { ids(controller) == [.test(1), .test(2)] }

        await controller.loadFeed()

        let rows = controller.chatListConversations
        #expect(rows.map(\.id) == [.test(1), .test(2)])
        #expect(rows.map(\.lastActivity) == [Date(timeIntervalSince1970: 200), Date(timeIntervalSince1970: 100)])
        #expect(rows.compactMap(\.lastMessage?.id.value) == [5, 4])
        controller.stop()
    }

    @Test("a live event older than the stored activity does not reorder the list")
    func olderStreamEventDoesNotReorder() async throws {
        let db = try cached([tipDm(1, activity: 200), tipDm(2, activity: 100)])
        let mock = MockConversations()
        mock.feed = [tipDm(1, activity: 200), tipDm(2, activity: 100)]
        let controller = makeController(mock, database: db)
        controller.start()
        try await waitUntil { mock.streamOpened && ids(controller) == [.test(1), .test(2)] }
        await controller.loadFeed()

        mock.emit(.lastActivityChanged(conversationID: .test(2), date: Date(timeIntervalSince1970: 10)))
        try await Task.sleep(for: .milliseconds(100))
        #expect(ids(controller) == [.test(1), .test(2)])

        mock.emit(.lastActivityChanged(conversationID: .test(2), date: Date(timeIntervalSince1970: 900)))
        try await waitUntil { ids(controller) == [.test(2), .test(1)] }
        controller.stop()
    }

    @Test("a chat opened by a cold link syncs once before a later activation resumes it")
    func coldLinkBeforeFirstActivation() async throws {
        let id = ConversationID.test(1)
        let conversation = tipDm(1, activity: 100, last: message(1))
        let database = try cached([conversation])
        try database.persistMessages([message(1)], cursor: 1, conversationID: id)
        let mock = MockConversations()
        mock.feed = [conversation]
        mock.streamIsHealthy = false
        mock.deltaHead = 2
        mock.deltaBatches = [.init(messages: [message(2)], checkpoint: 2)]
        // The launch's feed read stays in flight until the group feed is released.
        mock.holdGroupFeed()
        defer { mock.releaseGroupFeed() }
        let controller = makeController(
            mock, database: database, timing: .init(feedCap: .seconds(60), unreadCap: .seconds(60))
        )
        defer { controller.stop() }

        controller.start()
        try await waitUntil { mock.groupFeedCalls == 1 }
        controller.visibleConversationID = id
        #expect(await controller.syncTranscript(for: id, trigger: .open))
        #expect(controller.messages(for: id).last?.id.value == 2)

        controller.handleForeground()
        // Queued on the main actor behind the activation's own work, so a sync it began runs first.
        #expect(await Task { await controller.syncTranscript(for: id, trigger: .resume) }.value)
        #expect(mock.deltaAfterSequences == [1, 2])
        #expect(mock.reactionSummaryRequests.count == 2)

        mock.releaseGroupFeed()
        // Joining the feed alone can resume this test before launch clears its foreground guard.
        let launch = try #require(controller.startTask)
        await launch.value
        controller.handleForeground()
        try await waitUntil { mock.reactionSummaryRequests.count == 3 }
        #expect(mock.deltaAfterSequences == [1, 2, 2])
    }

    @Test("an activation after a background during the launch resumes the open chat")
    func activationAfterBackgroundDuringLaunch() async throws {
        let id = ConversationID.test(1)
        let conversation = tipDm(1, activity: 100, last: message(1))
        let database = try cached([conversation])
        try database.persistMessages([message(1)], cursor: 1, conversationID: id)
        let mock = MockConversations()
        mock.feed = [conversation]
        mock.streamIsHealthy = false
        mock.holdGroupFeed()
        defer { mock.releaseGroupFeed() }
        let controller = makeController(
            mock, database: database, timing: .init(feedCap: .seconds(60), unreadCap: .seconds(60))
        )
        defer { controller.stop() }

        controller.start()
        try await waitUntil { mock.groupFeedCalls == 1 }
        controller.visibleConversationID = id
        controller.handleBackground()
        controller.handleForeground()
        try await waitUntil { mock.reactionSummaryRequests.count == 1 }
        #expect(mock.deltaAfterSequences == [1])
    }

    @Test("a resume moves a chat the extension wrote to before any feed answers")
    func resumeReordersFromExtensionWrites() async throws {
        let db = try cached([tipDm(1, activity: 200), tipDm(2, activity: 100)])
        let mock = MockConversations()
        mock.feed = [tipDm(1, activity: 200), tipDm(2, activity: 100)]
        mock.feedDelay = .seconds(30)
        let controller = makeController(mock, database: db)
        controller.start()
        try await waitUntil { ids(controller) == [.test(1), .test(2)] }

        // The notification extension stores a pushed message while the app is suspended.
        try db.persistMessages([message(7, at: 300)], cursor: 0, conversationID: .test(2))
        controller.handleForeground()

        #expect(ids(controller) == [.test(2), .test(1)])
        controller.stop()
    }

    @Test("will-enter-foreground seats the extension's writes before the app becomes active")
    func willEnterForegroundReordersBeforeActive() async throws {
        let db = try cached([tipDm(1, activity: 200), tipDm(2, activity: 100)])
        let mock = MockConversations()
        mock.feed = [tipDm(1, activity: 200), tipDm(2, activity: 100)]
        mock.feedDelay = .seconds(30)
        let controller = makeController(mock, database: db)
        controller.start()
        try await waitUntil { ids(controller) == [.test(1), .test(2)] }
        controller.handleBackground()

        try db.persistMessages([message(7, at: 300)], cursor: 0, conversationID: .test(2))
        controller.prepareForForeground()

        #expect(ids(controller) == [.test(2), .test(1)])
        controller.handleForeground()
        #expect(ids(controller) == [.test(2), .test(1)])
        controller.stop()
    }

    // MARK: - Empty store

    @Test("with nothing cached each feed shows as it lands")
    func emptyStoreIsProgressive() async throws {
        let mock = MockConversations()
        mock.feed = [tipDm(2, activity: 200)]
        mock.feedDelay = .milliseconds(500)
        mock.groupFeed = [group(9, activity: 300)]
        let controller = makeController(mock)
        controller.start()

        // The group feed answers at once and shows without waiting on the DM feeds.
        try await waitUntil { ids(controller) == [.test(9)] }
        #expect(controller.chatListConversations.count == 1)
        try await waitUntil { ids(controller) == [.test(9), .test(2)] }
        controller.stop()
    }

    // MARK: - Stop

    @Test("a start stopped during its cache read seats no cache and opens no stream")
    func stopDuringCacheRead_appliesNothing() async throws {
        let db = try cached([tipDm(1, activity: 100)])
        let mock = MockConversations()
        mock.feed = [tipDm(1, activity: 100)]
        let controller = makeController(mock, database: db)
        let release = await db.holdReads()
        defer { release() }

        controller.start()
        try await Task.sleep(for: .milliseconds(50))
        // Unheld, the cache would be seated by now; held, the start is parked on the read.
        #expect(ids(controller).isEmpty)
        controller.stop()

        release()
        // The same read on the same connection, queued after the start's, then a settle for its continuation.
        _ = try await db.loadConversationCache()
        try await Task.sleep(for: .milliseconds(100))

        #expect(!mock.streamOpened)
        #expect(ids(controller).isEmpty)
        #expect(mock.dmFeedCalls == 0)
    }

    // MARK: - Dedupe

    @Test("start and a foreground refresh make one fetch per feed")
    func dedupesFeedLoads() async throws {
        let db = try cached([tipDm(1, activity: 100)])
        let mock = MockConversations()
        mock.feed = [tipDm(1, activity: 100)]
        mock.feedDelay = .milliseconds(200)
        let controller = makeController(mock, database: db)
        controller.start()
        try await waitUntil { mock.dmFeedCalls > 0 }
        await controller.loadFeed()
        // contactDm + tipDm + groups, once each.
        #expect(mock.dmFeedCalls == 2)
        #expect(mock.groupFeedCalls == 1)
        controller.stop()
    }
}

/// Records what the Chats list shows each time it changes, read after the change has fully applied.
@MainActor
private final class ListObserver {
    struct Shown { let ids: [ConversationID]; let unread: Int? }

    private(set) var shown: [Shown] = []
    private let controller: ConversationController
    private let conversation: Conversation

    init(_ controller: ConversationController, unreadFor conversation: Conversation) {
        self.controller = controller
        self.conversation = conversation
    }

    func start() {
        withObservationTracking {
            _ = controller.chatListConversations
            _ = controller.unreadCount(for: conversation)
        } onChange: { [weak self] in
            Task { @MainActor in
                guard let self else { return }
                self.shown.append(Shown(ids: self.controller.chatListConversations.map(\.id), unread: self.controller.unreadCount(for: self.conversation)))
                self.start()
            }
        }
    }
}

@MainActor
@Suite("BoundedWait", .timingSensitive)
struct BoundedWaitTests {

    // The cap is far past the time limit, so returning at all means the signals ended the wait.
    @Test("returns when every unit has signalled, ahead of the cap", .timeLimit(.minutes(1)))
    func returnsWhenDone() async {
        let wait = BoundedWait(expecting: 2)
        Task { wait.signal(); wait.signal() }
        await wait.wait(upTo: .seconds(3600))
        #expect(wait.isClosed)
    }

    @Test("returns at the cap when a unit never signals, then reports later ones as late")
    func returnsAtCap() async {
        let wait = BoundedWait(expecting: 2)
        wait.signal()
        await wait.wait(upTo: .milliseconds(50))
        #expect(wait.isClosed)
    }
}

@MainActor
@Suite("BackfillQueue")
struct BackfillQueueTests {

    @Test("enqueue skips duplicates; remove takes a chat out ahead of its turn")
    func removeAndDedupe() {
        var queue = BackfillQueue()
        queue.enqueue([.init(conversationID: .test(1), kind: .delta), .init(conversationID: .test(2), kind: .newestPage)])
        queue.enqueue([.init(conversationID: .test(1), kind: .delta)])
        #expect(queue.count == 2)
        let first = queue.remove(.test(1))
        let second = queue.remove(.test(1))
        #expect(first)
        #expect(!second)
        #expect(queue.popNext()?.conversationID == .test(2))
        #expect(queue.popNext() == nil)
    }

    @Test("workers are claimed up to the limit and topped up as they finish")
    func claimsWorkersUpToLimit() {
        var queue = BackfillQueue()
        queue.enqueue((1...6).map { .init(conversationID: .test($0), kind: .delta) })
        #expect(queue.claimWorkers(limit: 4) == 4)
        #expect(queue.claimWorkers(limit: 4) == 0)
        queue.releaseWorker()
        #expect(queue.claimWorkers(limit: 4) == 1)
    }
}
