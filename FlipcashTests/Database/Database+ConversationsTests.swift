//
//  Database+ConversationsTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import os
import Testing
@testable import FlipcashCore
import FlipcashStore
import SQLite
@testable import Flipcash
import FlipcashAPI

@Suite("Conversation offline cache round-trip")
struct DatabaseConversationsTests {

    private let selfID = UUID()
    private let otherID = UUID()

    private func textMessage(id: UInt64, at seconds: TimeInterval = 0) -> ConversationMessage {
        ConversationMessage(
            id: MessageID(value: id),
            senderID: otherID,
            content: .text("message-\(id)"),
            date: Date(timeIntervalSince1970: seconds),
            unreadSeq: id
        )
    }

    /// The rate is synthesized from the amounts the same way the read path
    /// does, so round-trip equality covers the whole ExchangedFiat.
    private func cashMessage(id: UInt64) -> ConversationMessage {
        let onChain = TokenAmount(quarks: 12_500_000, mint: .usdf)
        let native = FiatAmount(value: Decimal(12.5), currency: .usd)
        return ConversationMessage(
            id: MessageID(value: id),
            senderID: selfID,
            content: .cash(ExchangedFiat(
                onChainAmount: onChain,
                nativeAmount: native,
                currencyRate: Rate(fx: native.value / onChain.decimalValue, currency: .usd)
            )),
            date: Date(timeIntervalSince1970: 50),
            unreadSeq: id
        )
    }

    private func conversation(
        byte: UInt8,
        members: [ConversationMember] = [],
        lastMessage: ConversationMessage? = nil,
        lastActivity: Date = Date(timeIntervalSince1970: 100)
    ) -> Conversation {
        Conversation(
            id: ConversationID.test(byte),
            members: members,
            lastMessage: lastMessage,
            lastActivity: lastActivity
        )
    }

    // MARK: - Messages -

    @Test("Text and cash messages round-trip, oldest first")
    func messagesRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let messages = [textMessage(id: 2, at: 60), cashMessage(id: 3), textMessage(id: 1, at: 30)]

        try database.upsertConversationMessages(messages, conversationID: id)

