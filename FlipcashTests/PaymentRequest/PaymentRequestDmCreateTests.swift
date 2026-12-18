//
//  PaymentRequestDmCreateTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

@Suite("DM payment requests: where the sheet shows and what Send Request creates", .serialized)
@MainActor
struct PaymentRequestDmCreateTests {

    private let me = UUID()
    private let alice = UUID()

    private func conversation(
        type: ConversationType,
        useE2Ee: Bool = true,
        isPrivate: Bool = false,
        counterpart: UserID? = nil
    ) -> Conversation {
        Conversation(
            id: .test(1),
            members: [
                ConversationMember(userID: me, displayName: "Me"),
                ConversationMember(userID: counterpart ?? alice, displayName: "Alice Smith"),
            ],
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 0),
            type: type,
            useE2Ee: useE2Ee,
            isPrivate: isPrivate
        )
    }

    // MARK: - T12: where the sheet shows -

    @Test("T12: an encrypting tip DM gets the sheet, asking the counterpart by first name")
    func encryptingTipDmGetsSheet() {
        let audience = PaymentRequestAudience.dm(in: conversation(type: .tipDm), title: "Alice Smith")

        #expect(audience == .counterpart(firstName: "Alice"))
        #expect(audience?.kind == .dm)
    }

    @Test("A counterpart with no name is asked by the first word of the fallback name")
    func unnamedCounterpartUsesFallbackFirstWord() {
        let audience = PaymentRequestAudience.dm(in: conversation(type: .tipDm), title: Conversation.fallbackCounterpartName)

        #expect(audience == .counterpart(firstName: "Flipcash"))
    }

    @Test("T12: no sheet in a tip DM with use_e2ee off, a DM with no chat id, the @flipcash DM, a contact DM or a group")
    func otherChatsGetNoDmSheet() throws {
        let flipcash = try #require(E2eePolicy.flipcashUserID)

        #expect(PaymentRequestAudience.dm(in: conversation(type: .tipDm, useE2Ee: false), title: "Alice") == nil)
        #expect(PaymentRequestAudience.dm(in: conversation(type: .tipDm), title: "Alice", canSeal: false) == nil)
        #expect(PaymentRequestAudience.dm(in: nil, title: "Alice") == nil)
        #expect(PaymentRequestAudience.dm(in: conversation(type: .tipDm, counterpart: flipcash), title: "Flipcash") == nil)
        #expect(PaymentRequestAudience.dm(in: conversation(type: .contactDm), title: "Alice") == nil)
        #expect(PaymentRequestAudience.dm(in: conversation(type: .group), title: "Group") == nil)
        #expect(PaymentRequestAudience.dm(in: conversation(type: .group, isPrivate: true), title: "Group") == nil)
    }

    // MARK: - Copy -

    @Test("A DM's sheet, amount and confirm copy is the one-payer wording; a group's is unchanged")
    func copy() {
        let dm = PaymentRequestAudience.counterpart(firstName: "Alice")

        #expect(dm.requestRowSubtitle == "Ask Alice to pay you")
        #expect(dm.sendRowSubtitle == "Send money to Alice")
        #expect(dm.amountTitle == "Request Amount")
        #expect(dm.confirmTitle(amount: "$10") == "Request $10 from Alice?")
        #expect(dm.confirmSubtitle == nil)
        #expect(dm.deniedBody == "You can't request money in this chat.")

        let group = PaymentRequestAudience.group
        #expect(group.kind == .groupChat)
        #expect(group.amountTitle == "Amount Per Person")
        #expect(group.confirmTitle(amount: "$10") == "Request $10 each?")
        #expect(group.deniedBody == "You can't request money in this group.")
    }

    // MARK: - Create -

    @Test("T2b: an amount finer than a cent is rounded to a whole number of cents")
    func roundsToSmallestUnit() {
        let collection = PaymentRequestCreateViewModel.collection(asking: FiatAmount(value: Decimal(string: "10.005")!, currency: .usd))

        #expect(collection.paymentAmount == .fixed(.init(nativeAmount: 10.01)))
    }

    @Test("T1: the store creates a DM request with the dm kind and the DM's chat")
    @MainActor
    func storeCreatesWithDmKind() async throws {
        let chat = ConversationID.test(2)
        let asked = PaymentRequestCreateViewModel.collection(asking: FiatAmount(value: 10, currency: .usd))
        var sentKind: GroupPaymentRequest.Kind?
        var sentChat: ConversationID?
        let created = GroupPaymentRequest(
            id: PaymentRequestID(data: Data([2])),
            creator: me,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            status: .open,
            closedAt: nil,
            version: 1,
            kind: .dm,
            chatID: chat,
            split: nil,
            collection: asked,
            payerSummary: .init(payerCount: 1, paidCount: 0, nativeAmountDue: 10, nativeAmountPaid: 0)
        )
        let store = PaymentRequests(
            getChatPage: { _, _, _ in [] },
            getRequest: { _ in throw ErrorGetPaymentRequest.unknown },
            createCollection: { _, kind, chatID, _ in
                sentKind = kind
                sentChat = chatID
                return created
            }
        )

        let request = try await store.create(idempotencyKey: Data([1]), kind: .dm, in: chat, collection: asked)

        #expect(sentKind == .dm)
        #expect(sentChat == chat)
        #expect(request.kind == .dm)
    }

    // MARK: - Send Request -

    /// Records each create call and answers it with `failure`.
    @MainActor
    private final class CreateServer {
        var keys: [Data] = []
        var collections: [GroupPaymentRequest.Collection] = []
        var failure: ErrorCreatePaymentRequest = .transportFailure
    }

    private func createModel(_ server: CreateServer) throws -> PaymentRequestCreateViewModel {
        let container = try SessionContainer.makeTest(holdings: [])
        let store = PaymentRequests(
            getChatPage: { _, _, _ in [] },
            getRequest: { _ in throw ErrorGetPaymentRequest.unknown },
            createCollection: { key, _, _, collection in
                server.keys.append(key)
                server.collections.append(collection)
                throw server.failure
            }
        )
        return PaymentRequestCreateViewModel(
            ratesController: container.ratesController,
            conversationController: container.conversationController,
            requests: store,
            conversationID: .test(2),
            audience: .counterpart(firstName: "Alice")
        )
    }

    @Test("A retry after a failed create reuses the key; an edited amount gets a new key, so it can't return the old amount's request")
    func idempotencyKeyFollowsAmount() async throws {
        let server = CreateServer()
        let model = try createModel(server)

        model.enteredAmount = "10"
        model.prepareConfirm()
        #expect(await model.sendCollection() == .failed(PaymentRequestCreateViewModel.networkError))
        #expect(await model.sendCollection() == .failed(PaymentRequestCreateViewModel.networkError))

        model.enteredAmount = "20"
        model.prepareConfirm()
        #expect(await model.sendCollection() == .failed(PaymentRequestCreateViewModel.networkError))

        #expect(server.keys.count == 3)
        #expect(server.keys[0] == server.keys[1])
        #expect(server.keys[2] != server.keys[0])
        #expect(server.collections[2].paymentAmount == .fixed(.init(nativeAmount: 20)))
    }

    @Test("CHAT_NOT_SUPPORTED shows the generic error")
    func chatNotSupportedShowsGenericError() async throws {
        let server = CreateServer()
        server.failure = .chatNotSupported
        let model = try createModel(server)
        model.enteredAmount = "10"

        #expect(await model.sendCollection() == .failed(PaymentRequestCreateViewModel.genericError))
    }

    // MARK: - T10: details -

    private func dmRequest(kind: GroupPaymentRequest.Kind = .dm, paidCount: Int = 0) -> GroupPaymentRequest {
        GroupPaymentRequest(
            id: PaymentRequestID(data: Data([3])),
            creator: me,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            status: .open,
            closedAt: nil,
            version: 1,
            kind: kind,
            chatID: .test(2),
            split: nil,
            collection: PaymentRequestCreateViewModel.collection(asking: FiatAmount(value: 10, currency: .usd)),
            payerSummary: .init(payerCount: 1, paidCount: paidCount, nativeAmountDue: 0, nativeAmountPaid: Double(paidCount) * 10)
        )
    }

    private func details(_ request: GroupPaymentRequest, viewer: UserID, viewerHasPaid: Bool?) throws -> PaymentRequestDetailsContent {
        try #require(PaymentRequestDetailsContent(
            collection: request,
            paidPayers: [],
            viewerHasPaid: viewerHasPaid,
            viewer: viewer,
            copy: PaymentRequestCopy(displayCurrency: .usd, rates: [:]),
            now: Date(timeIntervalSince1970: 1_800_000_000),
            name: { _ in "Me Myself" }
        ))
    }

    @Test("T10: the creator gets Close and no Pay; the unpaid counterpart gets Pay $10; a paid one gets no Pay")
    func detailsPayAndClose() throws {
        let asCreator = try details(dmRequest(), viewer: me, viewerHasPaid: false)
        #expect(asCreator.amounts == "$10")
        #expect(asCreator.emptyLine == "Not paid yet")
        #expect(asCreator.requestedBy == "Requested by you")
        #expect(asCreator.payTitle == nil)
        #expect(asCreator.canClose)

        let unpaid = try details(dmRequest(), viewer: alice, viewerHasPaid: false)
        #expect(unpaid.requestedBy == "Requested by Me Myself")
        #expect(unpaid.emptyLine == "Not paid yet")
        #expect(unpaid.payTitle == "Pay $10")
        #expect(!unpaid.canClose)

        let paid = try details(dmRequest(paidCount: 1), viewer: alice, viewerHasPaid: true)
        #expect(paid.payTitle == nil)

        let group = try details(dmRequest(kind: .groupChat), viewer: alice, viewerHasPaid: false)
        #expect(group.emptyLine == "No payments yet")
        #expect(group.payTitle == "Pay $10.00")
    }

    // MARK: - Q11: Pay Another Way -

    @Test("Q11: Pay Another Way on a DM request drafts into the DM itself; a group request opens a DM with the requester")
    func payAnotherWayDraftsInTheDm() {
        #expect(PayAnotherWay.draftChat(for: dmRequest()) == .test(2))
        #expect(PayAnotherWay.draftChat(for: dmRequest(kind: .groupChat)) == nil)
    }

    // MARK: - Analytics -

    @Test("DM payment request create fires Payment Request: Created with Payer Count 1, Chat DM and Request ID on success")
    func dmCreateAnalytics() async throws {
        let chat = ConversationID.test(2)
        let requestID = PaymentRequestID(data: Data(repeating: 0x0F, count: 16))
        let container = try SessionContainer.makeTest(holdings: [])
        container.ratesController.configureTestRates(balanceCurrency: .usd, rates: [Rate(fx: 1.0, currency: .usd)])

        let store = PaymentRequests(
            getChatPage: { _, _, _ in [] },
            getRequest: { _ in throw ErrorGetPaymentRequest.unknown },
            createCollection: { _, _, chatID, collection in
                GroupPaymentRequest(
                    id: requestID,
                    creator: container.session.userID,
                    createdAt: .now,
                    status: .open,
                    closedAt: nil,
                    version: 1,
                    kind: .dm,
                    chatID: chatID,
                    split: nil,
                    collection: collection,
                    payerSummary: .init(payerCount: 1, paidCount: 0, nativeAmountDue: 10, nativeAmountPaid: 0)
                )
            }
        )
        let model = PaymentRequestCreateViewModel(
            ratesController: container.ratesController,
            conversationController: container.conversationController,
            requests: store,
            conversationID: chat,
            audience: .counterpart(firstName: "Alice")
        )
        model.enteredAmount = "10"

        let success = await Analytics.recordingSendsAsync {
            #expect(await model.sendCollection() == .sent)
        }
        let okEvent = try success.filter { $0.name == "Payment Request: Created" }.single
        #expect(okEvent.name == "Payment Request: Created")
        #expect(okEvent.properties["State"] as? String == "Success")
        #expect(okEvent.properties["Payer Count"] as? Double == 1)
        #expect(okEvent.properties["Fiat"] as? Double == 10)
        #expect(okEvent.properties["Currency"] as? String == "usd")
        #expect(okEvent.properties["USDC"] as? Double == 10)
        #expect(okEvent.properties["Quarks"] as? Double == 10_000_000)
        #expect(okEvent.properties["Request ID"] as? String == requestID.data.hexString())
        #expect(okEvent.properties["Chat ID"] as? String == chat.data.hexString())
        #expect(okEvent.properties["Chat"] as? String == "DM")

        // Failure case omits Request ID but still carries the DM request's total amount.
        let server = CreateServer()
        server.failure = .denied
        let failingModel = try createModel(server)
        failingModel.enteredAmount = "10"
        let failure = await Analytics.recordingSendsAsync {
            _ = await failingModel.sendCollection()
        }
        let failEvent = try failure.single
        #expect(failEvent.name == "Payment Request: Created")
        #expect(failEvent.properties["State"] as? String == "Failure")
        #expect(failEvent.properties["Payer Count"] as? Double == 1)
        #expect(failEvent.properties["Fiat"] as? Double == 10)
        #expect(failEvent.properties["Currency"] as? String == "usd")
        #expect(failEvent.properties["USDC"] as? Double == 10)
        #expect(failEvent.properties["Quarks"] as? Double == 10_000_000)
        #expect(failEvent.properties["Request ID"] == nil)
        #expect(failEvent.properties["Chat ID"] as? String == chat.data.hexString())
        #expect(failEvent.properties["Chat"] as? String == "DM")
        #expect(failEvent.properties["Error"] != nil)
    }
}
