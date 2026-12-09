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

    @Test("T12: an encrypting contact DM gets the sheet, asking the counterpart by first name")
    func encryptingContactDmGetsSheet() {
        let audience = PaymentRequestAudience.dm(in: conversation(type: .contactDm), title: "Alice Smith")

        #expect(audience == .counterpart(firstName: "Alice"))
        #expect(audience?.kind == .dm)
    }

    @Test("T12: no sheet in a DM with use_e2ee off, an unknown DM, the @flipcash DM, a tip DM or a group")
    func otherChatsGetNoDmSheet() throws {
        let flipcash = try #require(E2eePolicy.flipcashUserID)

        #expect(PaymentRequestAudience.dm(in: conversation(type: .contactDm, useE2Ee: false), title: "Alice") == nil)
        #expect(PaymentRequestAudience.dm(in: nil, title: "Alice") == nil)
        #expect(PaymentRequestAudience.dm(in: conversation(type: .contactDm, counterpart: flipcash), title: "Flipcash") == nil)
        #expect(PaymentRequestAudience.dm(in: conversation(type: .tipDm), title: "Alice") == nil)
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
}
