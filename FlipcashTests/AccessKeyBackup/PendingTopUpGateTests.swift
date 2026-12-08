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
/// launch, or resumed or retried one, always does, and one an earlier launch left behind does while
/// its request is open, and while its request isn't stored unless Coinbase reads its order back as
/// failed. A foreground after a background, and a payment's result, read a counting record again.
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

    private static let orderedTopUp = CollectionFundingStore.PendingTopUp(
        orderRef: "order-1", amountUSD: 10, baselineUSD: 0, placedAt: now, authorized: true, orderID: "cb-1"
    )

    nonisolated private static func status(_ status: String, txHash: String? = nil) throws -> OnrampOrderStatusResponse {
        let hash = txHash.map { #""\#($0)""# } ?? "null"
        let json = #"{"order":{"status":"\#(status)","txHash":\#(hash)}}"#
        return try JSONDecoder().decode(OnrampOrderStatusResponse.self, from: Data(json.utf8))
    }

    /// Counts the lookups the gate starts and finishes.
    @MainActor
    private final class LookupProbe {
        var finished = 0
        /// The stores the coordinator reads weakly, kept alive for as long as the coordinator is.
        var retained: [AnyObject] = []
    }

    /// Waits until `condition` holds, failing the test at its time limit.
    private static func wait(until condition: () -> Bool) async {
        while !condition() { try? await Task.sleep(for: .milliseconds(5)) }
    }

    /// Lets the re-check a finished lookup asks for run.
    private static func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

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
    /// balance at the Groups root. `ordering` stands in for Coinbase.
    private func coordinator(
        _ funding: CollectionFundingStore,
        _ requests: PaymentRequests,
        ordering: MockOnrampOrdering = MockOnrampOrdering(),
        probe: LookupProbe = LookupProbe()
    ) -> AccessKeyBackupCoordinator {
        probe.retained = [funding, requests]
        let store = StoreDouble()
        store.record = .required
        let coordinator = AccessKeyBackupCoordinator(
            owner: Self.owner, store: store, startedInGroupMoney: true, now: { Self.now }
        )
        coordinator.hasPendingTopUpRecord = { [weak funding, weak requests, weak coordinator] in
            funding?.hasInFlightTopUp(
                standing: { requests?.standing(of: $0, at: Self.now) ?? .ended },
                orderFailed: {
                    let failed = await SessionCollectionTopUpper.orderFailed(orderID: $0, ordering: ordering, timeout: .seconds(5))
                    probe.finished += 1
                    return failed
                },
                onResolved: { coordinator?.topUpRecordDidResolve() }
            ) ?? false
        }
        coordinator.rereadTopUpRecord = { [weak funding] in funding?.rereadLeftovers() }
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        coordinator.serverBalanceDidLoad(holdings: [.init(mint: .usdf, quarks: 5_000_000)], startedAt: Self.now)
        return coordinator
    }

    /// An app foreground that follows a background.
    private func foregroundAfterBackground(_ coordinator: AccessKeyBackupCoordinator) {
        coordinator.appDidEnterBackground()
        coordinator.appDidBecomeActive()
    }

    /// Holds a Coinbase read open until the test lets it answer.
    @MainActor
    private final class ReadGate {
        private var continuation: CheckedContinuation<Void, Never>?
        private(set) var isWaiting = false

        func wait() async {
            isWaiting = true
            await withCheckedContinuation { continuation = $0 }
        }

        func open() {
            continuation?.resume()
            continuation = nil
        }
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

    @Test("A leftover record with no stored request, whose order Coinbase reads as failed, does not hold the prompt back",
          .timeLimit(.minutes(1)))
    func leftover_unknownRequest_failedOrder_presents() async {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.orderedTopUp, for: Self.requestID)
        let ordering = MockOnrampOrdering()
        ordering.orderStatusHandler = { _ in try Self.status("ONRAMP_ORDER_STATUS_FAILED") }

        let coordinator = coordinator(launch.fundingStore(), launch.paymentRequests(), ordering: ordering)
        #expect(!coordinator.isPresenting)

        await Self.wait { coordinator.isPresenting }
        #expect(ordering.orderStatusCalls == ["cb-1"])
    }

    @Test("A leftover record with no stored request, whose order was delivered, holds the prompt back",
          .timeLimit(.minutes(1)))
    func leftover_unknownRequest_deliveredOrder_blocks() async {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.orderedTopUp, for: Self.requestID)
        let ordering = MockOnrampOrdering()
        ordering.orderStatusHandler = { _ in try Self.status("ONRAMP_ORDER_STATUS_COMPLETED", txHash: "sig") }
        let probe = LookupProbe()

        let coordinator = coordinator(launch.fundingStore(), launch.paymentRequests(), ordering: ordering, probe: probe)
        await Self.wait { probe.finished == 1 }
        await Self.settle()

        #expect(ordering.orderStatusCalls == ["cb-1"])
        #expect(!coordinator.isPresenting)
    }

    @Test("A leftover record with no stored request, whose order is still processing, holds the prompt back",
          .timeLimit(.minutes(1)))
    func leftover_unknownRequest_nonTerminalOrder_blocks() async {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.orderedTopUp, for: Self.requestID)
        let ordering = MockOnrampOrdering()
        ordering.orderStatusHandler = { _ in try Self.status("ONRAMP_ORDER_STATUS_PROCESSING") }
        let probe = LookupProbe()

        let coordinator = coordinator(launch.fundingStore(), launch.paymentRequests(), ordering: ordering, probe: probe)
        await Self.wait { probe.finished == 1 }
        await Self.settle()

        #expect(!coordinator.isPresenting)
    }

    @Test("A leftover record with no stored request and no order id holds the prompt back without a lookup")
    func leftover_unknownRequest_noOrderID_blocks() async {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.topUp, for: Self.requestID)
        let ordering = MockOnrampOrdering()
        ordering.orderStatusHandler = { _ in try Self.status("ONRAMP_ORDER_STATUS_FAILED") }
        let probe = LookupProbe()

        let coordinator = coordinator(launch.fundingStore(), launch.paymentRequests(), ordering: ordering, probe: probe)
        await Self.settle()

        #expect(ordering.orderStatusCalls.isEmpty)
        #expect(probe.finished == 0)
        #expect(!coordinator.isPresenting)
    }

    @Test("A leftover record with no stored request, whose order can't be read, holds the prompt back",
          .timeLimit(.minutes(1)))
    func leftover_unknownRequest_unreadableOrder_blocks() async {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.orderedTopUp, for: Self.requestID)
        let ordering = MockOnrampOrdering()
        ordering.orderStatusHandler = { _ in throw Coinbase.Error.badStatus(code: 404, body: Data()) }
        let probe = LookupProbe()

        let coordinator = coordinator(launch.fundingStore(), launch.paymentRequests(), ordering: ordering, probe: probe)
        await Self.wait { probe.finished == 1 }
        await Self.settle()

        #expect(ordering.orderStatusCalls == ["cb-1"])
        #expect(!coordinator.isPresenting)
    }

    @Test("A leftover record whose request is stored never reads its order")
    func leftover_storedRequest_noLookup() async throws {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.orderedTopUp, for: Self.requestID)
        try launch.database.upsertPaymentRequests([Self.request(status: .closed)])
        let ordering = MockOnrampOrdering()

        let coordinator = coordinator(launch.fundingStore(), launch.paymentRequests(), ordering: ordering)
        await Self.settle()

        #expect(ordering.orderStatusCalls.isEmpty)
        #expect(coordinator.isPresenting)
    }

    // MARK: - Foreground re-read

    @Test("A foreground after a background reads a leftover record's order again and presents once it failed",
          .timeLimit(.minutes(1)))
    func foreground_rereadsOrder_presentsOnceFailed() async {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.orderedTopUp, for: Self.requestID)
        let ordering = MockOnrampOrdering()
        ordering.orderStatusHandler = { _ in try Self.status("ONRAMP_ORDER_STATUS_PROCESSING") }
        let probe = LookupProbe()
        let coordinator = coordinator(launch.fundingStore(), launch.paymentRequests(), ordering: ordering, probe: probe)
        await Self.wait { probe.finished == 1 }
        await Self.settle()
        #expect(!coordinator.isPresenting)

        ordering.orderStatusHandler = { _ in try Self.status("ONRAMP_ORDER_STATUS_FAILED") }
        foregroundAfterBackground(coordinator)
        await Self.wait { coordinator.isPresenting }

        #expect(ordering.orderStatusCalls == ["cb-1", "cb-1"])
    }

    @Test("A foreground whose re-read fails keeps the record counting, and the next foreground reads again",
          .timeLimit(.minutes(1)))
    func foreground_failedRead_keepsCounting() async {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.orderedTopUp, for: Self.requestID)
        let ordering = MockOnrampOrdering()
        ordering.orderStatusHandler = { _ in throw Coinbase.Error.badStatus(code: 500, body: Data()) }
        let probe = LookupProbe()
        let coordinator = coordinator(launch.fundingStore(), launch.paymentRequests(), ordering: ordering, probe: probe)
        await Self.wait { probe.finished == 1 }
        await Self.settle()

        foregroundAfterBackground(coordinator)
        await Self.wait { probe.finished == 2 }
        await Self.settle()
        #expect(!coordinator.isPresenting)

        ordering.orderStatusHandler = { _ in try Self.status("ONRAMP_ORDER_STATUS_FAILED") }
        foregroundAfterBackground(coordinator)
        await Self.wait { coordinator.isPresenting }
        #expect(ordering.orderStatusCalls.count == 3)
    }

    @Test("A foreground with no background before it does not read the record again",
          .timeLimit(.minutes(1)))
    func foreground_withoutBackground_noReread() async {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.orderedTopUp, for: Self.requestID)
        let ordering = MockOnrampOrdering()
        ordering.orderStatusHandler = { _ in try Self.status("ONRAMP_ORDER_STATUS_PROCESSING") }
        let probe = LookupProbe()
        let coordinator = coordinator(launch.fundingStore(), launch.paymentRequests(), ordering: ordering, probe: probe)
        await Self.wait { probe.finished == 1 }
        await Self.settle()

        coordinator.appDidBecomeActive()
        await Self.settle()

        #expect(ordering.orderStatusCalls == ["cb-1"])
    }

    @Test("A foreground while a payment is in flight does not read the record again",
          .timeLimit(.minutes(1)))
    func foreground_paymentInFlight_noReread() async {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.orderedTopUp, for: Self.requestID)
        let ordering = MockOnrampOrdering()
        ordering.orderStatusHandler = { _ in try Self.status("ONRAMP_ORDER_STATUS_PROCESSING") }
        let probe = LookupProbe()
        let coordinator = coordinator(launch.fundingStore(), launch.paymentRequests(), ordering: ordering, probe: probe)
        await Self.wait { probe.finished == 1 }
        await Self.settle()

        coordinator.paymentDidStart()
        foregroundAfterBackground(coordinator)
        await Self.settle()

        #expect(ordering.orderStatusCalls == ["cb-1"])
    }

    @Test("A read that comes back after the record was written again is dropped",
          .timeLimit(.minutes(1)))
    func foreground_readAfterRewrite_isDropped() async {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.orderedTopUp, for: Self.requestID)
        let ordering = MockOnrampOrdering()
        ordering.orderStatusHandler = { _ in try Self.status("ONRAMP_ORDER_STATUS_PROCESSING") }
        let probe = LookupProbe()
        let funding = launch.fundingStore()
        let coordinator = coordinator(funding, launch.paymentRequests(), ordering: ordering, probe: probe)
        await Self.wait { probe.finished == 1 }
        await Self.settle()

        let gate = ReadGate()
        ordering.orderStatusHandler = { _ in
            await gate.wait()
            return try Self.status("ONRAMP_ORDER_STATUS_FAILED")
        }
        foregroundAfterBackground(coordinator)
        await Self.wait { gate.isWaiting }

        funding.setPendingTopUp(Self.orderedTopUp, for: Self.requestID)
        gate.open()
        await Self.wait { probe.finished == 2 }
        await Self.settle()

        #expect(!coordinator.isPresenting)
    }

    @Test("After a payment, a leftover record whose order Coinbase now reads as failed no longer holds the prompt back",
          .timeLimit(.minutes(1)))
    func afterPayment_rereadsOrder_presentsOnceFailed() async {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.orderedTopUp, for: Self.requestID)
        let ordering = MockOnrampOrdering()
        ordering.orderStatusHandler = { _ in try Self.status("ONRAMP_ORDER_STATUS_PROCESSING") }
        let probe = LookupProbe()
        let coordinator = coordinator(launch.fundingStore(), launch.paymentRequests(), ordering: ordering, probe: probe)
        await Self.wait { probe.finished == 1 }
        await Self.settle()

        ordering.orderStatusHandler = { _ in try Self.status("ONRAMP_ORDER_STATUS_FAILED") }
        coordinator.paymentDidStart()
        coordinator.paymentDidEnd()
        coordinator.serverBalanceDidLoad(holdings: [.init(mint: .usdf, quarks: 5_000_000)], startedAt: Self.now.addingTimeInterval(1))
        await Self.wait { coordinator.isPresenting }

        #expect(ordering.orderStatusCalls == ["cb-1", "cb-1"])
    }

    // MARK: - Live records

    @Test("A leftover record this launch resumed holds the prompt back with no lookup, even when its request ended",
          .timeLimit(.minutes(1)))
    func resumedRecord_endedRequest_blocksWithoutLookup() async throws {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.orderedTopUp, for: Self.requestID)
        try launch.database.upsertPaymentRequests([Self.request(status: .closed)])
        let ordering = MockOnrampOrdering()
        let funding = launch.fundingStore()
        funding.markTopUpLive(for: Self.requestID)

        let coordinator = coordinator(funding, launch.paymentRequests(), ordering: ordering)
        foregroundAfterBackground(coordinator)
        await Self.settle()

        #expect(!coordinator.isPresenting)
        #expect(ordering.orderStatusCalls.isEmpty)
    }

    @Test("A live record with no stored request is never read back from Coinbase")
    func liveRecord_unknownRequest_noLookup() async {
        let launch = Launch()
        let funding = launch.fundingStore()
        funding.setPendingTopUp(Self.orderedTopUp, for: Self.requestID)
        let ordering = MockOnrampOrdering()
        ordering.orderStatusHandler = { _ in try Self.status("ONRAMP_ORDER_STATUS_FAILED") }

        let coordinator = coordinator(funding, launch.paymentRequests(), ordering: ordering)
        foregroundAfterBackground(coordinator)
        await Self.settle()

        #expect(!coordinator.isPresenting)
        #expect(ordering.orderStatusCalls.isEmpty)
    }

    @Test("After a payment, a leftover record whose request has ended no longer holds the prompt back")
    func afterPayment_endedRequestLeftover_presents() throws {
        let launch = Launch()
        launch.fundingStore().setPendingTopUp(Self.topUp, for: Self.requestID)
        try launch.database.upsertPaymentRequests([Self.request(status: .open)])
        let requests = launch.paymentRequests()
        let coordinator = coordinator(launch.fundingStore(), requests)
        #expect(!coordinator.isPresenting)

        requests.ingest([Self.request(status: .closed, version: 2)])
        coordinator.paymentDidStart()
        coordinator.paymentDidEnd()
        coordinator.serverBalanceDidLoad(holdings: [.init(mint: .usdf, quarks: 5_000_000)], startedAt: Self.now.addingTimeInterval(1))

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
        #expect(requests.standing(of: Self.requestID, at: Self.now) == .open)

        requests.ingest([Self.request(status: .closed, version: 2)])
        #expect(requests.standing(of: Self.requestID, at: Self.now) == .ended)
    }
}
