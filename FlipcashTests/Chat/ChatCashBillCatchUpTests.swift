//
//  ChatCashBillCatchUpTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// Refuses every store write while `refuses` is set.
nonisolated private final class SwitchableWriteGuard: StoreWriteGuard, @unchecked Sendable {
    private let lock = NSLock()
    private var _refuses = false

    var refuses: Bool {
        get { lock.withLock { _refuses } }
        set { lock.withLock { _refuses = newValue } }
    }

    func begin() throws {
        if refuses { throw StoreWriteRefused() }
    }

    func end() {}
}

/// The receive bill through `ConversationController`'s real write paths: a payment another writer
/// stored first and then delivered live, and payments a stream drop leaves to catch-up.
@MainActor
@Suite("Chat cash bill - catch-up and other writers")
struct ChatCashBillCatchUpTests {

    private let chat = ConversationID.test(1)
    private let me = UUID()
    private let them = UUID()

    /// Server time between message 40 (sent at 40 s) and message 41 (at 41 s).
    private let pingTime = Date(timeIntervalSince1970: 40.5)

    private func text(_ id: UInt64) -> ConversationMessage {
        ConversationMessage(id: MessageID(value: id), senderID: them, content: .text("m\(id)"), date: Date(timeIntervalSince1970: TimeInterval(id)), unreadSeq: id, eventSequence: id)
    }

    private func payment(_ id: UInt64) -> ConversationMessage {
        ConversationMessage(
            id: MessageID(value: id), senderID: them,
            content: .cash(ExchangedFiat(nativeAmount: .usd(20), rate: .oneToOne)),
            cashAction: .sent, cashReceiverID: me,
            date: Date(timeIntervalSince1970: TimeInterval(id)), unreadSeq: id, eventSequence: id
        )
    }

    private func live(_ message: ConversationMessage) -> ConversationStreamEvent {
        .chatEvents(conversationID: chat, events: [
            DecodedChatEvent(sequence: message.eventSequence, count: 1, mutations: [.sent(message)])
        ])
    }

    /// A controller holding messages 1...40 with the chat open in the foreground, and the bills it shows.
    @MainActor
    private final class Harness {
        let mock = MockConversations()
        let database: Database
        let controller: ConversationController
        let bills: ChatCashBillController
        var shown: [Session.BillDescription] = []

        init(chat: ConversationID, me: UserID, messages: [ConversationMessage], writeGuard: any StoreWriteGuard = .none) throws {
            mock.feed = [Conversation(id: chat, members: [], lastMessage: nil, lastActivity: Date(timeIntervalSince1970: 100), latestEventSequence: 40)]
            mock.messages = messages
            database = try Database.makeTemp(writeGuard: writeGuard).database
            controller = ConversationController(
                fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
                contactNaming: MockDMContactNaming(),
                database: database,
                owner: .generate()!, selfUserID: me
            )
            bills = ChatCashBillController(selfUserID: me)
            bills.isEnabled = { true }
            bills.openConversationID = { [unowned controller] in controller.visibleConversationID }
            bills.somethingOnTop = { false }
            bills.isForeground = { true }
            bills.isBillShowing = { [unowned self] in !self.shown.isEmpty }
            bills.verifiedState = { _ in .fresh() }
            bills.present = { [unowned self] in self.shown.append($0) }
            controller.chatCashBills = bills
        }

        /// Loads the chat, opens it, and optionally delivers the watch's first ping.
        func start(chat: ConversationID, pingAt pingTime: Date?) async throws {
            controller.start()
            try await waitUntil { self.mock.connectionStateStreamOpened }
            mock.emitConnectionState(.live)
            await controller.loadFeed()
            try #require(controller.messages(for: chat).last?.id.value == 40)
            controller.visibleConversationID = chat
            if let pingTime {
                mock.emitConnectionState(.pinged(serverTime: pingTime, receivedAt: .now))
                try await waitUntil { self.bills.watchAnchor == pingTime }
            }
        }

