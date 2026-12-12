//
//  DmPaymentRequestTests.swift
//  FlipcashCoreTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import Foundation
import FlipcashAPI
@testable import FlipcashCore

@Suite("DM payment requests: the dm kind on create, decode and storage")
struct DmPaymentRequestTests {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let requestID = Data(repeating: 0x07, count: 16)
    private let chat = ConversationID(data: Data(repeating: 0xCD, count: 32))
    private let creator = UUID()

    private let collection = GroupPaymentRequest.Collection(
        text: nil,
        currency: "usd",
        endsAt: nil,
        paymentAmount: .fixed(.init(nativeAmount: 10))
    )

    private func dmMetadata(summary: Flipcash_Paymentrequest_V1_PayerSummary? = nil) -> Flipcash_Paymentrequest_V1_PaymentRequestMetadata {
        .with {
            $0.paymentRequestID = .with { $0.value = requestID }
            $0.creator = creator.proto
            $0.createdAt = .init(date: now)
            $0.status = .open
            $0.version = 1
            $0.dm = .with {
                $0.chatID = chat.proto
                $0.collection = .with {
                    $0.currency = "usd"
                    $0.fixed = .with { $0.nativeAmount = 10 }
                }
            }
            if let summary { $0.payerSummary = summary }
        }
    }

    // MARK: - Create -

    @Test("T1: a DM collection's create sets the dm arm with the DM's chat id, and no group_chat")
    func createSetsDmArm() throws {
        let kind = PaymentRequestService.collectionKind(.dm, chatID: chat, collection: collection)
        let request = Flipcash_Paymentrequest_V1_CreatePaymentRequestRequest.with { $0.kind = kind }

        guard case .dm(let dm)? = request.kind else {
            Issue.record("expected the dm arm, got \(String(describing: request.kind))"); return
        }
        #expect(dm.chatID == chat.proto)
    }

    @Test("T2/T4: the dm arm carries the fixed amount in lowercase currency, and no text or deadline")
    func createCarriesCollection() throws {
        let kind = PaymentRequestService.collectionKind(.dm, chatID: chat, collection: collection)
        guard case .dm(let dm) = kind, case .collection(let sent)? = dm.type else {
            Issue.record("expected a dm collection, got \(kind)"); return
        }
        #expect(sent.fixed.nativeAmount == 10.0)
        #expect(sent.currency == "usd")
        #expect(sent.text == nil)
        #expect(!sent.hasEndsAt)
    }

    @Test("A group collection's create still sets group_chat only")
    func groupCreateUnchanged() throws {
        let kind = PaymentRequestService.collectionKind(.groupChat, chatID: chat, collection: collection)
        let request = Flipcash_Paymentrequest_V1_CreatePaymentRequestRequest.with { $0.kind = kind }

        guard case .groupChat(let group)? = request.kind else {
            Issue.record("expected the group_chat arm, got \(String(describing: request.kind))"); return
        }
        #expect(group.chatID == chat.proto)
    }

    // MARK: - Decode -

    @Test("T6: metadata with kind dm decodes as a DM collection in that chat")
    func decodesDm() throws {
        let request = try #require(GroupPaymentRequest(dmMetadata()))

        #expect(request.kind == .dm)
        #expect(request.chatID == chat)
        #expect(request.collection == collection)
        #expect(request.split == nil)
    }

    @Test("T6: metadata with no kind decodes with no chat and nothing to draw")
    func unknownKindHasNoChat() throws {
        var metadata = dmMetadata()
        metadata.kind = nil
        let request = try #require(GroupPaymentRequest(metadata))

        #expect(request.chatID == nil)
        #expect(request.collection == nil)
        #expect(request.split == nil)
    }

    // MARK: - Storage and updates -

