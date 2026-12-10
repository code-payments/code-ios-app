//
//  PaymentRequestSealPreloadTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import os
import SharedCore
import Testing
@testable import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// The chat list's read of a group's stored requests also loads the seal the chat key kept on the
/// device opens, so a sealed title is known before the chat's first paint.
@MainActor
@Suite("Payment requests: seal preload")
struct PaymentRequestSealPreloadTests {

    private let chat = ConversationID.test(1)
    private let creator = UUID()

    private func seal(as userID: UUID) -> ChatSeal {
        ChatSeal(cipher: DefaultChatCipher.shared, groupKey: Data(repeating: 9, count: 32), conversationID: chat, selfUserID: userID)
    }

    private func request(_ text: GroupPaymentRequest.Text) -> GroupPaymentRequest {
        GroupPaymentRequest(
            id: PaymentRequestID(data: Data([1])),
            creator: creator,
            createdAt: .now,
            status: .open,
            closedAt: nil,
            version: 1,
            chatID: chat,
            split: .init(text: text, currency: "usd", endsAt: .now.addingTimeInterval(86_400), shares: [])
        )
    }

    private func store(_ database: Database, storedSeal: @escaping PaymentRequests.StoredSeal) -> PaymentRequests {
        PaymentRequests(
            getChatPage: { _, _, _ in [] },
            getRequest: { _ in throw ErrorGetPaymentRequest.unknown },
            storedSeal: storedSeal,
            database: database
        )
    }

    @Test("The list's hydrate of a group with a sealed request loads the seal kept on the device")
    func hydrate_loadsStoredSeal() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertPaymentRequests([request(try seal(as: creator).sealRequestText(title: "Dinner", description: ""))])
        let held = seal(as: UUID())
        let store = store(database, storedSeal: { _ in held })

        await store.hydrate(chat)

