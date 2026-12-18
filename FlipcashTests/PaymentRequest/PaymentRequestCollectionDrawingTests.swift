//
//  PaymentRequestCollectionDrawingTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// A collection draws as its card and taps through from its payment rows.
@MainActor
@Suite("Group payment requests: drawing a collection")
struct PaymentRequestCollectionDrawingTests {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let chat = ConversationID.test(1)
    private let creator = UUID()
    private let viewer = UUID()
    private let copy = PaymentRequestCopy(displayCurrency: .usd, rates: [:])

    private func request(id: UInt8, split: GroupPaymentRequest.Split?, collection: GroupPaymentRequest.Collection?, status: GroupPaymentRequest.Status = .open, paid: Double = 0) -> GroupPaymentRequest {
        GroupPaymentRequest(
            id: PaymentRequestID(data: Data([id])),
            creator: creator,
            createdAt: now.addingTimeInterval(-60),
            status: status,
            closedAt: nil,
            version: 1,
            chatID: chat,
            split: split,
            collection: collection,
            payerSummary: collection == nil ? nil : .init(payerCount: 0, paidCount: 0, nativeAmountDue: 0, nativeAmountPaid: paid)
        )
    }

    private func collection(status: GroupPaymentRequest.Status = .open, paid: Double = 0, amount: GroupPaymentRequest.Collection.PaymentAmount? = .fixed(.init(nativeAmount: 10))) -> GroupPaymentRequest {
        request(id: 1, split: nil, collection: .init(
            text: nil,
            currency: "usd",
            endsAt: nil,
            paymentAmount: amount
        ), status: status, paid: paid)
    }

    private var split: GroupPaymentRequest {
        request(id: 2, split: .init(
            text: .plaintext(title: "Dinner", description: ""),
            currency: "usd",
            endsAt: now.addingTimeInterval(86_400),
            shares: [.init(userID: creator, nativeAmount: 10, settlement: .creator), .init(userID: viewer, nativeAmount: 10)]
        ), collection: nil)
    }

    private func store(holding requests: [GroupPaymentRequest]) -> PaymentRequests {
        let store = PaymentRequests(getChatPage: { _, _, _ in [] }, getRequest: { _ in throw ErrorGetPaymentRequest.unknown })
        store.ingest(requests)
        return store
    }

    // MARK: - Drawing -

    @Test("An open collection's card reads its amount each and its total paid, with no bar or status, and carries the requester's ticket")
    func drawsOpenCard() {
        let collection = collection(paid: 30)
        let store = store(holding: [collection])

        #expect(store.cardState(for: collection.id, in: chat, sentBy: creator, copy: copy, now: now, viewer: creator) == .card(.init(
            title: "$10 each",
            progressLine: "$30 paid",
            fraction: nil,
            statusLine: "",
            isEnded: false,
            ticket: PaymentRequestTicket(
                audience: .group,
                headline: .amount("$10.00 each"),
                title: nil,
                from: "From you · anyone in the group",
                status: .group(paidCount: 0, paidPayers: []),
                action: .collected(total: "$30.00")
            )
        )))
    }

    @Test("A closed collection's card says Closed")
    func drawsClosedCard() {
        let collection = collection(status: .closed)
        let store = store(holding: [collection])

        guard case .card(let card) = store.cardState(for: collection.id, in: chat, sentBy: creator, copy: copy, now: now) else {
            Issue.record("expected a card"); return
        }
        #expect(card.title == "$10 each")
        #expect(card.progressLine == "$0 paid")
        #expect(card.statusLine == "Closed")
        #expect(card.fraction == nil)
    }

    @Test("A collection whose amount kind this build doesn't know is unsupported")
    func drawsUnknownAmount() {
        let collection = collection(amount: nil)
        let store = store(holding: [collection])

        #expect(store.cardState(for: collection.id, in: chat, sentBy: creator, copy: copy, now: now) == .unsupported)
    }

    @Test("A split still draws its split card")
    func drawsSplitCard() {
        let store = store(holding: [split])

        guard case .card(let card) = store.cardState(for: split.id, in: chat, sentBy: creator, copy: copy, now: now) else {
            Issue.record("expected the split to draw as a card"); return
        }
        #expect(card.title == "Dinner")
        #expect(card.fraction != nil)
        #expect(card.ticket == nil)
    }

    @Test("A split's Request details are still the split's: its title, its share rows and Mark as Paid")
    func drawsSplitDetails() throws {
        let store = store(holding: [split])

        let content = try #require(PaymentRequestDetailsContent.reading(
            split,
            in: store,
            viewer: creator,
            hasPaymentIntent: false,
            copy: copy,
            now: now,
            name: { _ in "Jordan" }
        ))
        #expect(content.title == "Dinner")
        #expect(content.emptyLine == nil)
        #expect(content.rows.first { $0.userID == viewer }?.action == .markPaid)
    }

    @Test("A collection's rows tap through with no title")
    func drawsTimelines() {
        let collection = collection()
        let store = store(holding: [collection, split])

        let timelines = store.timelines(in: chat)
        #expect(Set(timelines.keys) == [collection.id, split.id])
        #expect(timelines[collection.id]?.title == nil)
        #expect(timelines[split.id]?.title == "Dinner")
    }

    @Test("The chat list names a collection by its amount each, and never a split")
    func collectionSubject() {
        let collection = collection()
        #expect(store(holding: [collection, split]).collectionSubject(of: collection.id, copy: copy) == "$10 each")
        #expect(store(holding: [collection, split]).collectionSubject(of: split.id, copy: copy) == nil)
    }
}
