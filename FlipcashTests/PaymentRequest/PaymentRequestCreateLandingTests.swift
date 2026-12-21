//
//  PaymentRequestCreateLandingTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import SharedCore
import FlipcashStore
import FlipcashCore
@testable import Flipcash

/// What the create sheet tells the chat about its ticket's landing, which decides when the one-time
/// notification ask may appear after a request is sent.
@Suite("Payment request create: the ticket landing and the notification ask", .serialized)
@MainActor
struct PaymentRequestCreateLandingTests {

    private let chat = ConversationID.test(1)
    private let requestID = PaymentRequestID(data: Data(repeating: 0x0E, count: 16))

    private final class Counter { var asks = 0 }

    private struct Rig {
        let model: PaymentRequestCreateViewModel
        let counter: Counter
        let failCreate: Box
    }
    private final class Box { var fails = false; var onCreate: (() -> Void)? }

    private func makeRig() throws -> Rig {
        let container = try SessionContainer.makeTest(holdings: [])
        container.ratesController.configureTestRates(balanceCurrency: .usd, rates: [Rate(fx: 1.0, currency: .usd)])
        let seal = ChatSeal(cipher: DefaultChatCipher.shared, groupKey: Data(repeating: 9, count: 32), conversationID: chat, selfUserID: UUID())
        let box = Box()
        let creator = container.session.userID
        let id = requestID
        let chatID = chat
        let store = PaymentRequests(
            getChatPage: { _, _, _ in [] },
            getRequest: { _ in throw ErrorGetPaymentRequest.unknown },
            openingSeal: { _ in seal },
            createCollection: { _, _, _, collection in
                box.onCreate?()
                if box.fails { throw ErrorCreatePaymentRequest.denied }
                return GroupPaymentRequest(
                    id: id,
                    creator: creator,
                    createdAt: .now,
                    status: .open,
                    closedAt: nil,
                    version: 1,
                    kind: .groupChat,
                    chatID: chatID,
                    split: nil,
                    collection: collection,
                    payerSummary: .init(payerCount: 0, paidCount: 0, nativeAmountDue: 0, nativeAmountPaid: 0)
                )
            }
        )
        let mock = MockConversations()
        let controller = ConversationController(
            fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
            contactNaming: MockDMContactNaming(),
            database: try Database.makeTemp().database,
            owner: .generate()!, selfUserID: UUID(),
            receiptSettleDelay: .zero
        )
        let counter = Counter()
        controller.messageAccepted = { counter.asks += 1 }
        let model = PaymentRequestCreateViewModel(
            ratesController: container.ratesController,
            conversationController: controller,
            requests: store,
            conversationID: chat,
            audience: .group
        )
        model.enteredAmount = "12"
        model.enteredTitle = "Dinner"
        return Rig(model: model, counter: counter, failCreate: box)
    }

    private func drain() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test("a send that awaits its landing asks once the landing settles, and only once")
    func asksAfterTheLanding() async throws {
        let rig = try makeRig()

        #expect(await rig.model.sendCollection(awaitsLanding: true) == .sent)
        await drain()
        #expect(rig.counter.asks == 0)

        rig.model.landingDidSettle()
        rig.model.landingDidSettle()
        await drain()
        #expect(rig.counter.asks == 1)
    }

    @Test("a send that doesn't await a landing asks on acceptance")
    func asksOnAcceptanceByDefault() async throws {
        let rig = try makeRig()

        #expect(await rig.model.sendCollection() == .sent)
        await drain()

        #expect(rig.counter.asks == 1)
    }

    @Test("a landing that settled before the request was created leaves nothing to wait for")
    func landingBeforeCreateAsksOnAcceptance() async throws {
        let rig = try makeRig()
        rig.failCreate.onCreate = { [model = rig.model] in model.landingDidSettle() }

        #expect(await rig.model.sendCollection(awaitsLanding: true) == .sent)
        await drain()

        #expect(rig.counter.asks == 1)
    }

    @Test("a retry after a failed create waits for its own landing, not the failed attempt's disarm")
    func retryAfterFailureWaitsAgain() async throws {
        let rig = try makeRig()
        rig.failCreate.fails = true
        let failed = await rig.model.sendCollection(awaitsLanding: true)
        #expect(failed != .sent)
        // The tray disarms its flight when the send fails, which reports a settle.
        rig.model.landingDidSettle()

        rig.failCreate.fails = false
        #expect(await rig.model.sendCollection(awaitsLanding: true) == .sent)
        await drain()
        #expect(rig.counter.asks == 0)

        rig.model.landingDidSettle()
        await drain()
        #expect(rig.counter.asks == 1)
    }
}
