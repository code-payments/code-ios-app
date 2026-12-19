//
//  PaymentRequestCollectionCreateTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import SharedCore
import FlipcashCore
@testable import Flipcash

@Suite("Group payment requests: creating a collection", .serialized)
struct PaymentRequestCollectionCreateTests {

    @Test("Send Request asks for the keypad amount from each member, in its currency, with no text or deadline")
    func collectionAsksForTheEnteredAmount() {
        let collection = PaymentRequestCreateViewModel.collection(asking: FiatAmount(value: Decimal(string: "10.25")!, currency: .usd))

        #expect(collection.currency == "usd")
        #expect(collection.text == nil)
        #expect(collection.endsAt == nil)
        #expect(collection.paymentAmount == .fixed(.init(nativeAmount: 10.25)))
    }

    @Test("The store creates the collection it's handed and holds what comes back")
    @MainActor
    func storeCreatesTheCollection() async throws {
        let chat = ConversationID.test(1)
        let asked = PaymentRequestCreateViewModel.collection(asking: FiatAmount(value: 10, currency: .usd))
        var sent: GroupPaymentRequest.Collection?
        let created = GroupPaymentRequest(
            id: PaymentRequestID(data: Data([1])),
            creator: UUID(),
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            status: .open,
            closedAt: nil,
            version: 1,
            chatID: chat,
            split: nil,
            collection: asked,
            payerSummary: .init(payerCount: 0, paidCount: 0, nativeAmountDue: 0, nativeAmountPaid: 0)
        )
        let store = PaymentRequests(
            getChatPage: { _, _, _ in [] },
            getRequest: { _ in throw ErrorGetPaymentRequest.unknown },
            createCollection: { _, _, _, collection in
                sent = collection
                return created
            }
        )

        let request = try await store.create(idempotencyKey: Data([1]), kind: .groupChat, in: chat, collection: asked)

        #expect(sent == asked)
        #expect(request.id == created.id)
        #expect(store.request(created.id)?.collection == asked)
    }

    // MARK: - Analytics -

    @Test("Group collection create fires Payment Request: Created with Payer Count 0, Request ID, Chat ID and Chat Private Group")
    @MainActor
    func groupCollectionCreateAnalytics() async throws {
        let chat = ConversationID.test(4)
        let requestID = PaymentRequestID(data: Data(repeating: 0x0E, count: 16))
        let container = try SessionContainer.makeTest(holdings: [])
        container.ratesController.configureTestRates(balanceCurrency: .usd, rates: [Rate(fx: 1.0, currency: .usd)])

        // A group's create carries a title sealed with the chat key, so it needs a title and the seal.
        let seal = ChatSeal(cipher: DefaultChatCipher.shared, groupKey: Data(repeating: 9, count: 32), conversationID: chat, selfUserID: UUID())

        var shouldFail = false
        let store = PaymentRequests(
            getChatPage: { _, _, _ in [] },
            getRequest: { _ in throw ErrorGetPaymentRequest.unknown },
            openingSeal: { _ in seal },
            createCollection: { _, _, chatID, collection in
                if shouldFail { throw ErrorCreatePaymentRequest.denied }
                return GroupPaymentRequest(
                    id: requestID,
                    creator: container.session.userID,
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
        let model = PaymentRequestCreateViewModel(
            ratesController: container.ratesController,
            conversationController: container.conversationController,
            requests: store,
            conversationID: chat,
            audience: .group
        )

        // Zero/empty amount sends no analytics.
        let empty = await Analytics.recordingSendsAsync {
            #expect(await model.sendCollection() == .failed(PaymentRequestCreateViewModel.genericError))
        }
        #expect(empty.isEmpty)

        // Success fires with Request ID, Chat ID, Chat Private Group, Payer Count 0, and omits amount.
        model.enteredAmount = "12"
        model.enteredTitle = "Dinner"
        let success = await Analytics.recordingSendsAsync {
            #expect(await model.sendCollection() == .sent)
        }
        let okEvent = try success.filter { $0.name == "Payment Request: Created" }.single
        #expect(okEvent.name == "Payment Request: Created")
        #expect(okEvent.properties["State"] as? String == "Success")
        #expect(okEvent.properties["Payer Count"] as? Double == 0)
        #expect(okEvent.properties["Fiat"] == nil)
        #expect(okEvent.properties["Currency"] == nil)
        #expect(okEvent.properties["USDC"] == nil)
        #expect(okEvent.properties["Quarks"] == nil)
        #expect(okEvent.properties["Request ID"] as? String == requestID.data.hexString())
        #expect(okEvent.properties["Chat ID"] as? String == chat.data.hexString())
        #expect(okEvent.properties["Chat"] as? String == "Private Group")

        // Failure omits Request ID and amount, and includes Error.
        shouldFail = true
        model.enteredAmount = "15"
        let failure = await Analytics.recordingSendsAsync {
            _ = await model.sendCollection()
        }
        let failEvent = try failure.single
        #expect(failEvent.name == "Payment Request: Created")
        #expect(failEvent.properties["State"] as? String == "Failure")
        #expect(failEvent.properties["Payer Count"] as? Double == 0)
        #expect(failEvent.properties["Fiat"] == nil)
        #expect(failEvent.properties["Currency"] == nil)
        #expect(failEvent.properties["USDC"] == nil)
        #expect(failEvent.properties["Quarks"] == nil)
        #expect(failEvent.properties["Request ID"] == nil)
        #expect(failEvent.properties["Chat ID"] as? String == chat.data.hexString())
        #expect(failEvent.properties["Chat"] as? String == "Private Group")
        #expect(failEvent.properties["Error"] != nil)
    }
}
