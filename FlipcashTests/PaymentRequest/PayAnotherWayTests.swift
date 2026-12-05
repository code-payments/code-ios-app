//
//  PayAnotherWayTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("Pay Another Way")
struct PayAnotherWayTests {

    private let requester = UUID()
    private let chat = ConversationID(data: Data(repeating: 3, count: 32))
    private let owner = try! PublicKey(Data(repeating: 7, count: 32))

    private func collection(currency: String = "cad", amount: Double = 10, chatID: ConversationID? = nil, creator: UserID?? = nil) -> GroupPaymentRequest {
        GroupPaymentRequest(
            id: PaymentRequestID(data: Data(repeating: 9, count: 32)),
            creator: creator ?? requester,
            createdAt: .now,
            status: .open,
            closedAt: nil,
            version: 1,
            chatID: chatID ?? chat,
            split: nil,
            collection: .init(text: nil, currency: currency, endsAt: nil, paymentAmount: .fixed(.init(nativeAmount: amount))),
            payerSummary: .init(payerCount: 0, paidCount: 0, nativeAmountDue: 0, nativeAmountPaid: 0)
        )
    }

    private func dm(draft: String = "Hey, can I send you the $10.00 another way?") -> PendingDM {
        PendingDM(recipient: requester, recipientName: "Ted", rosterProof: chat, draft: draft)
    }

    private func drafts() throws -> ChatDraftStore {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("drafts-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return ChatDraftStore(directory: url, owner: owner)
    }

    // MARK: - Draft -

    @Test("The draft states the request's amount in its own currency, as the app formats it")
    func draftStatesRequestAmount() throws {
        let built = try #require(PayAnotherWay.dm(for: collection(currency: "cad", amount: 10), recipientName: "Ted"))
        let amount = FiatAmount(value: 10, currency: .cad).formatted()
        #expect(built.draft == "Hey, can I send you the \(amount) another way?")
        #expect(built.recipient == requester)
        #expect(built.rosterProof == chat)
        #expect(built.recipientName == "Ted")
    }

    @Test("A request without a creator offers no DM")
    func noCreatorNoDM() {
        #expect(PayAnotherWay.dm(for: collection(creator: .some(nil)), recipientName: "Ted") == nil)
    }

    @Test("L17: a requester the roster hasn't loaded keeps Pay Another Way, under the app's fallback name")
    func unloadedRequesterKeepsTheDM() throws {
        let name = PayAnotherWay.recipientName(of: nil)
        #expect(name == ConversationController.fallbackCounterpartName)
        let built = try #require(PayAnotherWay.dm(for: collection(), recipientName: name))
        #expect(built.recipient == requester)
        #expect(built.rosterProof == chat)
        #expect(built.recipientName == "Flipcash User")
    }

    // MARK: - Destination -

    @Test("With no DM yet, the pending DM opens and nothing is started")
    func noExistingDMOpensPending() throws {
        let destination = PayAnotherWay.destination(for: dm(), existingDM: nil, drafts: try drafts())
        #expect(destination == .pendingDM(dm()))
    }

    @Test("An existing DM opens with the draft in an empty composer")
    func existingDMTakesDraft() throws {
        let store = try drafts()
        let existing = ConversationID(data: Data(repeating: 5, count: 32))
        let destination = PayAnotherWay.destination(for: dm(), existingDM: existing, drafts: store)
        #expect(destination == .tipConversationWithKeyboard(existing))
        #expect(store.draft(for: existing)?.text == dm().draft)
    }

    @Test("An existing DM keeps a draft the payer already typed")
    func existingDMKeepsTypedDraft() throws {
        let store = try drafts()
        let existing = ConversationID(data: Data(repeating: 5, count: 32))
        store.save(ChatDraft(text: "see you at 5"), for: existing)
        _ = PayAnotherWay.destination(for: dm(), existingDM: existing, drafts: store)
        #expect(store.draft(for: existing)?.text == "see you at 5")
    }

    // MARK: - Start -

    @Test("StartChat gets the requester and the request's chat as proof")
    func startSendsRecipientAndProof() async {
        let starter = FakeStarter()
        let start = PendingDMStart(dm: dm())
        let conversation = await start.start(using: starter)
        #expect(conversation?.id == FakeStarter.dmID)
        #expect(starter.calls.map(\.recipient) == [requester])
        #expect(starter.calls.map(\.rosterProof) == [chat])
        #expect(start.state == .idle)
    }

    @Test("A failed start shows failed, and the retry reuses the first try's key")
    func retryReusesKey() async {
        let starter = FakeStarter()
        starter.failures = 1
        let start = PendingDMStart(dm: dm())

        #expect(await start.start(using: starter) == nil)
        #expect(start.state == .failed)

        #expect(await start.start(using: starter) != nil)
        #expect(starter.calls.count == 2)
        #expect(starter.calls[0].key == starter.calls[1].key)
        #expect(start.state == .idle)
    }
}

@MainActor
private final class FakeStarter: DMStarting {

    static let dmID = ConversationID(data: Data(repeating: 8, count: 32))

    private(set) var calls: [(recipient: UserID, rosterProof: ConversationID, key: UUID)] = []
    /// How many calls throw before one succeeds.
    var failures = 0

    func startDM(recipient: UserID, rosterProof: ConversationID, idempotencyKey: UUID) async throws -> Conversation {
        calls.append((recipient, rosterProof, idempotencyKey))
        if failures > 0 {
            failures -= 1
            throw ErrorStartChat.denied
        }
        return Conversation(
            id: Self.dmID,
            members: [],
            lastMessage: nil,
            lastActivity: Date(),
            type: .tipDm,
            title: nil,
            rules: nil
        )
    }
}
