//
//  PaymentRequestTitleWiringTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
import SharedCore
@testable import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// A group request's title is sealed with the chat key on create and opened wherever the request is
/// read; a DM request sends no text.
@MainActor
@Suite("Payment requests: title wiring")
struct PaymentRequestTitleWiringTests {

    private let chat = ConversationID.test(2)
    private let me = UUID()
    private let other = UUID()

    private func seal(as userID: UUID) -> ChatSeal {
        ChatSeal(cipher: DefaultChatCipher.shared, groupKey: Data(repeating: 9, count: 32), conversationID: chat, selfUserID: userID)
    }

    /// Records each create call and refuses it with `failure`, so no post to the chat follows.
    @MainActor
    private final class CreateServer {
        var keys: [Data] = []
        var collections: [GroupPaymentRequest.Collection] = []
        var failure: ErrorCreatePaymentRequest = .transportFailure
        var sealLoads = 0
    }

    private func createModel(
        _ server: CreateServer,
        audience: PaymentRequestAudience,
        held: ChatSeal?
    ) throws -> PaymentRequestCreateViewModel {
        let container = try SessionContainer.makeTest(holdings: [])
        let store = PaymentRequests(
            getChatPage: { _, _, _ in [] },
            getRequest: { _ in throw ErrorGetPaymentRequest.unknown },
            openingSeal: { _ in
                server.sealLoads += 1
                return held
            },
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
            conversationID: chat,
            audience: audience
        )
    }

    // MARK: - Create -

    @Test("A group create sends the validated title sealed, and another member's seal opens it to the same title")
    func groupCreateSealsTitle() async throws {
        let server = CreateServer()
        let model = try createModel(server, audience: .group, held: seal(as: me))
        model.enteredAmount = "10"
        model.enteredTitle = "  Dinner  "
        model.prepareConfirm()

        #expect(await model.sendCollection() == .failed(PaymentRequestCreateViewModel.networkError))

        let sent = try #require(server.collections.first?.text)
        guard case .encrypted(let scheme, let nonce, let ciphertext) = sent else {
            Issue.record("A group's title must go out sealed, not as plaintext")
            return
        }
        let opened = try seal(as: other).openRequestText(scheme: scheme, nonce: nonce, ciphertext: ciphertext, creator: me)
        #expect(opened.title == "Dinner")
        #expect(opened.description == "")
    }

    @Test("A DM create sends no text and never asks for the chat's seal")
    func dmCreateSendsNoText() async throws {
        let server = CreateServer()
        let model = try createModel(server, audience: .counterpart(firstName: "Alice"), held: seal(as: me))
        model.enteredAmount = "10"
        model.enteredTitle = "Dinner"
        model.prepareConfirm()

        _ = await model.sendCollection()

        #expect(server.collections.count == 1)
        #expect(server.collections.first?.text == nil)
        #expect(server.sealLoads == 0)
        #expect(model.canContinueFromTitle)
    }

    @Test("A group create with no valid title is refused before it reaches the server")
    func groupCreateNeedsTitle() async throws {
        let server = CreateServer()
        let model = try createModel(server, audience: .group, held: seal(as: me))
        model.enteredAmount = "10"
        model.prepareConfirm()

        #expect(model.canContinueFromTitle == false)
        #expect(await model.sendCollection() == .failed(PaymentRequestCreateViewModel.genericError))

        model.enteredTitle = String(repeating: "a", count: 101)
        #expect(model.canContinueFromTitle == false)
        #expect(await model.sendCollection() == .failed(PaymentRequestCreateViewModel.genericError))
        #expect(server.collections.isEmpty)
    }

    @Test("A group create with no seal fails instead of sending the title in plaintext or dropping it")
    func groupCreateWithoutSealFails() async throws {
        let server = CreateServer()
        let model = try createModel(server, audience: .group, held: nil)
        model.enteredAmount = "10"
        model.enteredTitle = "Dinner"
        model.prepareConfirm()

        #expect(await model.sendCollection() == .failed(PaymentRequestCreateViewModel.genericError))
        #expect(server.collections.isEmpty)
    }

    @Test("A retry under the same key resends the same sealed title; an edited title gets a new key and a new seal")
    func retryReusesSealEditedTitleRekeys() async throws {
        let server = CreateServer()
        let model = try createModel(server, audience: .group, held: seal(as: me))
        model.enteredAmount = "10"
        model.enteredTitle = "Dinner"
        model.prepareConfirm()
        _ = await model.sendCollection()
        _ = await model.sendCollection()

        model.enteredTitle = "Lunch"
        model.prepareConfirm()
        _ = await model.sendCollection()

        #expect(server.keys.count == 3)
        #expect(server.keys[0] == server.keys[1])
        #expect(server.keys[2] != server.keys[0])
        #expect(server.collections[0].text == server.collections[1].text)
        #expect(server.collections[2].text != server.collections[0].text)
    }

