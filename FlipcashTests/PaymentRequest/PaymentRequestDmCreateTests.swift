//
//  PaymentRequestDmCreateTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

@Suite("DM payment requests: where the sheet shows and what Send Request creates")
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
}
