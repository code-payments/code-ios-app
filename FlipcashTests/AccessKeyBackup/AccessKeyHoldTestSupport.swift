//
//  AccessKeyHoldTestSupport.swift
//  FlipcashTests
//

import Foundation
import FlipcashCore
@testable import Flipcash

/// Keeps Access Key holds and pending top-up flags in memory.
@MainActor
final class MemoryAccessKeyHoldStore: AccessKeyHoldStoring {
    var holds: [String: AccessKeyHold] = [:]
    var pendingTopUps: Set<Data> = []
    /// Full pending top-up records; a request here also counts as pending.
    var topUpRecords: [Data: CollectionFundingStore.PendingTopUp] = [:]

    /// When set, every hold read throws, as an unreadable store would.
    var failsReads = false

    func accessKeyHolds(account: String) throws -> [AccessKeyHold] {
        if failsReads { throw CocoaError(.fileReadCorruptFile) }
        return holds.values.filter { $0.account == account }.sorted { $0.start < $1.start }
    }

    func setAccessKeyHold(_ hold: AccessKeyHold) {
        holds["\(hold.account)|\(hold.requestID.hexEncodedString())"] = hold
    }

    func removeAccessKeyHold(account: String, requestID: Data) {
        holds["\(account)|\(requestID.hexEncodedString())"] = nil
    }

    func hasPendingTopUp(for requestID: PaymentRequestID) -> Bool {
        pendingTopUps.contains(requestID.data) || topUpRecords[requestID.data] != nil
    }

    func pendingTopUp(for requestID: PaymentRequestID) -> CollectionFundingStore.PendingTopUp? {
        topUpRecords[requestID.data]
    }

    func clearPendingTopUp(for requestID: PaymentRequestID) {
        pendingTopUps.remove(requestID.data)
        topUpRecords[requestID.data] = nil
    }
}

/// Answers hold resolve attempts and end-of-hold checks from settable values.
@MainActor
final class FakeAccessKeyHoldServer: AccessKeyHoldServing {
    var activityID: PublicKey?
    var status = AccessKeyHoldPaymentStatus(intentStatus: .ok, payerRecordPaid: false, requestState: .open)
    var statuses: [Data: AccessKeyHoldPaymentStatus] = [:]
    var feedItems: [AccessKeyFunding.FeedItem]? = []
    /// Raw quarks of holdings outside the top-up token; nil fails the read.
    var balanceResult: [UInt64]? = [0]
    /// Raw quarks held in the top-up token, read beside ``balanceResult``.
    var topUpQuarks: UInt64?
    /// Whether each feed read stopped at the page cap.
    var feedTruncated = false
    /// Runs inside each status call, as a request refresh that notifies the holds would.
    var onStatus: (() async -> Void)?
    private(set) var statusCalls = 0
    private(set) var feedCursors: [PublicKey?] = []
    private(set) var balanceCalls = 0

    func latestActivityID() -> PublicKey? { activityID }

    func paymentStatus(for requestID: PaymentRequestID) async -> AccessKeyHoldPaymentStatus {
        statusCalls += 1
        await onStatus?()
        return statuses[requestID.data] ?? status
    }

    /// Runs inside each feed read, before it answers.
    var onFeed: (() async -> Void)?

    func feed(after cursor: PublicKey?) async -> AccessKeyHoldFeed? {
        feedCursors.append(cursor)
        await onFeed?()
        return feedItems.map { AccessKeyHoldFeed(items: $0, cursorKnown: cursor != nil, isTruncated: feedTruncated) }
    }

    /// Runs inside each balances read, before it answers.
    var onBalances: (() async -> Void)?

    func balances() async -> [AccessKeyFunding.Balance]? {
        balanceCalls += 1
        await onBalances?()
        guard let balanceResult else { return nil }
        let others = balanceResult.map { AccessKeyFunding.Balance(quarks: $0, isTopUpToken: false) }
        return others + (topUpQuarks.map { [AccessKeyFunding.Balance(quarks: $0, isTopUpToken: true)] } ?? [])
    }

    var dollars: Decimal? = 0
    var failedOrders: Set<String> = []
    /// Runs inside each Dollars read, before it answers.
    var onDollars: (() async -> Void)?

    func dollarsBalance() async -> Decimal? {
        await onDollars?()
        return dollars
    }

    func topUpOrderFailed(orderID: String) async -> Bool {
        failedOrders.contains(orderID)
    }
}

/// Holds each injected sleep until the test wakes it.
@MainActor
final class ManualSleeper {
    private var waiting: [CheckedContinuation<Void, Never>] = []

    var pending: Int { waiting.count }

    func sleep(_ interval: TimeInterval) async {
        await withCheckedContinuation { waiting.append($0) }
    }

    /// Wakes every pending sleep and lets the woken tasks run.
    func wakeAll() async {
        await settleHoldTasks()
        let woken = waiting
        waiting.removeAll()
        woken.forEach { $0.resume() }
        await settleHoldTasks()
    }
}

/// Lets spawned main-actor tasks run to their next suspension.
@MainActor
func settleHoldTasks() async {
    for _ in 0..<50 { await Task.yield() }
}
