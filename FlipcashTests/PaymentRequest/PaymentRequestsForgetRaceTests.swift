//
//  PaymentRequestsForgetRaceTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import os
import Testing
import SharedCore
@testable import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// A stored read or seal load still running when the user leaves a chat must not put that chat's
/// requests or seal back, and two reads of the same chat share one database query.
@MainActor
@Suite("Payment requests: reads racing a forget")
struct PaymentRequestsForgetRaceTests {

    private let chat = ConversationID.test(1)
    private let requestID = PaymentRequestID(data: Data([1]))

    private static func seal() throws -> ChatSeal {
        try ChatSeal(
            cipher: DefaultChatCipher.shared,
            owner: KeyPair.generate()!,
            peerPublicKey: KeyPair.generate()!.publicKey,
            conversationID: ConversationID(data: Data(repeating: 0x07, count: 32)),
            selfUserID: UUID()
        )
    }

    private func request(encrypted: Bool = false) -> GroupPaymentRequest {
        GroupPaymentRequest(
            id: requestID,
            creator: UUID(),
            createdAt: .now,
            status: .open,
            closedAt: nil,
            version: 1,
            chatID: chat,
            split: .init(
                text: encrypted
                    ? .encrypted(scheme: 1, nonce: Data(repeating: 1, count: 24), ciphertext: Data([2]))
                    : .plaintext(title: "Dinner", description: ""),
                currency: "usd",
                endsAt: .now.addingTimeInterval(3600),
                shares: []
            )
        )
    }

    private func store(
        database: Database,
        openingSeal: @escaping PaymentRequests.OpeningSeal = { _ in nil },
        storedSeal: @escaping PaymentRequests.StoredSeal = { _ in nil },
        readCap: Duration = .zero
    ) -> PaymentRequests {
        PaymentRequests(
            getChatPage: { _, _, _ in [] },
            getRequest: { _ in throw ErrorGetPaymentRequest.unknown },
            openingSeal: openingSeal,
            storedSeal: storedSeal,
            database: database,
            prePaintReadCap: readCap
        )
    }

    @Test("A hydrateNow of a chat whose list-row hydrate is still running reads the rows before returning")
    func hydrateNowReadsDespiteHydrateInFlight() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertPaymentRequests([request()])
        let seal = try Self.seal()
        let store = store(database: database, openingSeal: { _ in seal }, readCap: .seconds(60))
        await store.loadSeal(for: chat)

        let release = await database.holdReads()
        let hydrating = Task { await store.hydrate(chat) }
        // Lets the hydrate start its read, which then waits behind the held connection.
        for _ in 0..<5 { await Task.yield() }
        release()
        // No suspension from here to the check, so the list-row hydrate can't merge its rows first.
        store.hydrateNow(chat)
        let painted = store.request(requestID)
        await hydrating.value

        #expect(painted != nil)
    }

    @Test("A hydrate in flight when the chat is forgotten drops its rows, and the next hydrate reads again")
    func hydrateDroppedAfterForget() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertPaymentRequests([request()])
        let store = store(database: database)

        let release = await database.holdReads()
        let hydrating = Task { await store.hydrate(chat) }
        // Lets the hydrate start its read, which then waits behind the held connection.
        for _ in 0..<5 { await Task.yield() }
        store.forget(conversations: [chat])
        release()
        await hydrating.value

        #expect(store.request(requestID) == nil)

        await store.hydrate(chat)
        #expect(store.request(requestID) != nil)
    }

    @Test("A hydrateNow in flight when the chat is forgotten drops its rows and seal")
    func hydrateNowDroppedAfterForget() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertPaymentRequests([request(encrypted: true)])
        let seal = try Self.seal()
        let gate = DispatchSemaphore(value: 0)
        defer { gate.signal() }
        let sealReads = OSAllocatedUnfairLock(initialState: 0)
        let store = store(database: database, storedSeal: { _ in
            _ = gate.wait(timeout: .now() + 5)
            sealReads.withLock { $0 += 1 }
            return seal
        })

        store.hydrateNow(chat)
        store.forget(conversations: [chat])
        gate.signal()
        try await waitUntil { sealReads.withLock { $0 } == 1 }
        // The read hands its result to the main actor right after the seal returns.
        try await Task.sleep(for: .milliseconds(100))

        #expect(store.request(requestID) == nil)
        #expect(store.seal(for: chat) == nil)

        await store.hydrate(chat)
        #expect(store.request(requestID) != nil)
    }

    @Test("A seal load in flight when the chat is forgotten doesn't install the seal")
    func loadSealDroppedAfterForget() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let pending = PendingSeal()
        let store = store(database: database, openingSeal: { _ in
            await withCheckedContinuation { pending.continuation = $0 }
        })

        let loading = Task { await store.loadSeal(for: chat) }
        try await waitUntil { pending.continuation != nil }
        store.forget(conversations: [chat])
        pending.continuation?.resume(returning: try Self.seal())
        await loading.value

        #expect(store.seal(for: chat) == nil)
    }

    @Test("A seal load still running when the chat is forgotten doesn't stop the next load")
    func loadSealAfterForgetStartsAfresh() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let pending = PendingSeal()
        let seal = try Self.seal()
        let store = store(database: database, openingSeal: { _ in
            if pending.continuation == nil {
                return await withCheckedContinuation { pending.continuation = $0 }
            }
            return seal
        })

        let stale = Task { await store.loadSeal(for: chat) }
        try await waitUntil { pending.continuation != nil }
        store.forget(conversations: [chat])
        await store.loadSeal(for: chat)
        let reloaded = store.seal(for: chat)
        pending.continuation?.resume(returning: nil)
        await stale.value

        #expect(reloaded != nil)
    }

    @Test("Two hydrates of the same chat share one stored read")
    func concurrentHydratesShareOneRead() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        try database.upsertPaymentRequests([request()])
        let store = store(database: database)
        let reads = OSAllocatedUnfairLock(initialState: 0)
        try database.reader.trace { @Sendable sql in
            if sql.contains(PaymentRequestTable.name) { reads.withLock { $0 += 1 } }
        }
        defer { try? database.reader.trace(nil) }

        let release = await database.holdReads()
        let first = Task { await store.hydrate(chat) }
        let second = Task { await store.hydrate(chat) }
        for _ in 0..<5 { await Task.yield() }
        release()
        await first.value
        await second.value

        #expect(store.request(requestID) != nil)
        #expect(reads.withLock { $0 } == 1)
    }

    @MainActor
    private final class PendingSeal {
        var continuation: CheckedContinuation<ChatSeal?, Never>?
    }
}
