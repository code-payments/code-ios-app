//
//  ChatCashBillTests.swift
//  FlipcashCoreTests
//

import Testing
import Foundation
@testable import FlipcashCore

@Suite("Chat cash bill trigger")
struct ChatCashBillTests {

    private let me = UUID()
    private let them = UUID()
    private let third = UUID()
    private let chatA = ConversationID(data: Data(repeating: 0xA1, count: 32))
    private let chatB = ConversationID(data: Data(repeating: 0xB2, count: 32))
    /// The device clock reading every watch event in a test is taken at, unless it says otherwise.
    private let t0 = ContinuousClock.now

    private func cash(
        from sender: UUID? = nil,
        id: UInt64 = 10,
        amount: FiatAmount = .usd(20),
        receiver: UUID? = nil,
        payments: [CashPayment] = [],
        action: CashAction = .sent,
        requestID: PaymentRequestID? = nil,
        cashReturn: CashReturn? = nil
    ) -> ConversationMessage {
        ConversationMessage(
            id: MessageID(value: id), senderID: sender ?? them,
            content: .cash(ExchangedFiat(nativeAmount: amount, rate: .oneToOne)),
            cashAction: action, cashReceiverID: receiver, cashPayments: payments,
            paymentRequestID: requestID, cashReturn: cashReturn,
            date: Date(timeIntervalSince1970: 2_000_000), unreadSeq: 1
        )
    }

    private func context(
        in conversation: ConversationID? = nil,
        open: ConversationID?? = nil,
        flag: Bool = true,
        onTop: Bool = false,
        busy: Bool = false
    ) -> ChatCashBill.Context {
        ChatCashBill.Context(
            selfUserID: me,
            messageConversationID: conversation ?? chatA,
            openConversationID: open ?? chatA,
            flagEnabled: flag, somethingOnTop: onTop, billBusy: busy
        )
    }

    private func amount(_ message: ConversationMessage, _ context: ChatCashBill.Context) -> Decimal? {
        ChatCashBill.billAmount(for: message, in: context)?.nativeAmount.value
    }

    // 1
    @Test("Live cash from someone else to me shows a bill of the message amount")
    func liveCashToMe() {
        #expect(amount(cash(receiver: me), context()) == 20)
    }

    // 2
    @Test("My own send never shows a bill")
    func ownSend() {
        #expect(amount(cash(from: me, receiver: them), context()) == nil)
    }

    // 3
    @Test("A group send shows my share, not the total")
    func groupShare() throws {
        let payments = [
            CashPayment(receiverID: third, nativeAmount: 5, quarks: 5_000_000),
            CashPayment(receiverID: me, nativeAmount: 7.5, quarks: 7_500_000),
            CashPayment(receiverID: UUID(), nativeAmount: 7.5, quarks: 7_500_000),
        ]
        let message = cash(amount: .usd(20), payments: payments)
        let share = try #require(ChatCashBill.billAmount(for: message, in: context()))
        #expect(share.nativeAmount.value == Decimal(string: "7.5"))
        #expect(share.onChainAmount.quarks == 7_500_000)
        #expect(share.nativeAmount.currency == .usd)
    }

    // 4
    @Test("A group send that does not list me shows nothing")
    func groupNotAReceiver() {
        let payments = [
            CashPayment(receiverID: third, nativeAmount: 10, quarks: 10_000_000),
            CashPayment(receiverID: UUID(), nativeAmount: 10, quarks: 10_000_000),
        ]
        #expect(amount(cash(payments: payments), context()) == nil)
    }

    @Test("A single-receiver send to someone else shows nothing")
    func singleReceiverNotMe() {
        #expect(amount(cash(receiver: third), context()) == nil)
    }

    @Test("A legacy DM cash message with no receiver on record pays me in full")
    func legacyNoReceiver() {
        #expect(amount(cash(), context()) == 20)
    }

    @Test("Text is never a payment")
    func textMessage() {
        let text = ConversationMessage(
            id: MessageID(value: 10), senderID: them, content: .text("hi"),
            date: Date(timeIntervalSince1970: 2_000_000), unreadSeq: 1
        )
        #expect(ChatCashBill.billAmount(for: text, in: context()) == nil)
    }

    // 5
    @Test("Cash in a chat that is not the open one shows nothing")
    func otherChat() {
        #expect(amount(cash(receiver: me), context(in: chatB)) == nil)
    }

    // 6
    @Test("With no chat open nothing shows")
    func noChatOpen() {
        #expect(amount(cash(receiver: me), context(open: .some(nil))) == nil)
    }