        #expect(store.seal(for: chat) != nil)
    }

    @Test("A hydrated group whose key reached the device after its first hydrate loads the seal on the next one")
    func hydrate_hydratedChat_loadsLateStoredSeal() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertPaymentRequests([request(try seal(as: creator).sealRequestText(title: "Dinner", description: ""))])
        let held = seal(as: UUID())
        let onDevice = OSAllocatedUnfairLock(initialState: false)
        let store = store(database, storedSeal: { _ in onDevice.withLock { $0 } ? held : nil })

        await store.hydrate(chat)
        #expect(store.seal(for: chat) == nil)

        onDevice.withLock { $0 = true }
        await store.hydrate(chat)
        #expect(store.seal(for: chat) != nil)
    }

    @Test("A group with no sealed request doesn't read a seal into memory")
    func hydrate_plaintextOnly_skipsSeal() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertPaymentRequests([request(.plaintext(title: "Dinner", description: ""))])
        let lookups = OSAllocatedUnfairLock(initialState: 0)
        let held = seal(as: UUID())
        let store = store(database, storedSeal: { _ in lookups.withLock { $0 += 1 }; return held })

        await store.hydrate(chat)
        await store.hydrate(chat)

        #expect(lookups.withLock { $0 } == 0)
        #expect(store.seal(for: chat) == nil)
    }

    @Test("A seal loaded by a hydrate is dropped when the chat is forgotten")
    func forget_dropsPreloadedSeal() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertPaymentRequests([request(try seal(as: creator).sealRequestText(title: "Dinner", description: ""))])
        let held = seal(as: UUID())
        let store = store(database, storedSeal: { _ in held })
        await store.hydrate(chat)

        store.forget(conversations: [chat])

        #expect(store.seal(for: chat) == nil)
    }

    @Test("A chat forgotten while its hydrate reads the seal doesn't get the seal back")
    func forget_duringHydrate_dropsSeal() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertPaymentRequests([request(try seal(as: creator).sealRequestText(title: "Dinner", description: ""))])
        let held = seal(as: UUID())
        let reading = OSAllocatedUnfairLock(initialState: false)
        let gate = DispatchSemaphore(value: 0)
        let store = store(database, storedSeal: { _ in
            reading.withLock { $0 = true }
            _ = gate.wait(timeout: .now() + 2)
            return held
        })

        let hydrating = Task { await store.hydrate(chat) }
        let deadline = ContinuousClock.now + .seconds(2)
        while !reading.withLock({ $0 }), ContinuousClock.now < deadline {
            try await Task.sleep(for: .milliseconds(5))
        }
        try #require(reading.withLock { $0 })
        store.forget(conversations: [chat])
        gate.signal()
        await hydrating.value

        #expect(store.seal(for: chat) == nil)
    }

    // MARK: - Placeholder title

    @Test("Sealing adds the AEAD tag the placeholder subtracts", arguments: ["Dinner", String(repeating: "a", count: 200)])
    func sealOverhead_matchesCipher(title: String) throws {
        guard case .encrypted(_, _, let ciphertext) = try seal(as: creator).sealRequestText(title: title, description: "") else {
            Issue.record("expected sealed text")
            return
        }
        // The title's field tag, its varint length, then its bytes.
        let encoded = 1 + (title.utf8.count < 128 ? 1 : 2) + title.utf8.count
        #expect(ciphertext.count - encoded == PaymentRequestText.sealOverhead)
    }

    @Test(
        "A sealed one-byte-per-character title's placeholder is as long as the title",
        arguments: ["Dinner", "Dinner at the place by the river, drinks and the cab home after"]
    )
    func placeholder_matchesTitleLength(title: String) throws {
        let sealed = request(try seal(as: creator).sealRequestText(title: title, description: ""))

        let placeholder = try #require(PaymentRequestText.placeholderTitle(for: sealed))

        #expect(placeholder.count == title.count)
    }

    @Test("A description seals as its own field after the title's")
    func sealedText_coversTitleAndDescription() throws {
        guard case .encrypted(_, _, let ciphertext) = try seal(as: creator).sealRequestText(title: "Dinner", description: "Tip included") else {
            Issue.record("expected sealed text")
            return
        }
        // Each field is its tag, its varint length, then its bytes; nothing pads the text.
        #expect(ciphertext.count == (2 + 6) + (2 + 12) + PaymentRequestText.sealOverhead)
    }

    @Test(
        "A sealed title that may be one line of a multi-byte script, or carries a description, gets a one-line placeholder",
        arguments: [
            ("Ужин в ресторане", ""),
            ("週末の焼肉パーティー", ""),
            ("Pizza 🍕🍺🎉🥳🎂🍰", ""),
            ("Ужин в кафе у реки", ""),
            ("Dinner at Luigi's", "Tip included"),
        ]
    )
    func placeholder_ambiguousLength_staysOneLine(title: String, description: String) throws {
        let sealed = request(try seal(as: creator).sealRequestText(title: title, description: description))

        let placeholder = try #require(PaymentRequestText.placeholderTitle(for: sealed))

        #expect(placeholder.count == PaymentRequestText.oneLinePlaceholderLength)
    }

    @Test("A sealed title longer than a line of any script gets a placeholder as long as its bytes")
    func placeholder_pastOneLine_matchesBytes() throws {
        let title = "Weekend groceries at the farmers market downtown"
        let sealed = request(try seal(as: creator).sealRequestText(title: title, description: ""))

        let placeholder = try #require(PaymentRequestText.placeholderTitle(for: sealed))

        #expect(title.utf8.count > PaymentRequestText.oneLineTextBytes)
        #expect(placeholder.count == title.utf8.count)
    }

    @Test("A plaintext title has no placeholder")
    func placeholder_plaintext_isNil() {
        #expect(PaymentRequestText.placeholderTitle(for: request(.plaintext(title: "Dinner", description: ""))) == nil)
    }
}