        /// Delivers `message` live and waits until the transcript holds it, so every event sent
        /// before it has been handled.
        func settle(with message: ConversationMessage, in chat: ConversationID) async throws {
            mock.emit(.chatEvents(conversationID: chat, events: [
                DecodedChatEvent(sequence: message.eventSequence, count: 1, mutations: [.sent(message)])
            ]))
            try await waitUntil { self.controller.messages(for: chat).contains { $0.id == message.id } }
        }

        /// Stores `messages` the way the notification extension does, outside the controller.
        func storeAsExtension(_ messages: [ConversationMessage], cursor: UInt64, in chat: ConversationID) throws {
            _ = try database.persistMessages(messages, cursor: cursor, conversationID: chat)
            controller.handleExtensionStoreWrite()
        }
    }

    // MARK: - Live, another writer first

    @Test("a payment the notification extension stored first bills once when the stream delivers it")
    func pushStoredPaymentBillsWhenDeliveredLive() async throws {
        let harness = try Harness(chat: chat, me: me, messages: (1...40).map(text))
        try await harness.start(chat: chat, pingAt: pingTime)
        defer { harness.controller.stop() }

        try harness.storeAsExtension([payment(41)], cursor: 40, in: chat)
        harness.mock.emit(live(payment(41)))
        try await waitUntil { harness.shown.count == 1 }
        #expect(harness.bills.billedMessageID?.value == 41)

        // A second delivery of the same payment is already seen.
        harness.shown.removeAll()
        harness.bills.billDidClose()
        harness.mock.emit(live(payment(41)))
        try await harness.settle(with: text(42), in: chat)
        #expect(harness.shown.isEmpty)
    }

    @Test("a payment the chat list refresh stored first bills once when the stream delivers it")
    func feedStoredPaymentBillsWhenDeliveredLive() async throws {
        let harness = try Harness(chat: chat, me: me, messages: (1...40).map(text))
        try await harness.start(chat: chat, pingAt: pingTime)
        defer { harness.controller.stop() }

        harness.mock.feed = [Conversation(id: chat, members: [], lastMessage: payment(41), lastActivity: Date(timeIntervalSince1970: 141), latestEventSequence: 41)]
        harness.mock.deltaBatches = [.init(messages: [payment(41)], checkpoint: 41)]
        harness.mock.deltaHead = 41
        await harness.controller.loadFeed()
        try #require(try harness.database.messageExists(id: MessageID(value: 41), conversationID: chat))

        harness.mock.emit(live(payment(41)))
        try await waitUntil { harness.shown.count == 1 }
        #expect(harness.bills.billedMessageID?.value == 41)
    }

    @Test("before the watch's first ping, a payment the extension stored first still does not bill")
    func pushStoredPaymentBeforeFirstPingDoesNotBill() async throws {
        let harness = try Harness(chat: chat, me: me, messages: (1...40).map(text))
        try await harness.start(chat: chat, pingAt: nil)
        defer { harness.controller.stop() }

        try harness.storeAsExtension([payment(41)], cursor: 40, in: chat)
        harness.mock.emit(live(payment(41)))
        try await harness.settle(with: text(42), in: chat)
        #expect(harness.shown.isEmpty, "the spec's accepted pre-ping window")
    }

    // MARK: - Stream drop

    @Test("a payment sent while the stream was down bills once when reconnect catch-up delivers it")
    func reconnectCatchUpBillsOnce() async throws {
        let harness = try Harness(chat: chat, me: me, messages: (1...40).map(text))
        try await harness.start(chat: chat, pingAt: pingTime)
        defer { harness.controller.stop() }

        // The stream drops and the server takes the payment during the gap: only the delta has it.
        harness.mock.emitConnectionState(.disconnected)
        harness.mock.deltaBatches = [.init(messages: [payment(41)], checkpoint: 41)]
        harness.mock.deltaHead = 41
        harness.mock.emitConnectionState(.live)
        try await waitUntil { harness.shown.count == 1 }
        #expect(harness.mock.deltaAfterSequences == [40], "the gap was fetched by GetDelta from the stored cursor")
        #expect(harness.bills.billedMessageID?.value == 41)

        // A replay of the caught-up payment is already seen.
        harness.shown.removeAll()
        harness.bills.billDidClose()
        harness.mock.emit(live(payment(41)))
        try await harness.settle(with: text(42), in: chat)
        #expect(harness.shown.isEmpty)

        // A new payment on the live stream still bills.
        harness.mock.emit(live(payment(43)))
        try await waitUntil { harness.shown.count == 1 }
        #expect(harness.bills.billedMessageID?.value == 43)
    }