    // 8, 9
    @Test("Anything over the chat, or the chat inside a sheet, drops the payment")
    func somethingOnTop() {
        #expect(amount(cash(receiver: me), context(onTop: true)) == nil)
    }

    // 10
    @Test("While a chat bill is showing or preparing, further payments are dropped")
    func firstOneWins() {
        #expect(amount(cash(receiver: me), context(busy: true)) == nil)
        // Not queued: once the bill closes, the same message no longer qualifies by being replayed
        // through the live path, because the caller only evaluates each message as it lands.
        #expect(amount(cash(id: 11, receiver: me), context(busy: false)) == 20)
    }

    // 11
    @Test("With the flag off nothing shows")
    func flagOff() {
        #expect(amount(cash(receiver: me), context(flag: false)) == nil)
    }

    // 17
    @Test("A tip, a request payment and a Send Back return each show a bill")
    func tipRequestAndReturn() {
        let tip = cash(receiver: me, action: .tipped)
        let request = cash(receiver: me, requestID: PaymentRequestID(data: Data([1, 2, 3])))
        let sendBack = cash(
            receiver: me,
            cashReturn: CashReturn(hasOffer: false, returnOf: .init(messageID: MessageID(value: 3)))
        )
        for message in [tip, request, sendBack] {
            #expect(amount(message, context()) == 20)
        }
    }

    // MARK: - Watch

    private func payment(_ id: UInt64, at seconds: TimeInterval, from sender: UUID? = nil) -> ConversationMessage {
        ConversationMessage(
            id: MessageID(value: id), senderID: sender ?? them,
            content: .cash(ExchangedFiat(nativeAmount: .usd(20), rate: .oneToOne)),
            cashAction: .sent, cashReceiverID: sender == me ? them : me,
            date: Date(timeIntervalSince1970: seconds), unreadSeq: id
        )
    }

    /// A watch on `chatA`, anchored at 100 s unless `anchor` is nil.
    private func watching(anchor: TimeInterval? = 100) -> ChatCashBill.Watch {
        var watch = ChatCashBill.Watch(selfUserID: me)
        watch.chatBecameVisible(chatA, at: t0)
        if let anchor { watch.streamPinged(at: Date(timeIntervalSince1970: anchor), receivedAt: t0) }
        return watch
    }

    private func ids(_ messages: [ConversationMessage]) -> [UInt64] { messages.map(\.id.value) }

    @Test("A live payment new to the device is owed, and only once")
    func liveNewPayment() {
        var watch = watching(anchor: nil)
        #expect(ids(watch.owedLive([payment(6, at: 50)], in: chatA, storedThrough: MessageID(value: 5))) == [6])
        #expect(watch.owedLive([payment(6, at: 50)], in: chatA, storedThrough: MessageID(value: 6)).isEmpty)
    }

    @Test("A live payment another writer stored first is owed only after the anchor")
    func liveStoredFirst() {
        var anchored = watching()
        #expect(ids(anchored.owedLive([payment(6, at: 100)], in: chatA, storedThrough: MessageID(value: 6))) == [6])

        var unanchored = watching(anchor: nil)
        #expect(unanchored.owedLive([payment(6, at: 100)], in: chatA, storedThrough: MessageID(value: 6)).isEmpty)

        var early = watching()
        #expect(early.owedLive([payment(6, at: 99)], in: chatA, storedThrough: MessageID(value: 6)).isEmpty)
    }

    @Test("Catch-up owes the newest unseen payment after the anchor and marks the rest seen")
    func catchUpNewest() {
        var watch = watching()
        let stored = [payment(4, at: 90), payment(5, at: 100), payment(6, at: 101), payment(7, at: 102, from: me)]
        #expect(watch.owedAfterCatchUp(stored: stored, in: chatA)?.id.value == 6)
        #expect(watch.owedAfterCatchUp(stored: stored, in: chatA) == nil)
        #expect(watch.owedLive([payment(5, at: 100)], in: chatA, storedThrough: MessageID(value: 7)).isEmpty)
    }

    @Test("Catch-up owes nothing without an anchor or in another chat")
    func catchUpNeedsAnchoredWatch() {
        var unanchored = watching(anchor: nil)
        #expect(unanchored.owedAfterCatchUp(stored: [payment(6, at: 200)], in: chatA) == nil)
        var other = watching()
        #expect(other.owedAfterCatchUp(stored: [payment(6, at: 200)], in: chatB) == nil)
    }