    @Test("T7: a stored DM request restores as dm with the same chat id")
    func storedRoundTripKeepsDm() throws {
        let request = try #require(GroupPaymentRequest(dmMetadata()))

        let restored = try #require(GroupPaymentRequest(serializedMetadata: request.serializedMetadata()))

        #expect(restored == request)
        #expect(restored.kind == .dm)
        #expect(restored.chatID == chat)
    }

    @Test("A live update keeps a DM request a DM request")
    func updateKeepsKind() throws {
        let request = try #require(GroupPaymentRequest(dmMetadata()))
        let summary = GroupPaymentRequest.PayerSummary(payerCount: 1, paidCount: 1, nativeAmountDue: 0, nativeAmountPaid: 10)

        let outcome = request.applying(version: 2, updates: [.payerSummaryChanged(summary)])

        guard case .applied(let applied) = outcome else {
            Issue.record("expected .applied, got \(outcome)"); return
        }
        #expect(applied.kind == .dm)
        #expect(applied.payerSummary == summary)
    }

    // MARK: - T9: card and copy -

    private let copy = PaymentRequestCopy(displayCurrency: .usd, rates: [:])

    private func dmRequest(status: GroupPaymentRequest.Status = .open, paidCount: Int = 0, kind: GroupPaymentRequest.Kind = .dm, amount: Double = 10) -> GroupPaymentRequest {
        GroupPaymentRequest(
            id: PaymentRequestID(data: requestID),
            creator: creator,
            createdAt: now.addingTimeInterval(-60),
            status: status,
            closedAt: status == .closed ? now : nil,
            version: 1,
            kind: kind,
            chatID: chat,
            split: nil,
            collection: GroupPaymentRequest.Collection(
                text: nil,
                currency: "usd",
                endsAt: nil,
                paymentAmount: .fixed(.init(nativeAmount: amount))
            ),
            payerSummary: .init(payerCount: 1, paidCount: paidCount, nativeAmountDue: 0, nativeAmountPaid: Double(paidCount) * amount)
        )
    }

    @Test("T9: a DM card reads the amount over Not paid yet, then Paid, then Closed once closed")
    func dmCardStates() throws {
        let unpaid = try #require(ChatPaymentRequestContent.Card(collection: dmRequest(), copy: copy, now: now))
        #expect(unpaid.title == "$10")
        #expect(unpaid.progressLine == "Not paid yet")
        #expect(unpaid.statusLine == "")
        #expect(unpaid.fraction == nil)

        let paid = try #require(ChatPaymentRequestContent.Card(collection: dmRequest(paidCount: 1), copy: copy, now: now))
        #expect(paid.title == "$10")
        #expect(paid.progressLine == "Paid")
        #expect(paid.statusLine == "")

        let closed = try #require(ChatPaymentRequestContent.Card(collection: dmRequest(status: .closed, paidCount: 1), copy: copy, now: now))
        #expect(closed.progressLine == "Paid")
        #expect(closed.statusLine == "Closed")
        #expect(closed.isEnded)
    }

    @Test("A DM request uses truncated whole amounts across headline, details header and paid row; a group collection keeps cents")
    func dmHeadlineAndDetailsHeader() {
        #expect(copy.collectionHeadline(dmRequest()) == "$10")
        #expect(copy.collectionDetailsAmounts(dmRequest()) == "$10")
        let payer = GroupPaymentRequest.Payer(userID: UserID(), nativeAmountDue: 0, nativeAmountPaid: 10, status: .paid(paidAt: now, settlement: .intent(Data())))
        #expect(copy.collectionPaid(payer, of: dmRequest()) == "$10")

        let fractional = dmRequest(amount: 10.50)
        #expect(copy.collectionDetailsAmounts(fractional) == "$10.50")

        let group = dmRequest(kind: .groupChat)
        #expect(copy.collectionHeadline(group) == "$10 each")
        #expect(copy.collectionProgress(group) == "$0 paid")
        #expect(copy.collectionDetailsAmounts(group) == "$0 paid · $10.00 each")
        #expect(copy.collectionPaid(payer, of: group) == "$10.00")
    }
}