    @Test("a payment the extension stored during the drop bills when reconnect catch-up returns nothing")
    func reconnectAfterPushStoredPaymentBills() async throws {
        let harness = try Harness(chat: chat, me: me, messages: (1...40).map(text))
        try await harness.start(chat: chat, pingAt: pingTime)
        defer { harness.controller.stop() }

        harness.mock.emitConnectionState(.disconnected)
        try harness.storeAsExtension([payment(41)], cursor: 40, in: chat)
        harness.mock.emitConnectionState(.live)
        try await waitUntil { harness.shown.count == 1 }
        #expect(harness.bills.billedMessageID?.value == 41)
    }

    @Test("a payment an in-stream gap fill recovers bills")
    func gapFillBills() async throws {
        let harness = try Harness(chat: chat, me: me, messages: (1...40).map(text))
        try await harness.start(chat: chat, pingAt: pingTime)
        defer { harness.controller.stop() }

        // Event 41 never arrives; 42 exposes the gap and the gap fill fetches both.
        harness.mock.deltaBatches = [.init(messages: [payment(41), text(42)], checkpoint: 42)]
        harness.mock.deltaHead = 42
        harness.mock.emit(live(text(42)))
        try await waitUntil { harness.shown.count == 1 }
        #expect(harness.bills.billedMessageID?.value == 41)
    }

    @Test("a catch-up after my own send fails to store does not bill a payment the extension stored")
    func sendWriteFailureCatchUpDoesNotBill() async throws {
        let writes = SwitchableWriteGuard()
        let harness = try Harness(chat: chat, me: me, messages: (1...40).map(text), writeGuard: writes)
        try await harness.start(chat: chat, pingAt: pingTime)
        defer { harness.controller.stop() }

        // Stored after the anchor and never delivered live, so a recovered bill would pick it up.
        try harness.storeAsExtension([payment(41)], cursor: 40, in: chat)

        // The server confirms my send, but storing the confirmed copy fails, which schedules a catch-up.
        harness.mock.sendResult = ConversationMessage(
            id: MessageID(value: 42), senderID: me, content: .text("mine"),
            date: Date(timeIntervalSince1970: 42), unreadSeq: 42, eventSequence: 42
        )
        let fetchesBefore = harness.mock.deltaAfterSequences.count
        writes.refuses = true
        await harness.controller.send("mine", to: chat)
        writes.refuses = false

        try await waitUntil { harness.mock.deltaAfterSequences.count > fetchesBefore }
        try await Task.sleep(for: .milliseconds(500))
        #expect(harness.shown.isEmpty, "only a reconnect or a stream sequence gap offers a recovered bill")
    }

    @Test("a live payment whose write fails bills once when the catch-up stores it")
    func liveWriteFailureCatchUpBills() async throws {
        let writes = SwitchableWriteGuard()
        let harness = try Harness(chat: chat, me: me, messages: (1...40).map(text), writeGuard: writes)
        try await harness.start(chat: chat, pingAt: pingTime)
        defer { harness.controller.stop() }

        harness.mock.deltaBatches = [.init(messages: [payment(41)], checkpoint: 41)]
        harness.mock.deltaHead = 41
        // The refused write schedules a catch-up, which parks on the gate until writes work again.
        harness.mock.holdDelta()
        let fetches = harness.mock.deltaAfterSequences.count
        writes.refuses = true
        harness.mock.emit(live(payment(41)))
        try await waitUntil(timeout: .seconds(10)) { harness.mock.deltaAfterSequences.count == fetches + 1 }
        #expect(harness.shown.isEmpty)
        writes.refuses = false
        harness.mock.releaseDelta()

        try await waitUntil(timeout: .seconds(10)) { harness.shown.count == 1 }
        #expect(harness.bills.billedMessageID?.value == 41)

        harness.shown.removeAll()
        harness.bills.billDidClose()
        harness.mock.emit(live(payment(41)))
        try await harness.settle(with: text(42), in: chat)
        #expect(harness.shown.isEmpty)
    }

