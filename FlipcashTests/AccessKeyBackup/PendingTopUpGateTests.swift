//
//  PendingTopUpGateTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// Whether a pending top-up record holds the Access Key prompt back: one a payment wrote this
/// launch always does, and one an earlier launch left behind does only while its request is open.
@Suite("Access Key prompt and pending top-up records")
@MainActor
struct PendingTopUpGateTests {

    private static let owner = PublicKey.mock
    private static let now = Date(timeIntervalSince1970: 1_800_000_000)
    private static let requestID = PaymentRequestID(data: Data([0xAB, 0x01]))
    private static let chat = ConversationID.test(1)

    private static func request(
        status: GroupPaymentRequest.Status = .open,
        version: UInt64 = 1,
        endsAt: Date? = nil
    ) -> GroupPaymentRequest {
        GroupPaymentRequest(
            id: requestID,
            creator: UUID(),
            createdAt: now,
            status: status,
            closedAt: nil,
            version: version,
            chatID: chat,
            split: nil,
            collection: .init(
                text: nil,
                currency: "usd",
                endsAt: endsAt,
                paymentAmount: .fixed(.init(nativeAmount: 10))
            )
        )
    }

    private static let topUp = CollectionFundingStore.PendingTopUp(
        orderRef: "order-1", amountUSD: 10, baselineUSD: 0, placedAt: now, authorized: true
    )

    @MainActor
    private struct Launch {
        let defaults: UserDefaults
        let userID = UUID()
        let database: Database

        init(database: Database = .mock) {
            self.defaults = UserDefaults(suiteName: "PendingTopUpGateTests.\(UUID().uuidString)")!
            self.database = database
        }

        func fundingStore() -> CollectionFundingStore {
            CollectionFundingStore(userID: userID, defaults: defaults)
        }

        /// A launch's request store, empty until a chat loads, as at a cold start.
        func paymentRequests() -> PaymentRequests {
            PaymentRequests(
                getChatPage: { _, _, _ in [] },
                getRequest: { _ in throw ErrorGetPaymentRequest.unknown },
                database: database
            )
        }
    }

    /// The coordinator wired as `SessionAuthenticator` wires it, holding the prompt on a funded
    /// balance at the Groups root.
    private func coordinator(_ funding: CollectionFundingStore, _ requests: PaymentRequests) -> AccessKeyBackupCoordinator {
        let store = StoreDouble()
        store.record = .required
        let coordinator = AccessKeyBackupCoordinator(
            owner: Self.owner, store: store, startedInGroupMoney: true, now: { Self.now }
        )
        coordinator.hasPendingTopUpRecord = { [weak funding, weak requests] in
            funding?.hasInFlightTopUp { requests?.isOpen($0, at: Self.now) ?? false } ?? false
        }
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        coordinator.serverBalanceDidLoad(holdings: [.init(mint: .usdf, quarks: 5_000_000)], startedAt: Self.now)
        return coordinator
    }

    private final class StoreDouble: AccessKeyBackupStoring {
        var record: AccessKeyBackupRecord?
        func record(for owner: PublicKey) throws -> AccessKeyBackupRecord? { record }
        func setRecord(_ record: AccessKeyBackupRecord, for owner: PublicKey) -> Bool {
            self.record = record
            return true
        }
    }

    // MARK: - Cold start

    @Test("A record left by an earlier launch, with no open request, does not hold the prompt back")
    func leftover_noOpenRequest_presents() throws {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.topUp, for: Self.requestID)
        try launch.database.upsertPaymentRequests([Self.request(status: .closed)])

        let relaunched = launch.fundingStore()
        let coordinator = coordinator(relaunched, launch.paymentRequests())

        #expect(coordinator.isPresenting)
        #expect(relaunched.pendingTopUp(for: Self.requestID) == Self.topUp)
    }

    @Test("A record left by an earlier launch, with its request still open, holds the prompt back")
    func leftover_openRequest_blocks() throws {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.topUp, for: Self.requestID)
        try launch.database.upsertPaymentRequests([Self.request(status: .open)])

        let coordinator = coordinator(launch.fundingStore(), launch.paymentRequests())

        #expect(!coordinator.isPresenting)
    }

    @Test("A leftover record whose request ended on the clock does not hold the prompt back")
    func leftover_expiredRequest_presents() throws {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.topUp, for: Self.requestID)
        try launch.database.upsertPaymentRequests([Self.request(status: .open, endsAt: Self.now.addingTimeInterval(-1))])

        let coordinator = coordinator(launch.fundingStore(), launch.paymentRequests())

        #expect(coordinator.isPresenting)
    }

    @Test("A leftover record with no stored request counts as no open request")
    func leftover_unknownRequest_presents() {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.topUp, for: Self.requestID)

        let coordinator = coordinator(launch.fundingStore(), launch.paymentRequests())

        #expect(coordinator.isPresenting)
    }

    // MARK: - Running session

    @Test("A record written this launch holds the prompt back even when its request has ended")
    func liveRecord_endedRequest_blocks() throws {
        let launch = Launch()
        try launch.database.upsertPaymentRequests([Self.request(status: .closed)])

        let funding = launch.fundingStore()
        funding.setPendingTopUp(Self.topUp, for: Self.requestID)
        let coordinator = coordinator(funding, launch.paymentRequests())

        #expect(!coordinator.isPresenting)
    }

    @Test("A leftover record written again this launch holds the prompt back even when its request has ended")
    func leftover_rewrittenThisLaunch_blocks() throws {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.topUp, for: Self.requestID)
        try launch.database.upsertPaymentRequests([Self.request(status: .closed)])

        let relaunched = launch.fundingStore()
        relaunched.setPendingTopUp(Self.topUp, for: Self.requestID)
        let coordinator = coordinator(relaunched, launch.paymentRequests())

        #expect(!coordinator.isPresenting)
    }

    @Test("A request the held copy reads as open counts before anything is stored")
    func heldCopy_isRead() {
        let launch = Launch()
        let requests = launch.paymentRequests()
        requests.ingest([Self.request(status: .open)])
        #expect(requests.isOpen(Self.requestID, at: Self.now))

        requests.ingest([Self.request(status: .closed, version: 2)])
        #expect(!requests.isOpen(Self.requestID, at: Self.now))
    }
}
