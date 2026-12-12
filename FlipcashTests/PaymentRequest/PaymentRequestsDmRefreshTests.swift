//
//  PaymentRequestsDmRefreshTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
@testable import FlipcashCore
@testable import Flipcash

/// A DM request has no end time, so a chat's OPEN page never lists it: a tip DM's poll reads each
/// held OPEN DM request by id, or a payment or close made elsewhere would leave its card stale.
@MainActor
@Suite("Payment requests: a tip DM's poll rereads its open DM requests")
struct PaymentRequestsDmRefreshTests {

    private let chat = ConversationID.test(1)
    private let otherChat = ConversationID.test(2)
    private let creator = UUID()
    private let now = Date(timeIntervalSince1970: 1_800_000_000)

    private let openDm = PaymentRequestID(data: Data([1]))
    private let closedDm = PaymentRequestID(data: Data([2]))
    private let otherChatDm = PaymentRequestID(data: Data([3]))
    private let group = PaymentRequestID(data: Data([4]))

    /// Serves each request from `served`, or throws `failure`, counting reads per id.
    @MainActor
    private final class Server {
        var served: [PaymentRequestID: GroupPaymentRequest] = [:]
        var failure: ErrorGetPaymentRequest?
        var reads: [PaymentRequestID: Int] = [:]
    }

    private func dm(_ id: PaymentRequestID, in chatID: ConversationID, status: GroupPaymentRequest.Status = .open, version: UInt64 = 1, paid: Int = 0) -> GroupPaymentRequest {
        GroupPaymentRequest(
            id: id,
            creator: creator,
            createdAt: now.addingTimeInterval(-60),
            status: status,
            closedAt: status == .closed ? now : nil,
            version: version,
            kind: .dm,
            chatID: chatID,
            split: nil,
            collection: PaymentRequestCreateViewModel.collection(asking: FiatAmount(value: 1, currency: .usd)),
            payerSummary: .init(payerCount: 1, paidCount: paid, nativeAmountDue: 0, nativeAmountPaid: Double(paid))
        )
    }

    private func groupRequest() -> GroupPaymentRequest {
        GroupPaymentRequest(
            id: group,
            creator: creator,
            createdAt: now.addingTimeInterval(-60),
            status: .open,
            closedAt: nil,
            version: 1,
            kind: .groupChat,
            chatID: chat,
            split: nil,
            collection: PaymentRequestCreateViewModel.collection(asking: FiatAmount(value: 1, currency: .usd))
        )
    }

    private func store(_ server: Server) -> PaymentRequests {
        PaymentRequests(
            getChatPage: { _, _, _ in [] },
            getRequest: { id in
                server.reads[id, default: 0] += 1
                if let failure = server.failure { throw failure }
                guard let request = server.served[id] else { throw ErrorGetPaymentRequest.notFound }
                return (request, nil, nil)
            }
        )
    }

    @Test("A payment made elsewhere reaches the held open DM request on the next poll")
    func openDmRequestPicksUpPayment() async throws {
        let server = Server()
        let store = store(server)
        store.ingest([dm(openDm, in: chat)])
        server.served[openDm] = dm(openDm, in: chat, status: .completed, version: 2, paid: 1)

        await store.refreshDmRequests(chat)

        let refreshed = try #require(store.request(openDm))
        #expect(refreshed.status == .completed)
        #expect(refreshed.payerSummary?.paidCount == 1)
    }

    @Test("Only open DM requests in the polled chat are read: not ended ones, other chats', or group requests")
    func readsOnlyOpenDmRequestsInChat() async {
        let server = Server()
        let store = store(server)
        store.ingest([
            dm(openDm, in: chat),
            dm(closedDm, in: chat, status: .closed, version: 2),
            dm(otherChatDm, in: otherChat),
            groupRequest(),
        ])
        server.served[openDm] = dm(openDm, in: chat)

        await store.refreshDmRequests(chat)

        #expect(server.reads == [openDm: 1])
    }

    @Test("A failed reread keeps the held copy, and the next poll reads it again")
    func failedRereadKeepsHeldCopy() async throws {
        let server = Server()
        let store = store(server)
        let held = dm(openDm, in: chat)
        store.ingest([held])
        server.failure = .transportFailure

        await store.refreshDmRequests(chat)
        #expect(store.request(openDm) == held)

        server.failure = nil
        server.served[openDm] = dm(openDm, in: chat, status: .closed, version: 2)
        await store.refreshDmRequests(chat)
        #expect(server.reads[openDm] == 2)
        #expect(try #require(store.request(openDm)).status == .closed)
    }

    @Test("A DM card whose first read failed draws once its chat's next poll retries it")
    func failedFirstReadRetriesOnPoll() async throws {
        let server = Server()
        server.failure = .transportFailure
        let store = store(server)
        await store.fetchIfMissing(openDm, in: chat)
        #expect(store.request(openDm) == nil)
        #expect(store.isSettling(chat))

        server.failure = nil
        server.served[openDm] = dm(openDm, in: chat, status: .completed, version: 2, paid: 1)
        await store.refreshChat(chat)
        await store.refreshDmRequests(chat)

        #expect(try #require(store.request(openDm)).status == .completed)
        #expect(server.reads[openDm] == 2)
        #expect(!store.isSettling(chat))
    }
}