    @Test("Backgrounding ends the watch; coming back starts a new one anchored at the server time on return")
    func backgroundEndsWatch() {
        var watch = watching()
        watch.appEnteredBackground()
        #expect(watch.conversationID == nil)
        #expect(watch.anchor == nil)
        watch.appEnteredForeground(at: t0 + .seconds(600))
        #expect(watch.conversationID == chatA)
        #expect(watch.anchor == Date(timeIntervalSince1970: 700))
        #expect(watch.owedAfterCatchUp(stored: [payment(6, at: 200)], in: chatA) == nil)
        #expect(watch.owedAfterCatchUp(stored: [payment(7, at: 700)], in: chatA)?.id.value == 7)
    }

    @Test("Before any ping, a watch restarted by coming back needs its own ping")
    func backgroundBeforeAnyPing() {
        var watch = watching(anchor: nil)
        watch.appEnteredBackground()
        watch.appEnteredForeground(at: t0)
        #expect(watch.conversationID == chatA)
        #expect(watch.anchor == nil)
        #expect(watch.owedAfterCatchUp(stored: [payment(6, at: 200)], in: chatA) == nil)
        watch.streamPinged(at: Date(timeIntervalSince1970: 150), receivedAt: t0 + .seconds(5))
        #expect(watch.anchor == Date(timeIntervalSince1970: 150))
    }

    @Test("A ping outside any watch anchors the next watch at the estimated server time")
    func pingBeforeWatchSeedsAnchor() {
        var watch = ChatCashBill.Watch(selfUserID: me)
        watch.streamPinged(at: Date(timeIntervalSince1970: 100), receivedAt: t0)
        #expect(watch.anchor == nil)
        watch.chatBecameVisible(chatA, at: t0 + .seconds(20))
        #expect(watch.anchor == Date(timeIntervalSince1970: 120))
    }

    @Test("A later ping that raises the offset moves the next watch's anchor")
    func laterPingRaisesOffset() {
        var watch = ChatCashBill.Watch(selfUserID: me)
        watch.streamPinged(at: Date(timeIntervalSince1970: 100), receivedAt: t0 + .seconds(8))
        watch.streamPinged(at: Date(timeIntervalSince1970: 110), receivedAt: t0 + .seconds(10))
        watch.chatBecameVisible(chatA, at: t0 + .seconds(20))
        // Offset 100 from the second ping, not 92 from the first (which would give 112).
        #expect(watch.anchor == Date(timeIntervalSince1970: 120))
        #expect(watch.owedLive([payment(6, at: 115)], in: chatA, storedThrough: MessageID(value: 6)).isEmpty)
        #expect(ids(watch.owedLive([payment(7, at: 120)], in: chatA, storedThrough: MessageID(value: 7))) == [7])
    }

    @Test("A ping during a watch does not move its anchor")
    func pingKeepsSetAnchor() {
        var watch = ChatCashBill.Watch(selfUserID: me)
        watch.streamPinged(at: Date(timeIntervalSince1970: 100), receivedAt: t0)
        watch.chatBecameVisible(chatA, at: t0 + .seconds(20))
        watch.streamPinged(at: Date(timeIntervalSince1970: 135), receivedAt: t0 + .seconds(30))
        #expect(watch.anchor == Date(timeIntervalSince1970: 120))
    }

    @Test("A ping read late does not pull the next watch's anchor back")
    func latePingIgnored() {
        var watch = ChatCashBill.Watch(selfUserID: me)
        watch.streamPinged(at: Date(timeIntervalSince1970: 100), receivedAt: t0)
        watch.streamPinged(at: Date(timeIntervalSince1970: 110), receivedAt: t0 + .seconds(600))
        watch.chatBecameVisible(chatA, at: t0 + .seconds(600))
        #expect(watch.anchor == Date(timeIntervalSince1970: 700))
    }

    @Test("Returning from inactive without a background keeps the watch and its anchor")
    func inactiveKeepsWatch() {
        var watch = watching()
        watch.appEnteredForeground(at: t0)
        #expect(watch.anchor == Date(timeIntervalSince1970: 100))
        #expect(watch.owedAfterCatchUp(stored: [payment(6, at: 200)], in: chatA)?.id.value == 6)
    }

    @Test("Seen is keyed by chat, so the same id in another chat stays owed")
    func seenIsPerChat() {
        var watch = watching()
        _ = watch.owedLive([payment(6, at: 200)], in: chatB, storedThrough: MessageID(value: 5))
        #expect(watch.owedAfterCatchUp(stored: [payment(6, at: 200)], in: chatA)?.id.value == 6)
    }
}