        let loaded = try database.getConversationMessages(conversationID: id)
        #expect(loaded == [textMessage(id: 1, at: 30), textMessage(id: 2, at: 60), cashMessage(id: 3)])
    }

    @Test("Cash message native amounts round-trip exactly", arguments: ["0.1", "0.15", "0.33", "1.11", "2.23", "7.77", "99.99"])
    func cashMessagePrecisionRoundTrip(_ amountString: String) throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)

        let amount = Decimal(string: amountString)!
        let onChain = TokenAmount(quarks: 100_000_000, mint: .usdf)
        let native = FiatAmount(value: amount, currency: .usd)
        let message = ConversationMessage(
            id: MessageID(value: 1),
            senderID: selfID,
            content: .cash(ExchangedFiat(
                onChainAmount: onChain,
                nativeAmount: native,
                currencyRate: Rate(fx: native.value / onChain.decimalValue, currency: .usd)
            )),
            date: Date(timeIntervalSince1970: 50),
            unreadSeq: 1
        )

        try database.upsertConversationMessages([message], conversationID: id)
        let loaded = try database.getConversationMessages(conversationID: id)

        #expect(loaded.count == 1)
        let loadedMessage = try #require(loaded.first)
        switch loadedMessage.content {
        case .cash(let loadedExchanged):
            #expect(loadedExchanged.nativeAmount.value == amount)
        case .text, .deleted, .encrypted, .widget, .media, .system:
            Issue.record("Expected cash message content")
        }
    }

    @Test("A group send's per-recipient parts round-trip, so its bubble survives a relaunch")
    func cashPaymentsRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let onChain = TokenAmount(quarks: 1_000_000, mint: .usdf)
        let native = FiatAmount(value: 1, currency: .usd)
        let parts = [
            CashPayment(receiverID: UUID(), nativeAmount: 0.34, quarks: 340_000),
            CashPayment(receiverID: UUID(), nativeAmount: 0.33, quarks: 330_000),
            CashPayment(receiverID: nil, nativeAmount: 0.33, quarks: 330_000),
        ]
        func cash(_ n: UInt64, _ payments: [CashPayment]) -> ConversationMessage {
            ConversationMessage(
                id: MessageID(value: n),
                senderID: selfID,
                content: .cash(ExchangedFiat(onChainAmount: onChain, nativeAmount: native, currencyRate: Rate(fx: 1, currency: .usd))),
                cashPayments: payments,
                date: Date(timeIntervalSince1970: TimeInterval(n)),
                unreadSeq: n
            )
        }

        try database.upsertConversationMessages([cash(1, parts), cash(2, [])], conversationID: id)
        let loaded = try database.getConversationMessages(conversationID: id)

        #expect(loaded.map(\.cashPayments) == [parts, []])
    }

    @Test("A single-receiver group payment keeps its receiver across a relaunch")
    func cashReceiverRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let receiver = UUID()
        func cash(_ n: UInt64, _ receiverID: UserID?) -> ConversationMessage {
            ConversationMessage(
                id: MessageID(value: n),
                senderID: selfID,
                content: .cash(ExchangedFiat(
                    onChainAmount: TokenAmount(quarks: 1_000_000, mint: .usdf),
                    nativeAmount: FiatAmount(value: 1, currency: .usd),
                    currencyRate: Rate(fx: 1, currency: .usd)
                )),
                cashReceiverID: receiverID,
                date: Date(timeIntervalSince1970: TimeInterval(n)),
                unreadSeq: n
            )
        }

        try database.upsertConversationMessages([cash(1, receiver), cash(2, nil)], conversationID: id)
        let loaded = try database.getConversationMessages(conversationID: id)

        #expect(loaded.map(\.cashReceiverID) == [receiver, nil])
    }

    @Test("A cash message's return offer and returned message round-trip, and a plain cash message reads back nil")
    func cashReturnRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        func cash(_ n: UInt64, _ cashReturn: CashReturn?) -> ConversationMessage {
            ConversationMessage(
                id: MessageID(value: n),
                senderID: UUID(),
                content: .cash(ExchangedFiat(
                    onChainAmount: TokenAmount(quarks: 1_000_000, mint: .usdf),
                    nativeAmount: FiatAmount(value: 1, currency: .usd),
                    currencyRate: Rate(fx: 1, currency: .usd)
                )),
                cashReturn: cashReturn,
                date: Date(timeIntervalSince1970: TimeInterval(n)),
                unreadSeq: n
            )
        }
        let offer = CashReturn(hasOffer: true, returnOf: nil)
        let returning = CashReturn(hasOffer: false, returnOf: .init(messageID: MessageID(value: 1)))
        let both = CashReturn(hasOffer: true, returnOf: .init(messageID: MessageID(value: 2)))

        try database.upsertConversationMessages([cash(1, offer), cash(2, returning), cash(3, both), cash(4, nil)], conversationID: id)
        let loaded = try database.getConversationMessages(conversationID: id)

        #expect(loaded.map(\.cashReturn) == [offer, returning, both, nil])
    }

    @Test("Widget messages round-trip, including a payment request, and a widget with no username reads back as unrecognized")
    func widgetMessageRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let alice = try #require(Username("alice"))
        func widget(_ n: UInt64, _ content: ConversationMessage.Widget) -> ConversationMessage {
            ConversationMessage(id: MessageID(value: n), senderID: UUID(), content: .widget(content),
                                date: Date(timeIntervalSince1970: TimeInterval(n)), unreadSeq: n)
        }
        try database.upsertConversationMessages(
            [
                widget(1, .shareProfile(ShareProfileWidget(username: alice))), widget(2, .unrecognized),
                widget(3, .paymentRequest(PaymentRequestID(data: Data([1, 2, 3])))),
            ],
            conversationID: id
        )
        let loaded = try database.getConversationMessages(conversationID: id)
        #expect(loaded.map(\.content) == [
            .widget(.shareProfile(ShareProfileWidget(username: alice))), .widget(.unrecognized),
            .widget(.paymentRequest(PaymentRequestID(data: Data([1, 2, 3])))),
        ])
    }

    @Test("Cash message tip action round-trips", arguments: [CashAction.sent, .tipped])
    func cashMessageActionRoundTrip(_ action: CashAction) throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)

        let onChain = TokenAmount(quarks: 100_000_000, mint: .usdf)
        let native = FiatAmount(value: 5, currency: .usd)
        let message = ConversationMessage(
            id: MessageID(value: 1),
            senderID: selfID,
            content: .cash(ExchangedFiat(
                onChainAmount: onChain,
                nativeAmount: native,
                currencyRate: Rate(fx: native.value / onChain.decimalValue, currency: .usd)
            )),
            cashAction: action,
            date: Date(timeIntervalSince1970: 50),
            unreadSeq: 1
        )

        try database.upsertConversationMessages([message], conversationID: id)
        let loaded = try #require(try database.getConversationMessages(conversationID: id).first)
        #expect(loaded.cashAction == action)
    }

    @Test("Cash messages with non-exact FX rates round-trip without precision loss", arguments: [
        (Decimal(string: "1")!, UInt64(3_000_000)),
        (Decimal(string: "100")!, UInt64(7_000_000)),
        (Decimal(string: "2.5")!, UInt64(7_000_000)),
        (Decimal(string: "1000")!, UInt64(17_000_000)),
        (Decimal(string: "0.001")!, UInt64(3_000_000)),
    ])
    func fxPrecisionRoundTrip(nativeValue: Decimal, quarks: UInt64) throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)

        let onChain = TokenAmount(quarks: quarks, mint: .usdf)
        let native = FiatAmount(value: nativeValue, currency: .usd)
        let message = ConversationMessage(
            id: MessageID(value: 1),
            senderID: selfID,
            content: .cash(ExchangedFiat(
                onChainAmount: onChain,
                nativeAmount: native,
                currencyRate: Rate(fx: native.value / onChain.decimalValue, currency: .usd)
            )),
            date: Date(timeIntervalSince1970: 50),
            unreadSeq: 1
        )

        try database.upsertConversationMessages([message], conversationID: id)
        let loaded = try database.getConversationMessages(conversationID: id)

        #expect(loaded == [message])
    }

    @Test("Re-upserting a message id replaces the row with a newer version instead of duplicating it")
    func messageUpsertReplaces() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)

        // Last-writer-wins: a strictly-newer event_sequence replaces the row in place (no duplicate);
        // an equal version is kept (covered by the identity tests below).
        let first = ConversationMessage(id: MessageID(value: 1), senderID: otherID, content: .text("first"),
            date: Date(timeIntervalSince1970: 0), unreadSeq: 1, eventSequence: 1)
        let newer = ConversationMessage(id: MessageID(value: 1), senderID: otherID, content: .text("second"),
            date: Date(timeIntervalSince1970: 99), unreadSeq: 1, eventSequence: 2)
        try database.upsertConversationMessages([first], conversationID: id)
        try database.upsertConversationMessages([newer], conversationID: id)

        let loaded = try database.getConversationMessages(conversationID: id)
        #expect(loaded.count == 1)          // no duplicate
        #expect(loaded == [newer])          // newer version won
    }

    @Test("Sub-second message dates round-trip exactly")
    func subSecondDateRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let message = ConversationMessage(
            id: MessageID(value: 1),
            senderID: otherID,
            content: .text("hi"),
            date: Date(timeIntervalSinceReferenceDate: 800_000_000.123456),
            unreadSeq: 1
        )

        try database.upsertConversationMessages([message], conversationID: id)

        #expect(try database.getConversationMessages(conversationID: id) == [message])
    }

    @Test("Retains all history — no prune")
    func retainsAllHistory() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let count = 300

        try database.upsertConversationMessages(
            (1...UInt64(count)).map { textMessage(id: $0) },
            conversationID: id
        )

        let all = try database.getConversationMessages(conversationID: id)
        #expect(all.count == count)                    // nothing pruned
        #expect(all.first?.id.value == 1)
        #expect(all.last?.id.value == UInt64(count))
    }

    @Test("A windowed read returns the newest N, oldest-first")
    func windowedReadReturnsNewest() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let count = 250

        try database.upsertConversationMessages(
            (1...UInt64(count)).map { textMessage(id: $0) },
            conversationID: id
        )

        let window = try database.messagesWindow(conversationID: id, limit: 100)
        #expect(window.count == 100)
        #expect(window.first?.id.value == UInt64(count - 100 + 1))   // oldest-first
        #expect(window.last?.id.value == UInt64(count))              // newest at the tail
    }

    @Test("An id-anchored read returns everything from the anchor to the newest")
    func anchoredReadGrowsAtTheTail() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        try database.upsertConversationMessages(
            (1...100).map { textMessage(id: $0) },
            conversationID: id
        )

        let window = try database.messages(conversationID: id, from: 40)
        #expect(window.first?.id.value == 40)     // anchor included
        #expect(window.last?.id.value == 100)
        // An arrival grows the window at the tail; the anchor row never slides out.
        try database.upsertConversationMessages([textMessage(id: 101)], conversationID: id)
        let grown = try database.messages(conversationID: id, from: 40)
        #expect(grown.first?.id.value == 40)
        #expect(grown.last?.id.value == 101)
    }

    @Test("olderAnchor steps back by N rows and clamps to the oldest available")
    func olderAnchorSteps() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        try database.upsertConversationMessages(
            (1...100).map { textMessage(id: $0) },
            conversationID: id
        )

        #expect(try database.olderAnchor(conversationID: id, before: 60, step: 40) == 20)   // a full step
        #expect(try database.olderAnchor(conversationID: id, before: 20, step: 40) == 1)    // clamps to oldest
        #expect(try database.olderAnchor(conversationID: id, before: 1, step: 40) == nil)   // exhausted
    }

    @Test("History is retained per conversation and the feed preview is the newest message")
    func historyScopedAndPreviewSurvives() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let heavy = ConversationID.test(1)
        let light = ConversationID.test(2)
        let count = 200

        try database.upsertConversation(conversation(byte: 1))
        try database.upsertConversation(conversation(byte: 2))
        try database.upsertConversationMessages(
            (1...UInt64(count)).map { textMessage(id: $0) },
            conversationID: heavy
        )
        try database.upsertConversationMessages([textMessage(id: 1)], conversationID: light)

        #expect(try database.getConversationMessages(conversationID: heavy).count == count)   // retained
        #expect(try database.getConversationMessages(conversationID: light).map(\.id.value) == [1])
        let previews = try database.getConversations().map(\.lastMessage?.id.value)
        #expect(previews.contains(UInt64(count)))
    }

    @Test("a message stored after the row's last activity moves the cached activity forward")
    func cachedActivityFollowsStoredMessages() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        try database.upsertConversation(conversation(byte: 1))
        let before = try #require(try database.getConversations().first).lastActivity
        // What the notification extension writes: a message row and nothing on the conversation.
        let pushed = ConversationMessage(
            id: MessageID(value: 7), senderID: nil, content: .text("pushed"),
            date: before.addingTimeInterval(3600), unreadSeq: 7, eventSequence: 7
        )
        try database.persistMessages([pushed], cursor: 0, conversationID: id)
        let loaded = try #require(try database.getConversations().first)
        #expect(loaded.lastActivity == pushed.date)
        #expect(loaded.lastMessage?.id.value == 7)
    }

    // MARK: - Identity + atomicity

    @Test("clientMessageID round-trips through the cache")
    func clientMessageIDRoundTrips() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let clientID = UUID()
        let message = ConversationMessage(
            id: MessageID(value: 5), senderID: selfID, content: .text("hi"),
            date: Date(timeIntervalSince1970: 0), unreadSeq: 5, clientMessageID: clientID
        )
        try database.upsertConversationMessages([message], conversationID: ConversationID.test(1))
        #expect(try database.getConversationMessages(conversationID: ConversationID.test(1)).first?.clientMessageID == clientID)
    }

    @Test("equal eventSequence adopts a missing client id without changing content")
    func equalSequenceAdoptsClientID() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let stored = ConversationMessage(id: MessageID(value: 5), senderID: selfID, content: .text("hi"),
            date: Date(timeIntervalSince1970: 0), unreadSeq: 5, eventSequence: 3)
        try database.upsertConversationMessages([stored], conversationID: id)
        // An equal-version copy carrying the client id (a reconcile landing after the stream echo).
        let clientID = UUID()
        let echo = ConversationMessage(id: MessageID(value: 5), senderID: selfID, content: .text("hi"),
            date: Date(timeIntervalSince1970: 0), unreadSeq: 5, eventSequence: 3, clientMessageID: clientID)
        try database.upsertConversationMessages([echo], conversationID: id)
        let row = try database.getConversationMessages(conversationID: id).first
        #expect(row?.clientMessageID == clientID)   // adopted
        #expect(row?.content == .text("hi"))         // content unchanged
    }

    @Test("a newer version preserves the stored client id when it lacks one")
    func newerVersionPreservesClientID() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let clientID = UUID()
        let stored = ConversationMessage(id: MessageID(value: 5), senderID: selfID, content: .text("hi"),
            date: Date(timeIntervalSince1970: 0), unreadSeq: 5, eventSequence: 3, clientMessageID: clientID)
        try database.upsertConversationMessages([stored], conversationID: id)
        // A newer edit arrives with no client id (the server never echoes it).
        let edit = ConversationMessage(id: MessageID(value: 5), senderID: selfID, content: .text("edited"),
            date: Date(timeIntervalSince1970: 0), unreadSeq: 5, eventSequence: 4)
        try database.upsertConversationMessages([edit], conversationID: id)
        let row = try database.getConversationMessages(conversationID: id).first
        #expect(row?.content == .text("edited"))    // newer content won
        #expect(row?.clientMessageID == clientID)   // identity preserved
    }

    // Proves the batch + cursor both land on success. The rollback-on-partial-failure half of
    // atomicity is guaranteed by the single `writer.transaction`, but isn't unit-exercisable without a
    // DB fault-injection hook (which would be production test-support), so it stands by construction.
    @Test("persistMessages writes the batch and advances the cursor together")
    func persistMessagesAdvancesCursorAtomically() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        try database.upsertConversation(conversation(byte: 1))   // the cursor lives on the conversation row
        try database.persistMessages([textMessage(id: 5), textMessage(id: 6)], cursor: 42, conversationID: id)
        #expect(try database.getConversationMessages(conversationID: id).map(\.id.value) == [5, 6])
        #expect(try database.getCatchupCursors()[id] == 42)
    }

    @Test("persistMessages does not write an unestablished (zero) cursor")
    func persistMessagesSkipsZeroCursor() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        try database.upsertConversation(conversation(byte: 1))
        try database.persistMessages([textMessage(id: 5)], cursor: 0, conversationID: id)
        #expect(try database.getConversationMessages(conversationID: id).map(\.id.value) == [5])
        #expect(try database.getCatchupCursors()[id] == nil)   // nothing written
    }

    @Test("persistMessages reports a change only when a message row changed")
    func persistMessagesReportsChange() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        try database.upsertConversation(conversation(byte: 1))
        #expect(try database.persistMessages([textMessage(id: 5)], cursor: 0, conversationID: id))
        // The same row again, as a catch-up re-fetching what the notification extension stored.
        #expect(try database.persistMessages([textMessage(id: 5)], cursor: 42, conversationID: id) == false)
        #expect(try database.catchupCursor(conversationID: id) == 42)   // the cursor still advances
        let edited = ConversationMessage(id: MessageID(value: 5), senderID: otherID, content: .text("edited"), date: Date(timeIntervalSince1970: 0), unreadSeq: 5, eventSequence: 2)
        #expect(try database.persistMessages([edited], cursor: 0, conversationID: id))
    }

    @Test("upsertConversation reports a change only when its last-message row changed")
    func upsertConversationReportsChange() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let stored = conversation(byte: 1, lastMessage: textMessage(id: 5))
        #expect(try database.upsertConversation(stored))
        #expect(try database.upsertConversation(stored) == false)
    }

    @Test("catchupCursor round-trips the persisted cursor for one conversation")
    func catchupCursorRoundTrips() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        try database.upsertConversation(conversation(byte: 1))
        #expect(try database.catchupCursor(conversationID: id) == 0)   // none yet
        try database.persistMessages([textMessage(id: 5)], cursor: 42, conversationID: id)
        #expect(try database.catchupCursor(conversationID: id) == 42)
    }

    @Test("Messages are scoped to their conversation")
    func messagesAreScoped() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertConversationMessages([textMessage(id: 1)], conversationID: ConversationID.test(1))
        try database.upsertConversationMessages([textMessage(id: 2)], conversationID: ConversationID.test(2))

        #expect(try database.getConversationMessages(conversationID: ConversationID.test(1)).map(\.id.value) == [1])
        #expect(try database.getConversationMessages(conversationID: ConversationID.test(2)).map(\.id.value) == [2])
    }

    // MARK: - Event log persistence -

    @Test("event_sequence and a deleted tombstone round-trip")
    func eventSequenceAndTombstoneRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let text = ConversationMessage(id: MessageID(value: 1), senderID: otherID, content: .text("hi"), date: Date(timeIntervalSince1970: 10), unreadSeq: 1, eventSequence: 7)
        let tombstone = ConversationMessage(id: MessageID(value: 2), senderID: otherID, content: .deleted(.init(deletedBy: nil, deletedAt: Date(timeIntervalSince1970: 20))), date: Date(timeIntervalSince1970: 20), unreadSeq: 2, eventSequence: 9)

        try database.upsertConversationMessages([text, tombstone], conversationID: id)

        let loaded = try database.getConversationMessages(conversationID: id)
        #expect(loaded == [text, tombstone])
        #expect(loaded.map(\.eventSequence) == [7, 9])
        #expect(loaded.last?.isDeleted == true)
    }

    @Test("An equal-version copy that opens replaces a row stored as unsupported; an authentication failure stays",
          arguments: [(ConversationMessage.DecryptFailure.unsupported, true), (.authentication, false)])
    func equalSequenceReopensStoredFailure(stored failure: ConversationMessage.DecryptFailure, reopens: Bool) throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let sealed = ConversationMessage(
            id: MessageID(value: 5), senderID: otherID,
            content: .encrypted(scheme: 2, nonce: Data([1]), ciphertext: Data([2])),
            date: Date(timeIntervalSince1970: 0), unreadSeq: 5, eventSequence: 3
        )
        try database.upsertConversationMessages([sealed.opened(.failure(failure))], conversationID: id)

        try database.upsertConversationMessages([sealed.opened(.failure(.unsupported))], conversationID: id)
        #expect(try database.getConversationMessages(conversationID: id).first?.decryptFailure == failure)

        try database.upsertConversationMessages([sealed.opened(.success((content: .text("hi"), repliedTo: nil)))], conversationID: id)
        let row = try database.getConversationMessages(conversationID: id).first
        #expect(row?.content == (reopens ? .text("hi") : sealed.content))
        #expect(row?.decryptFailure == (reopens ? nil : failure))
    }

    @Test("An encrypted message round-trips scheme, nonce, and ciphertext byte for byte")
    func encryptedMessageRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let message = ConversationMessage(
            id: MessageID(value: 1),
            senderID: otherID,
            content: .encrypted(scheme: 1, nonce: Data(repeating: 0xAB, count: 24), ciphertext: Data([0x01, 0x02, 0x03, 0x04])),
            date: Date(timeIntervalSince1970: 10),
            unreadSeq: 1,
            eventSequence: 3
        )

        try database.upsertConversationMessages([message], conversationID: id)

        let loaded = try database.getConversationMessages(conversationID: id)
        #expect(loaded == [message])
        guard case .encrypted(let scheme, let nonce, let ciphertext) = loaded.first?.content else {
            Issue.record("expected encrypted content")
            return
        }
        #expect(scheme == 1)
        #expect(nonce == Data(repeating: 0xAB, count: 24))
        #expect(ciphertext == Data([0x01, 0x02, 0x03, 0x04]))
    }

    @Test("System messages round-trip their join event, and plain system text reads back with none")
    func systemMessageRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let joiner = UUID()
        let admitter = UUID()
        func system(_ n: UInt64, _ event: ConversationMessage.SystemEvent?) -> ConversationMessage {
            ConversationMessage(id: MessageID(value: n), senderID: nil, content: .system(fallbackText: "notice \(n)", event: event),
                                date: Date(timeIntervalSince1970: TimeInterval(n)), unreadSeq: n)
        }
        try database.upsertConversationMessages(
            [system(1, .userJoined(userID: joiner, admittedBy: nil)),
             system(2, .userJoined(userID: joiner, admittedBy: admitter)),
             system(3, nil),
             system(4, .userJoinedViaInvite(userID: joiner, invitedBy: admitter))],
            conversationID: id
        )
        let loaded = try database.getConversationMessages(conversationID: id)
        #expect(loaded.map(\.content) == [
            .system(fallbackText: "notice 1", event: .userJoined(userID: joiner, admittedBy: nil)),
            .system(fallbackText: "notice 2", event: .userJoined(userID: joiner, admittedBy: admitter)),
            .system(fallbackText: "notice 3", event: nil),
            .system(fallbackText: "notice 4", event: .userJoinedViaInvite(userID: joiner, invitedBy: admitter)),
        ])
    }

    @Test("A media message round-trips its attachment, caption, and reply target")
    func mediaMessageRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let attachment = MediaAttachment(blobID: BlobID(data: Data([9, 8, 7])), width: 300, height: 400, blurhash: "LEHV6nWB2yk8")
        let captioned = ConversationMessage(
            id: MessageID(value: 1), senderID: otherID,
            content: .media([attachment], caption: "hi"),
            date: Date(timeIntervalSince1970: 10), unreadSeq: 1, eventSequence: 3,
            repliedTo: MessageID(value: 7)
        )
        let bare = ConversationMessage(
            id: MessageID(value: 2), senderID: selfID,
            content: .media([MediaAttachment(blobID: BlobID(data: Data([1])), width: 1, height: 2, blurhash: nil)], caption: nil),
            date: Date(timeIntervalSince1970: 20), unreadSeq: 2, eventSequence: 4
        )

        try database.upsertConversationMessages([captioned, bare], conversationID: id)

        #expect(try database.getConversationMessages(conversationID: id) == [captioned, bare])
    }

    @Test("A decrypted photo reloads with what it needs to decrypt its blob again")
    func sealedMediaRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let attachment = MediaAttachment(
            blobID: BlobID(data: Data(repeating: 9, count: 16)), width: 300, height: 400, blurhash: "LEHV6nWB2yk8",
            sealed: SealedBlob(senderID: otherID, plaintextSize: 4321)
        )
        let message = ConversationMessage(
            id: MessageID(value: 1), senderID: otherID,
            content: .media([attachment], caption: "secret"),
            date: Date(timeIntervalSince1970: 10), unreadSeq: 1, eventSequence: 3,
            sealed: ConversationMessage.Sealed(scheme: 1, nonce: Data([1]), ciphertext: Data([2]))
        )

        try database.upsertConversationMessages([message], conversationID: id)

        #expect(try database.getConversationMessages(conversationID: id) == [message])
    }

    @Test("A text message reloads with the link preview its sender built, image included")
    func linkPreviewRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let preview = MessageLinkPreview(
            url: "https://example.com/a", title: "Example", description: nil,
            image: MediaAttachment(
                blobID: BlobID(data: Data(repeating: 9, count: 16)), width: 300, height: 400, blurhash: nil,
                sealed: SealedBlob(senderID: otherID, plaintextSize: 4321)
            )
        )
        let message = ConversationMessage(
            id: MessageID(value: 1), senderID: otherID,
            content: .text("see https://example.com/a"),
            date: Date(timeIntervalSince1970: 10), unreadSeq: 1, eventSequence: 3,
            linkPreview: preview
        )

        try database.upsertConversationMessages([message], conversationID: id)

        #expect(try database.getConversationMessages(conversationID: id).first?.linkPreview == preview)
    }

    @Test("A redacted media message reloads still redacted, so its bytes stay unfetched after a relaunch")
    func redactedMediaRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let message = ConversationMessage(
            id: MessageID(value: 1), senderID: otherID,
            content: .media([MediaAttachment(blobID: BlobID(data: Data([9])), width: 300, height: 400, blurhash: "LEHV6nWB2yk8")], caption: nil),
            date: Date(timeIntervalSince1970: 10), unreadSeq: 1, eventSequence: 3,
            redacted: true
        )

        try database.upsertConversationMessages([message], conversationID: id)

        let loaded = try #require(try database.getConversationMessages(conversationID: id).first)
        #expect(loaded == message)
        #expect(loaded.redacted)
    }

    @Test("A photo's derived renditions reload with it, so a relaunch keeps loading the smaller copy")
    func mediaRenditionsRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let renditions = [
            MediaRendition(role: .display, blobID: BlobID(data: Data([10])), width: 1080, height: 1440),
            MediaRendition(role: .thumbnail, blobID: BlobID(data: Data([11])), width: 120, height: 160),
        ]
        let message = ConversationMessage(
            id: MessageID(value: 1), senderID: otherID,
            content: .media([MediaAttachment(blobID: BlobID(data: Data([9])), width: 3024, height: 4032, blurhash: nil, renditions: renditions)], caption: nil),
            date: Date(timeIntervalSince1970: 10), unreadSeq: 1, eventSequence: 3
        )

        try database.upsertConversationMessages([message], conversationID: id)

        let loaded = try #require(try database.getConversationMessages(conversationID: id).first)
        #expect(loaded == message)
        guard case .media(let attachments, _) = loaded.content else {
            Issue.record("expected media, got \(loaded.content)")
            return
        }
        #expect(attachments.first?.renditions == renditions)
    }

    @Test("the catch-up cursor round-trips and survives a feed replace")
    func catchupCursorRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        try database.upsertConversation(conversation(byte: 1))
        try database.updateCatchupCursor(42, for: id)
        #expect(try database.getCatchupCursors()[id] == 42)

        // A feed replace deletes+reinserts every conversation row but must preserve the cursor.
        try database.replaceConversationFeed([conversation(byte: 1)], type: .contactDm)
        #expect(try database.getCatchupCursors()[id] == 42)
    }

    @Test("a stale re-delivery does not clobber a newer persisted version (DB last-writer-wins)")
    func writeMessageIsLastWriterWins() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let tombstone = ConversationMessage(id: MessageID(value: 1), senderID: otherID, content: .deleted(.init(deletedBy: nil, deletedAt: Date(timeIntervalSince1970: 20))), date: Date(timeIntervalSince1970: 20), unreadSeq: 1, eventSequence: 10)
        let staleOriginal = ConversationMessage(id: MessageID(value: 1), senderID: otherID, content: .text("original"), date: Date(timeIntervalSince1970: 10), unreadSeq: 1, eventSequence: 5)

        try database.upsertConversationMessages([tombstone], conversationID: id)
        try database.upsertConversationMessages([staleOriginal], conversationID: id) // older version → ignored

        let loaded = try database.getConversationMessages(conversationID: id)
        #expect(loaded.count == 1)
        #expect(loaded.first?.isDeleted == true)   // tombstone survives the stale re-delivery
        #expect(loaded.first?.eventSequence == 10)

        // A genuinely newer version still wins.
        let newer = ConversationMessage(id: MessageID(value: 1), senderID: otherID, content: .text("edited"), date: Date(timeIntervalSince1970: 30), unreadSeq: 1, eventSequence: 12)
        try database.upsertConversationMessages([newer], conversationID: id)
        #expect(try database.getConversationMessages(conversationID: id).first?.content == .text("edited"))
    }

    // MARK: - Batched writes -

    private func versioned(_ id: UInt64, _ text: String, sequence: UInt64) -> ConversationMessage {
        ConversationMessage(id: MessageID(value: id), senderID: otherID, content: .text(text),
            date: Date(timeIntervalSince1970: TimeInterval(id)), unreadSeq: id, eventSequence: sequence)
    }

    @Test("one batch keeps stored rows newer than the copy, replaces older ones, and inserts new ids")
    func batchMergesEachRowOnItsOwnVersion() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        try database.upsertConversationMessages([
            versioned(1, "stored-newer", sequence: 10),
            versioned(2, "stored-older", sequence: 3),
        ], conversationID: id)

        try database.upsertConversationMessages([
            versioned(1, "stale-redelivery", sequence: 5),
            versioned(2, "edited", sequence: 8),
            versioned(3, "new", sequence: 9),
        ], conversationID: id)

        let loaded = try database.getConversationMessages(conversationID: id)
        #expect(loaded == [
            versioned(1, "stored-newer", sequence: 10),
            versioned(2, "edited", sequence: 8),
            versioned(3, "new", sequence: 9),
        ])
    }

    @Test("a stale copy later in the same batch does not overwrite the newer copy written before it")
    func batchDuplicateIdsAreLastWriterWins() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)

        try database.upsertConversationMessages([
            versioned(1, "newer", sequence: 7),
            versioned(1, "stale", sequence: 4),
            versioned(2, "first", sequence: 2),
            versioned(2, "second", sequence: 6),
        ], conversationID: id)

        let loaded = try database.getConversationMessages(conversationID: id)
        #expect(loaded == [versioned(1, "newer", sequence: 7), versioned(2, "second", sequence: 6)])
    }

    @Test("a batch larger than one stored-row read still merges every row against its stored version")
    func batchPastReadChunkMergesEveryRow() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let ids = Array(UInt64(1)...1_200)
        try database.upsertConversationMessages(ids.map { versioned($0, "stored", sequence: 10) }, conversationID: id)

        // Odd ids arrive stale, even ids arrive newer.
        try database.upsertConversationMessages(ids.map {
            $0.isMultiple(of: 2) ? versioned($0, "newer", sequence: 11) : versioned($0, "stale", sequence: 9)
        }, conversationID: id)

        let loaded = try database.getConversationMessages(conversationID: id)
        #expect(loaded.count == ids.count)
        #expect(loaded == ids.map {
            $0.isMultiple(of: 2) ? versioned($0, "newer", sequence: 11) : versioned($0, "stored", sequence: 10)
        })
    }

    @Test("the feed preview skips a deleted newest message and shows the newest visible one")
    func latestMessageSkipsTombstone() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertConversation(conversation(byte: 1))
        let visible = ConversationMessage(id: MessageID(value: 1), senderID: otherID, content: .text("hello"), date: Date(timeIntervalSince1970: 10), unreadSeq: 1, eventSequence: 1)
        let deletedNewest = ConversationMessage(id: MessageID(value: 2), senderID: otherID, content: .deleted(.init(deletedBy: nil, deletedAt: Date(timeIntervalSince1970: 20))), date: Date(timeIntervalSince1970: 20), unreadSeq: 2, eventSequence: 5)
        try database.upsertConversationMessages([visible, deletedNewest], conversationID: ConversationID.test(1))

        let loaded = try #require(try database.getConversations().first)
        #expect(loaded.lastMessage?.content == .text("hello")) // preview shows the visible message, not the tombstone
    }

    // MARK: - Conversations -

    @Test("A conversation round-trips with members, phone numbers, read pointers, and the newest message as preview")
    func conversationRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let members = [
            ConversationMember(userID: selfID, displayName: "Self", readPointer: MessageID(value: 1)),
            ConversationMember(userID: otherID, displayName: "Them", phoneE164: "+14155550100", readPointer: nil),
        ]
        let preview = textMessage(id: 2, at: 60)
        let stored = conversation(byte: 1, members: members, lastMessage: preview)

        try database.upsertConversation(stored)
        try database.upsertConversationMessages([textMessage(id: 1, at: 30)], conversationID: stored.id)

        let loaded = try #require(try database.getConversations().first)
        #expect(loaded.id == stored.id)
        #expect(loaded.members == members)
        #expect(loaded.lastActivity == stored.lastActivity)
        #expect(loaded.lastMessage == preview)
    }

    @Test("A READ pointer's unreadSeq round-trips with it, zero and unset kept apart")
    func readPointerUnreadSeqRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let members = [
            ConversationMember(userID: selfID, displayName: "Self", readPointer: MessageID(value: 4), readPointerUnreadSeq: 0),
            ConversationMember(userID: otherID, displayName: "Them", readPointer: MessageID(value: 3)),
        ]
        try database.upsertConversation(conversation(byte: 1, members: members))

        let loaded = try #require(try database.getConversations().first)
        #expect(loaded.members == members)
    }

    @Test("A store at chat version 1 gains the unreadSeq column on open, and its pointers read back unset")
    func readPointerUnreadSeqColumnIsAddedByChatStep() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let member = ConversationMember(userID: selfID, displayName: "Self", readPointer: MessageID(value: 4), readPointerUnreadSeq: 2)
        try database.upsertConversation(conversation(byte: 1, members: [member]))
        do {
            let raw = try Connection(url.path)
            try raw.run("ALTER TABLE conversation_member DROP COLUMN readPointerUnreadSeq")
            try raw.run("UPDATE store_version SET version = 1, compatible = 1 WHERE unit = ?", StoreUnit.chat.rawValue)
        }

        let reopened = try Database(url: url)
        let loaded = try #require(try reopened.getConversations().first?.members.first)
        #expect(loaded.readPointer == MessageID(value: 4))
        #expect(loaded.readPointerUnreadSeq == nil)

        try reopened.upsertConversation(conversation(byte: 1, members: [member]))
        #expect(try reopened.getConversations().first?.members.first?.readPointerUnreadSeq == 2)
    }

    @Test("A group's creator and use_e2ee round-trip; a DM's nil creator round-trips as nil")
    func creatorAndUseE2EeRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        var group = conversation(byte: 1)
        group.creator = otherID
        group.useE2Ee = true
        try database.upsertConversation(group)

        let loadedGroup = try #require(try database.getConversations().first)
        #expect(loadedGroup.creator == otherID)
        #expect(loadedGroup.useE2Ee == true)
    }

    @Test("A conversation with no stored creator/use_e2ee round-trips as nil/false")
    func creatorAndUseE2EeDefaultRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertConversation(conversation(byte: 1))

        let loaded = try #require(try database.getConversations().first)
        #expect(loaded.creator == nil)
        #expect(loaded.useE2Ee == false)
    }

    @Test("Mute state round-trips as its expiry and version, not as a boolean")
    func viewerStateRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let expiry = Date(timeIntervalSince1970: 1_700_000_000)
        var stored = conversation(byte: 1)
        stored.viewerState = ConversationViewerState(mute: .until(expiry), version: 7)

        try database.upsertConversation(stored)

        let loaded = try #require(try database.getConversations().first)
        // The version comes back with it, so a cold-start reload can't beat a fresher stream update.
        #expect(loaded.viewerState == stored.viewerState)
        // And the expiry, not a muted flag: the mute lapses on its own after a cold start.
        #expect(loaded.isMuted(at: expiry.addingTimeInterval(-1)))
        #expect(loaded.isMuted(at: expiry) == false)
    }

    @Test("canInvite round-trips, so a host's invite entry points survive a cold start")
    func viewerStateCanInviteRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        var stored = conversation(byte: 1)
        stored.viewerState = ConversationViewerState(canInvite: true)

        try database.upsertConversation(stored)

        let loaded = try #require(try database.getConversations().first)
        #expect(loaded.viewerState?.canInvite == true)
    }

    @Test("canPin round-trips, so a pinner's pin controls survive a cold start")
    func viewerStateCanPinRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        var stored = conversation(byte: 1)
        stored.viewerState = ConversationViewerState(canPin: true)

        try database.upsertConversation(stored)

        let loaded = try #require(try database.getConversations().first)
        #expect(loaded.viewerState?.canPin == true)
    }

    @Test("A conversation with no viewer state round-trips as none")
    func viewerStateAbsentRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertConversation(conversation(byte: 1))

        let loaded = try #require(try database.getConversations().first)
        #expect(loaded.viewerState == nil)
    }

    @Test("A conversation with no stored messages loads a nil preview")
    func conversationWithoutMessages() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertConversation(conversation(byte: 1))

        let loaded = try #require(try database.getConversations().first)
        #expect(loaded.lastMessage == nil)
    }

    @Test("Re-upserting a conversation replaces its members wholesale")
    func memberReplacement() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        try database.upsertConversation(conversation(byte: 1, members: [
            ConversationMember(userID: selfID, displayName: "Self", readPointer: nil),
            ConversationMember(userID: otherID, displayName: "Them", readPointer: nil),
        ]))

        let advanced = [
            ConversationMember(userID: selfID, displayName: "Self", readPointer: MessageID(value: 9)),
            ConversationMember(userID: otherID, displayName: "Renamed", readPointer: nil),
        ]
        try database.upsertConversation(conversation(byte: 1, members: advanced))

        let loaded = try #require(try database.getConversations().first)
        #expect(loaded.id == id)
        #expect(loaded.members == advanced)
    }

    @Test("The feed loads most-recent activity first")
    func feedOrdering() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertConversation(conversation(byte: 1, lastActivity: Date(timeIntervalSince1970: 100)))
        try database.upsertConversation(conversation(byte: 2, lastActivity: Date(timeIntervalSince1970: 200)))

        #expect(try database.getConversations().map(\.id) == [ConversationID.test(2), ConversationID.test(1)])
    }

    // MARK: - Lookup by id -

    @Test("Looking up a stored conversation by id returns what the feed read returns for it, and nil for one not stored")
    func conversationWithID_matchesFeedRead() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let members = { (byte: UInt8) in [
            ConversationMember(userID: selfID, displayName: "Self-\(byte)", readPointer: MessageID(value: 1), readPointerUnreadSeq: 1),
            ConversationMember(userID: otherID, displayName: "Them-\(byte)", phoneE164: "+14155550100", readPointer: nil),
        ] }
        let dm = conversation(byte: 1, members: members(1), lastActivity: Date(timeIntervalSince1970: 100))
        let group = Conversation(
            id: ConversationID.test(2),
            members: members(2),
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 200),
            type: .group,
            title: "Group",
            viewerState: ConversationViewerState(mute: .until(Date(timeIntervalSince1970: 1_700_000_000)), version: 3),
            creator: otherID,
            useE2Ee: true,
            pinSummary: ConversationPinSummary(latest: pin(5), count: 1, version: 2)
        )
        try database.upsertConversation(dm)
        try database.upsertConversation(group)
        try database.upsertConversation(conversation(byte: 3, members: members(3)))
        // Re-writing the DM moves its member rows after the others', and its newest message is newer
        // than its row's stored activity.
        try database.upsertConversation(dm)
        try database.upsertConversationMessages([textMessage(id: 1, at: 30), textMessage(id: 2, at: 500)], conversationID: dm.id)
        try database.upsertConversationMessages([textMessage(id: 1, at: 150)], conversationID: group.id)

        let feed = try database.getConversations()
        #expect(feed.count == 3)
        for stored in feed {
            #expect(try database.conversation(withID: stored.id) == stored)
        }
        #expect(try database.conversation(withID: ConversationID.test(9)) == nil)
    }

    @Test("Looking up one conversation runs the same reads however many conversations are stored")
    func conversationWithID_readsDoNotGrowWithFeed() throws {
        func lookupStatements(storing count: UInt8) throws -> [String] {
            let (database, url) = try Database.makeTemp()
            defer { Database.removeTemp(at: url) }
            for byte in 1...count {
                try database.upsertConversation(conversation(byte: byte, members: [
                    ConversationMember(userID: otherID, displayName: "Them-\(byte)", readPointer: nil),
                ]))
                try database.upsertConversationMessages([textMessage(id: UInt64(byte))], conversationID: ConversationID.test(byte))
            }
            let statements = OSAllocatedUnfairLock(initialState: [String]())
            try database.reader.trace { sql in statements.withLock { $0.append(sql) } }
            defer { try? database.reader.trace(nil) }

            _ = try database.conversation(withID: ConversationID.test(1))
            return statements.withLock { $0 }
        }

        let one = try lookupStatements(storing: 1)
        let many = try lookupStatements(storing: 5)
        #expect(many.count == one.count, "\(many)")
    }

    // MARK: - Feed replace -

    @Test("Replacing the feed drops absent conversations and prunes their messages")
    func feedReplacePrunes() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertConversation(conversation(byte: 1))
        try database.upsertConversation(conversation(byte: 2))
        try database.upsertConversationMessages([textMessage(id: 1)], conversationID: ConversationID.test(1))
        try database.upsertConversationMessages([textMessage(id: 2)], conversationID: ConversationID.test(2))

        try database.replaceConversationFeed([conversation(byte: 1)], type: .contactDm)

        #expect(try database.getConversations().map(\.id) == [ConversationID.test(1)])
        #expect(try database.getConversationMessages(conversationID: ConversationID.test(1)).map(\.id.value) == [1])
        // Messages survive a feed replace: a stale feed snapshot (fetched before a brand-new chat's
        // first message landed) must not wipe the transcript's source of truth.
        #expect(try database.getConversationMessages(conversationID: ConversationID.test(2)).map(\.id.value) == [2])
    }

    @Test("Replacing with an empty feed clears the feed but retains messages")
    func emptyFeedReplaceClears() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertConversation(conversation(byte: 1))
        try database.upsertConversationMessages([textMessage(id: 1)], conversationID: ConversationID.test(1))

        try database.replaceConversationFeed([], type: .contactDm)

        #expect(try database.getConversations().isEmpty)
        #expect(try database.getConversationMessages(conversationID: ConversationID.test(1)).map(\.id.value) == [1])
    }

    @Test("persistMessages never regresses the persisted cursor")
    func persistMessagesCursorIsMonotonic() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        try database.upsertConversation(conversation(byte: 1))
        // A live event persisted cursor=50; an interleaved catch-up batch then lands checkpoint=30.
        try database.persistMessages([textMessage(id: 5)], cursor: 50, conversationID: id)
        try database.persistMessages([textMessage(id: 6)], cursor: 30, conversationID: id)
        #expect(try database.catchupCursor(conversationID: id) == 50)   // regression ignored
        try database.persistMessages([textMessage(id: 7)], cursor: 60, conversationID: id)
        #expect(try database.catchupCursor(conversationID: id) == 60)   // forward still advances
    }

    @Test("newestMessage includes tombstones so a delete doesn't regress the buzz anchor")
    func newestMessageIncludesTombstones() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        try database.upsertConversationMessages([textMessage(id: 1), textMessage(id: 2)], conversationID: id)
        // The newest message is deleted in place (same id, higher event sequence).
        let tombstone = ConversationMessage(id: MessageID(value: 2), senderID: otherID,
            content: .deleted(.init(deletedBy: nil, deletedAt: Date(timeIntervalSince1970: 0))),
            date: Date(timeIntervalSince1970: 0), unreadSeq: 2, eventSequence: 5)
        try database.upsertConversationMessages([tombstone], conversationID: id)

        #expect(try database.newestMessage(conversationID: id)?.id.value == 2)          // the tombstone itself
        #expect(try database.newestMessage(conversationID: id)?.isDeleted == true)
        #expect(try database.latestMessage(conversationID: id)?.id.value == 1)          // preview falls back
    }

    @Test("deleteMessages drops a conversation's rows (the stale-epoch reset)")
    func deleteMessagesDropsRows() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertConversationMessages([textMessage(id: 1)], conversationID: ConversationID.test(1))
        try database.upsertConversationMessages([textMessage(id: 2)], conversationID: ConversationID.test(2))

        try database.deleteMessages(conversationID: ConversationID.test(1))

        #expect(try database.getConversationMessages(conversationID: ConversationID.test(1)).isEmpty)
        #expect(try database.getConversationMessages(conversationID: ConversationID.test(2)).map(\.id.value) == [2])
    }

    // MARK: - Typed feed

    @Test("Round-trip preserves the conversation type and member profile picture")
    func roundTripPreservesTypeAndMemberPicture() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let picture = ProfilePicture(
            blobID: BlobID(data: Data(repeating: 0x0A, count: 16)),
            thumbnailBlobID: BlobID(data: Data(repeating: 0x0B, count: 16))
        )
        let tip = Conversation(
            id: ConversationID.test(1),
            members: [ConversationMember(userID: otherID, displayName: "Fred", profilePicture: picture)],
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 100),
            type: .tipDm
        )

        try database.upsertConversation(tip)
        let restored = try #require(try database.getConversations().first)

        #expect(restored.type == .tipDm)
        #expect(restored.members.first?.profilePicture == picture)
    }

    @Test("Cover picture round-trips, survives a write without one, and is replaced by a new one")
    func coverPictureRoundTripAndCoalesce() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        func cover(_ byte: UInt8) -> ProfilePicture {
            ProfilePicture(
                blobID: BlobID(data: Data(repeating: byte, count: 16)),
                thumbnailBlobID: BlobID(data: Data(repeating: byte &+ 1, count: 16)),
                thumbnailBlurhash: "LEHV6nWB2yk8"
            )
        }
        func group(cover: ProfilePicture?) -> Conversation {
            Conversation(
                id: ConversationID.test(7),
                members: [],
                lastMessage: nil,
                lastActivity: Date(timeIntervalSince1970: 100),
                type: .group,
                coverPicture: cover
            )
        }

        try database.upsertConversation(group(cover: nil))
        #expect(try database.getConversations().first?.coverPicture == nil)

        try database.upsertConversation(group(cover: cover(0x10)))
        #expect(try database.getConversations().first?.coverPicture == cover(0x10))

        // A feed copy omits the cover: the stored one stays.
        try database.upsertConversation(group(cover: nil))
        #expect(try database.getConversations().first?.coverPicture == cover(0x10))

        // A copy that carries one replaces it.
        try database.upsertConversation(group(cover: cover(0x20)))
        #expect(try database.getConversations().first?.coverPicture == cover(0x20))
    }

    // MARK: - Pin summary -

    private func pin(_ id: UInt64) -> ConversationPin {
        ConversationPin(.with {
            $0.messageID = .with { $0.value = id }
            $0.pinnedAt = .init(date: Date(timeIntervalSince1970: 700))
            $0.message = .with {
                $0.messageID = .with { $0.value = id }
                $0.ts = .init(date: Date(timeIntervalSince1970: 600))
                $0.content = [.with { $0.text = .with { $0.text = "pin-\(id)" } }]
            }
        })
    }

    private func pinned(_ summary: ConversationPinSummary?) -> Conversation {
        Conversation(
            id: ConversationID.test(9),
            members: [],
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 100),
            type: .group,
            pinSummary: summary
        )
    }

    private func storedPins(_ database: Database) throws -> ConversationPinSummary? {
        try database.getConversations().first?.pinSummary
    }

    @Test("A row that never held pins loads without a summary")
    func pinSummaryAbsentByDefault() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertConversation(pinned(nil))
        #expect(try storedPins(database) == nil)
    }

    @Test("The pin summary, with the latest pin's message, survives a cold load")
    func pinSummaryRoundTrip() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let summary = ConversationPinSummary(latest: pin(5), count: 2, version: 4)
        try database.upsertConversation(pinned(summary))

        let loaded = try #require(try storedPins(database))
        #expect(loaded == summary)
        #expect(loaded.latest?.message?.content == .text("pin-5"))
    }

    @Test("A write with no summary, or an older one, keeps the stored pins; equal or newer replaces")
    func pinSummaryWriteRules() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let v3 = ConversationPinSummary(latest: pin(3), count: 3, version: 3)
        try database.upsertConversation(pinned(v3))

        try database.upsertConversation(pinned(nil))
        #expect(try storedPins(database) == v3)

        try database.upsertConversation(pinned(ConversationPinSummary(latest: pin(2), count: 2, version: 2)))
        #expect(try storedPins(database) == v3)

        let equal = ConversationPinSummary(latest: pin(4), count: 4, version: 3)
        try database.upsertConversation(pinned(equal))
        #expect(try storedPins(database) == equal)

        let newer = ConversationPinSummary(latest: nil, count: 0, version: 4)
        try database.upsertConversation(pinned(newer))
        #expect(try storedPins(database) == newer)
    }

    @Test("A feed replace without a summary keeps the stored pins")
    func pinSummarySurvivesFeedReplace() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let v3 = ConversationPinSummary(latest: pin(3), count: 1, version: 3)
        try database.upsertConversation(pinned(v3))
        try database.replaceGroupFeed([pinned(nil)], departed: [])
        #expect(try storedPins(database) == v3)
    }

    @Test("PinsChanged applies only when strictly newer than the stored version")
    func applyPinSummaryStrictlyNewer() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(9)
        let v3 = ConversationPinSummary(latest: pin(3), count: 1, version: 3)
        try database.upsertConversation(pinned(v3))

        try database.applyPinSummary(ConversationPinSummary(latest: pin(2), count: 5, version: 2), for: id)
        #expect(try storedPins(database) == v3)

        try database.applyPinSummary(ConversationPinSummary(latest: pin(8), count: 5, version: 3), for: id)
        #expect(try storedPins(database) == v3)

        let v4 = ConversationPinSummary(latest: pin(4), count: 2, version: 4)
        try database.applyPinSummary(v4, for: id)
        #expect(try storedPins(database) == v4)
    }

    @Test("PinsChanged for a conversation that is not stored writes nothing")
    func applyPinSummaryUnknownConversation() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.applyPinSummary(ConversationPinSummary(latest: nil, count: 1, version: 1), for: ConversationID.test(9))
        #expect(try database.getConversations().isEmpty)
    }

    @Test("A typed feed replace keeps the other type's conversations and members")
    func typedFeedReplaceKeepsOtherType() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let contact = conversation(byte: 1, members: [ConversationMember(userID: otherID, displayName: "Anna")])
        let tip = Conversation(
            id: ConversationID.test(2),
            members: [ConversationMember(userID: otherID, displayName: "Fred")],
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 200),
            type: .tipDm
        )
        try database.upsertConversation(contact)
        try database.upsertConversation(tip)

        // A fresh contact feed that drops the old contact chat must not touch the tip chat.
        let newContact = conversation(byte: 3)
        try database.replaceConversationFeed([newContact], type: .contactDm)

        let remaining = try database.getConversations()
        #expect(remaining.map(\.id) == [tip.id, newContact.id])
        #expect(remaining.first?.members.map(\.displayName) == ["Fred"])
    }

    @Test("A member's handle round-trips, and an unclaimed member stays nil")
    func roundTripPreservesMemberUsername() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let claimed = UUID()
        let unclaimed = UUID()
        let tip = Conversation(
            id: ConversationID.test(1),
            members: [
                ConversationMember(userID: claimed, displayName: "Fred", username: Username("fred_wilson")),
                ConversationMember(userID: unclaimed, displayName: "Anna"),
            ],
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 100),
            type: .tipDm
        )

        try database.upsertConversation(tip)
        let restored = try #require(try database.getConversations().first)

        #expect(restored.members.first(where: { $0.userID == claimed })?.username == Username("fred_wilson"))
        #expect(restored.members.first(where: { $0.userID == unclaimed })?.username == nil)
    }

    @Test("The crossed window is the half-open interval (after, through]")
    func crossedWindowIsHalfOpen() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)

        try database.upsertConversationMessages(
            [textMessage(id: 1, at: 10), textMessage(id: 2, at: 20), textMessage(id: 3, at: 30), textMessage(id: 4, at: 40)],
            conversationID: id
        )

        let crossed = try database.messages(conversationID: id, after: MessageID(value: 2), through: MessageID(value: 3))
        #expect(crossed.map(\.id.value) == [3])
    }

    @Test("A nil lower bound means the whole history up to the pointer")
    func crossedWindowWithNoLowerBound() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)

        try database.upsertConversationMessages(
            [textMessage(id: 1, at: 10), textMessage(id: 2, at: 20), textMessage(id: 3, at: 30)],
            conversationID: id
        )

        let crossed = try database.messages(conversationID: id, after: nil, through: MessageID(value: 2))
        #expect(crossed.map(\.id.value) == [1, 2])
    }

    // MARK: - Deletion detail and edit stamps

    @Test("A tombstone round-trips its deleter and timestamp")
    func tombstoneRoundTrips() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }

        let conversationID = ConversationID(data: Data(repeating: 7, count: 32))
        let deleter = UUID()
        let deletedAt = Date(timeIntervalSince1970: 1_700_000_000)
        let message = ConversationMessage(
            id: MessageID(value: 4), senderID: deleter,
            content: .deleted(.init(deletedBy: deleter, deletedAt: deletedAt)),
            date: Date(timeIntervalSince1970: 1_699_999_000), unreadSeq: 1, eventSequence: 5
        )

        try database.upsertConversationMessages([message], conversationID: conversationID)

        let stored = try #require(try database.message(id: MessageID(value: 4), conversationID: conversationID))
        guard case .deleted(let deletion) = stored.content else {
            Issue.record("expected a deleted message")
            return
        }
        #expect(deletion.deletedBy == deleter)
        #expect(deletion.deletedAt == deletedAt)
    }

    @Test("An edit timestamp round-trips, and its absence stays absent")
    func editTimestampRoundTrips() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }

        let conversationID = ConversationID(data: Data(repeating: 8, count: 32))
        let editedAt = Date(timeIntervalSince1970: 1_700_000_500)
        let edited = ConversationMessage(
            id: MessageID(value: 1), senderID: UUID(), content: .text("after"),
            date: Date(timeIntervalSince1970: 1_700_000_000), unreadSeq: 1,
            eventSequence: 2, lastEditedTs: editedAt
        )
        let untouched = ConversationMessage(
            id: MessageID(value: 2), senderID: UUID(), content: .text("hi"),
            date: Date(timeIntervalSince1970: 1_700_000_100), unreadSeq: 2, eventSequence: 1
        )

        try database.upsertConversationMessages([edited, untouched], conversationID: conversationID)

        let storedEdited = try #require(try database.message(id: MessageID(value: 1), conversationID: conversationID))
        let storedUntouched = try #require(try database.message(id: MessageID(value: 2), conversationID: conversationID))
        #expect(storedEdited.lastEditedTs == editedAt)
        #expect(storedUntouched.lastEditedTs == nil)
    }

    @Test("Looking up a message that isn't stored returns nil")
    func missingMessageReturnsNil() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }

        let conversationID = ConversationID(data: Data(repeating: 9, count: 32))
        #expect(try database.message(id: MessageID(value: 99), conversationID: conversationID) == nil)
    }

    @Test("A reply round-trips its replied-to id through the database")
    func replyMessage_roundTripsRepliedTo() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let conversationID = ConversationID.test(1)
        let original = ConversationMessage(
            id: MessageID(value: 1), senderID: nil, content: .text("original"),
            date: Date(timeIntervalSince1970: 0), unreadSeq: 0
        )
        let reply = ConversationMessage(
            id: MessageID(value: 2), senderID: nil, content: .text("replying"),
            date: Date(timeIntervalSince1970: 1), unreadSeq: 1,
            repliedTo: MessageID(value: 1)
        )
        try database.upsertConversationMessages([original, reply], conversationID: conversationID)

        let stored = try database.getConversationMessages(conversationID: conversationID)
        #expect(stored.first { $0.id == MessageID(value: 1) }?.repliedTo == nil)
        #expect(stored.first { $0.id == MessageID(value: 2) }?.repliedTo == MessageID(value: 1))
    }

    // MARK: - Reactions

    private func reactions(_ entries: [ReactionState.SummaryEntry]) -> ReactionState {
        var state = ReactionState()
        state.applySummary(entries)
        return state
    }

    private func entry(_ emoji: String, count: UInt64, selfReacted: Bool = false, version: UInt64) -> ReactionState.SummaryEntry {
        ReactionState.SummaryEntry(emoji: emoji, count: count, selfReacted: selfReacted, version: version, selfReactedAt: selfReacted ? Date(timeIntervalSince1970: 7) : nil)
    }

    private func message(eventSequence: UInt64, reactions: ReactionState?) -> ConversationMessage {
        ConversationMessage(id: MessageID(value: 1), senderID: otherID, content: .text("hi"),
            date: Date(timeIntervalSince1970: 0), unreadSeq: 1, eventSequence: eventSequence, reactionState: reactions)
    }

    @Test("Reaction state round-trips through the cache")
    func reactionStateRoundTrips() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let state = reactions([entry("👍", count: 2, selfReacted: true, version: 4), entry("🔥", count: 1, version: 2)])
        try database.upsertConversationMessages([message(eventSequence: 1, reactions: state)], conversationID: ConversationID.test(1))

        let loaded = try database.getConversationMessages(conversationID: ConversationID.test(1)).first
        #expect(loaded?.reactionState == state)
        #expect(loaded?.reactionState?.pills.map(\.emoji) == ["👍", "🔥"])
    }

    @Test("A copy without a reaction summary keeps the stored reactions")
    func missingSummaryKeepsStoredReactions() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let state = reactions([entry("👍", count: 1, version: 3)])
        try database.upsertConversationMessages([message(eventSequence: 1, reactions: state)], conversationID: id)
        try database.upsertConversationMessages([message(eventSequence: 2, reactions: nil)], conversationID: id)

        #expect(try database.getConversationMessages(conversationID: id).first?.reactionState == state)
    }

    @Test("A stale message copy still merges its newer reactions")
    func staleCopyMergesReactions() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        try database.upsertConversationMessages([message(eventSequence: 5, reactions: reactions([entry("👍", count: 1, version: 3)]))], conversationID: id)
        try database.upsertConversationMessages([message(eventSequence: 4, reactions: reactions([entry("👍", count: 2, version: 4)]))], conversationID: id)

        let loaded = try database.getConversationMessages(conversationID: id).first
        #expect(loaded?.eventSequence == 5)
        #expect(loaded?.reactionState?.pills.first?.count == 2)
    }

    @Test("An older reaction summary does not roll back a newer stored emoji")
    func olderSummaryDoesNotRollBack() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        try database.upsertConversationMessages([message(eventSequence: 1, reactions: reactions([entry("👍", count: 3, version: 9)]))], conversationID: id)
        try database.upsertConversationMessages([message(eventSequence: 2, reactions: reactions([entry("👍", count: 1, version: 2)]))], conversationID: id)

        #expect(try database.getConversationMessages(conversationID: id).first?.reactionState?.pills.first?.count == 3)
    }

    @Test("updateReactions rewrites a stored message's reactions and skips an unknown one")
    func updateReactionsReadModifyWrite() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        try database.upsertConversationMessages([message(eventSequence: 1, reactions: nil)], conversationID: id)

        let updated = try database.updateReactions(messageID: MessageID(value: 1), conversationID: id) {
            $0.applyUpdate(emoji: "😂", actorIsSelf: false, added: true, count: 1, version: 1, reactedAt: nil)
        }
        #expect(updated?.pills.map(\.emoji) == ["😂"])
        #expect(try database.getConversationMessages(conversationID: id).first?.reactionState == updated)

        let missing = try database.updateReactions(messageID: MessageID(value: 99), conversationID: id) { _ in }
        #expect(missing == nil)
    }

    @Test("Batched reaction updates write every stored message and skip the rest")
    func updateReactionsBatch() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let id = ConversationID.test(1)
        let second = ConversationMessage(id: MessageID(value: 2), senderID: otherID, content: .text("there"),
            date: Date(timeIntervalSince1970: 1), unreadSeq: 2, eventSequence: 2)
        try database.upsertConversationMessages([message(eventSequence: 1, reactions: nil), second], conversationID: id)

        let updated = try database.updateReactions([
            MessageID(value: 1): { $0.applyUpdate(emoji: "😂", actorIsSelf: false, added: true, count: 1, version: 1, reactedAt: nil) },
            MessageID(value: 2): { $0.applyUpdate(emoji: "🔥", actorIsSelf: false, added: true, count: 1, version: 1, reactedAt: nil) },
            MessageID(value: 99): { _ in },
        ], conversationID: id)

        #expect(Set(updated.keys) == [MessageID(value: 1), MessageID(value: 2)])
        let stored = try database.getConversationMessages(conversationID: id)
        #expect(Dictionary(uniqueKeysWithValues: stored.map { ($0.id, $0.reactionState) }) == updated.mapValues { Optional($0) })
    }

    @Test("Replacing a conversation's members looks them up by index, not a table scan")
    func memberDeleteUsesIndex() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }

        let plan = try database.reader
            .prepare("EXPLAIN QUERY PLAN DELETE FROM \(ConversationMemberTable.name) WHERE conversationId = x''")
            .map { $0[3] as? String ?? "" }
            .joined(separator: "\n")

        #expect(plan.contains("USING INDEX"), "\(plan)")
    }
}