    @Test("A moderated title shows Can't Send Request")
    func moderatedTitleShowsCopy() async throws {
        let server = CreateServer()
        server.failure = .textModerated(.nsfw)
        let model = try createModel(server, audience: .group, held: seal(as: me))
        model.enteredAmount = "10"
        model.enteredTitle = "Dinner"
        model.prepareConfirm()

        let outcome = await model.sendCollection()

        guard case .failed(let copy) = outcome else {
            Issue.record("A moderated title must fail the create")
            return
        }
        #expect(copy.title == "Can't Send Request")
        #expect(copy.subtitle == PaymentRequestCreateViewModel.genericError.subtitle)
    }

    @Test("collection(asking:) carries the text it is given and none by default")
    func collectionCarriesText() throws {
        let asked = FiatAmount(value: 10, currency: .usd)
        let sealed = try seal(as: me).sealRequestText(title: "Dinner", description: "")

        #expect(PaymentRequestCreateViewModel.collection(asking: asked).text == nil)
        #expect(PaymentRequestCreateViewModel.collection(asking: asked, text: sealed).text == sealed)
    }

    // MARK: - Read -

    private func collectionRequest(text: GroupPaymentRequest.Text?, id: UInt8 = 1) -> GroupPaymentRequest {
        GroupPaymentRequest(
            id: PaymentRequestID(data: Data([id])),
            creator: me,
            createdAt: Date(timeIntervalSince1970: 1_800_000_000),
            status: .open,
            closedAt: nil,
            version: 1,
            kind: .groupChat,
            chatID: chat,
            split: nil,
            collection: PaymentRequestCreateViewModel.collection(asking: FiatAmount(value: 10, currency: .usd), text: text),
            payerSummary: .init(payerCount: 2, paidCount: 0, nativeAmountDue: 20, nativeAmountPaid: 0)
        )
    }

    private func store(_ database: Database, held: ChatSeal?) -> PaymentRequests {
        PaymentRequests(
            getChatPage: { _, _, _ in [] },
            getRequest: { _ in throw ErrorGetPaymentRequest.unknown },
            storedSeal: { _ in held },
            database: database
        )
    }

    @Test("A collection's sealed title opens with the chat's seal and reads as a title")
    func sealedCollectionTitleOpens() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let request = collectionRequest(text: try seal(as: me).sealRequestText(title: "Dinner", description: ""))
        try database.upsertPaymentRequests([request])
        let store = store(database, held: seal(as: other))

        await store.hydrate(chat)

        #expect(request.text != nil)
        #expect(store.text(of: request)?.title == "Dinner")
    }

    @Test("The chat list names a titled collection by its subject, as before: its title is never the preview title")
    func titledCollectionPreviewTitleUnchanged() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let request = collectionRequest(text: try seal(as: me).sealRequestText(title: "Dinner", description: ""))
        try database.upsertPaymentRequests([request])
        let store = store(database, held: seal(as: other))

        await store.hydrate(chat)

        #expect(store.text(of: request)?.title == "Dinner")
        #expect(store.previewTitle(of: request.id, in: chat) == nil)
        #expect(store.collectionSubject(of: request.id, in: chat, copy: PaymentRequestCopy(displayCurrency: .usd, rates: [:])) != nil)
    }

    @Test("A chat holding only a sealed collection loads its seal on hydrate")
    func hydrateLoadsSealForCollection() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertPaymentRequests([collectionRequest(text: try seal(as: me).sealRequestText(title: "Dinner", description: ""))])
        let store = store(database, held: seal(as: other))

        await store.hydrate(chat)

        #expect(store.seal(for: chat) != nil)
    }

    @Test("A collection with no text reads as an empty title with no placeholder, and the chat list falls back to its subject")
    func untitledCollectionReadsEmpty() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let request = collectionRequest(text: nil)
        try database.upsertPaymentRequests([request])
        let store = store(database, held: nil)

        await store.hydrate(chat)

        #expect(PaymentRequestText.placeholderTitle(for: request) == nil)
        #expect(store.text(of: request)?.title == "")
        #expect(store.previewTitle(of: request.id, in: chat) == nil)
    }

    @Test("A collection's sealed title is still redacted until the seal opens")
    func sealedCollectionHasPlaceholderUntilOpen() throws {
        let request = collectionRequest(text: try seal(as: me).sealRequestText(title: "Dinner", description: ""))

        #expect(PaymentRequestText(request: request, seal: nil) == nil)
        #expect(PaymentRequestText.placeholderTitle(for: request) != nil)
    }
}