    @Test("a gap fill whose batch fails to store bills once when the retry stores it")
    func gapFillWriteFailureRetryBills() async throws {
        let writes = SwitchableWriteGuard()
        let harness = try Harness(chat: chat, me: me, messages: (1...40).map(text), writeGuard: writes)
        try await harness.start(chat: chat, pingAt: pingTime)
        defer { harness.controller.stop() }

        harness.mock.deltaBatches = [.init(messages: [payment(41), text(42)], checkpoint: 42)]
        harness.mock.deltaHead = 42
        harness.mock.holdDelta()
        let fetches = harness.mock.deltaAfterSequences.count
        harness.mock.emit(live(text(42)))

        // The gap fill's fetch fails to store; its retry parks on the gate until writes work again.
        try await waitUntil(timeout: .seconds(10)) { harness.mock.deltaAfterSequences.count == fetches + 1 }
        writes.refuses = true
        harness.mock.releaseDelta()
        harness.mock.holdDelta()
        try await waitUntil(timeout: .seconds(10)) { harness.mock.deltaAfterSequences.count == fetches + 2 }
        #expect(harness.shown.isEmpty)
        writes.refuses = false
        harness.mock.releaseDelta()

        try await waitUntil(timeout: .seconds(10)) { harness.shown.count == 1 }
        #expect(harness.bills.billedMessageID?.value == 41)
    }

    @Test("a reconnect whose catch-up batch fails to store bills once when the retry stores it")
    func reconnectWriteFailureRetryBills() async throws {
        let writes = SwitchableWriteGuard()
        let harness = try Harness(chat: chat, me: me, messages: (1...40).map(text), writeGuard: writes)
        try await harness.start(chat: chat, pingAt: pingTime)
        defer { harness.controller.stop() }

        harness.mock.emitConnectionState(.disconnected)
        harness.mock.deltaBatches = [.init(messages: [payment(41)], checkpoint: 41)]
        harness.mock.deltaHead = 41
        harness.mock.holdDelta()
        let fetches = harness.mock.deltaAfterSequences.count
        harness.mock.emitConnectionState(.live)

        try await waitUntil(timeout: .seconds(10)) { harness.mock.deltaAfterSequences.count == fetches + 1 }
        writes.refuses = true
        harness.mock.releaseDelta()
        harness.mock.holdDelta()
        try await waitUntil(timeout: .seconds(10)) { harness.mock.deltaAfterSequences.count == fetches + 2 }
        #expect(harness.shown.isEmpty)
        writes.refuses = false
        harness.mock.releaseDelta()

        try await waitUntil(timeout: .seconds(10)) { harness.shown.count == 1 }
        #expect(harness.bills.billedMessageID?.value == 41)
    }

    @Test("a payment sent before the watch's first ping does not bill on reconnect")
    func reconnectWithoutPingDoesNotBill() async throws {
        let harness = try Harness(chat: chat, me: me, messages: (1...40).map(text))
        try await harness.start(chat: chat, pingAt: nil)
        defer { harness.controller.stop() }

        harness.mock.emitConnectionState(.disconnected)
        harness.mock.deltaBatches = [.init(messages: [payment(41)], checkpoint: 41)]
        harness.mock.deltaHead = 41
        harness.mock.emitConnectionState(.live)
        try await waitUntil { harness.controller.messages(for: chat).last?.id.value == 41 }
        try await harness.settle(with: text(42), in: chat)
        #expect(harness.shown.isEmpty)
    }
}
