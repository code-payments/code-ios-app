//
//  WithdrawV2SubmissionTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

// MARK: - Fixtures -

private enum Funds {

    static let jeffy = PublicKey.usdc.base58
    static let speck = PublicKey.mock.base58
    static let destination = PublicKey.generate()!

    /// `dollars` and `others` in USD micros at the 1% default sell fee and a $0.25 fee unless given.
    static func usd(dollars: Int64, others: [(String, Int64)] = [], feeMicros: Int64 = 250_000) -> WithdrawEntryFunds {
        WithdrawEntryFunds(
            currency: .usd,
            rate: .oneToOne,
            balances: [CollectionFundingBalance(id: WithdrawEntryFunds.dollarsID, fiatMicros: dollars, sellFeeBps: 0)]
                + others.map { CollectionFundingBalance(id: $0.0, fiatMicros: $0.1, sellFeeBps: 100) },
            feeMicros: feeMicros,
            names: [jeffy: "Jeffy", speck: "Speck"]
        )
    }

    static let dollarsOnly = usd(dollars: 20_000_000)
    /// $4.00 of Dollars, then $6.060606 of Jeffy for a $10.00 send.
    static let mixed = usd(dollars: 4_000_000, others: [(jeffy, 20_000_000)])
    /// `mixed` once its Jeffy sell delivered $6.00.
    static let mixedDelivered = usd(dollars: 10_000_000, others: [(jeffy, 13_939_394)])
    /// No Dollars, $3.00 of Speck and $20.00 of Jeffy: two sells, Speck first.
    static let twoSells = usd(dollars: 0, others: [(speck, 3_000_000), (jeffy, 20_000_000)])
}

private func plan(_ funds: WithdrawEntryFunds, _ amountMicros: Int64 = 10_000_000) throws -> WithdrawFundingPlan {
    let plan = try #require(funds.plan(amountMicros: amountMicros))
    try #require(plan.status == .ok)
    return plan
}

/// The wall clock the coordinator reads.
@MainActor
private final class Wall {
    var date = Date(timeIntervalSince1970: 1_800_000_000)
}

/// Records each call in order and answers from scripted states, the server's swaps keyed by id.
@MainActor
private final class FakeTransport: WithdrawTransport {

    enum Call: Hashable { case send, sell, wait, refresh }

    var events: [String] = []
    /// Each refresh answers the first entry and drops it while more than one remains.
    var funds: [WithdrawEntryFunds]
    var refreshError: Error?
    var sells: [(source: String, micros: Int64, swapID: SwapId, fundingIntentID: PublicKey)] = []
    var sends: [(amountMicros: Int64, destination: PublicKey, swapID: SwapId, fundingIntentID: PublicKey)] = []
    var funded: [(swapID: SwapId, fundingIntentID: PublicKey)] = []
    /// What `state(of:)` answers per swap id; missing means the server has no such swap.
    var serverStates: [SwapId: SwapState] = [:]
    var stateError: Error?
    var pending: [PendingCollectionSwap] = []
    /// What `waitForTerminalState` answers per swap id; `.finalized` when unset.
    var waitResults: [SwapId: SwapState] = [:]
    /// Makes waits answer `.failed`: for every swap, or only for sends.
    var failWaits: FailWaits = .none
    enum FailWaits { case none, sends, all }
    /// One-shot errors a sell throws, by source.
    var sellErrors: [String: Error] = [:]
    var sendError: Error?
    var sentFees: [Int64] = []
    /// Whether a send call records its swap on the server before it answers or hangs.
    var sendLands = true
    /// Calls that never answer and ignore cancellation, as a stalled stream does.
    var unanswered: Set<Call> = []
    /// Holds the send until the test resumes it.
    var holdSend = false
    var heldSend: CheckedContinuation<Void, Never>?
    var reports: [(error: Error, metadata: [String: String])] = []
    var tracked: [(amountMicros: Int64, successful: Bool)] = []
    /// Whether every sell and send call found its ids already kept.
    var idsKeptBeforeCalls = true
    weak var store: WithdrawSubmissionStore?

    init(funds: [WithdrawEntryFunds]) {
        self.funds = funds
    }

    private func hangIfUnanswered(_ call: Call) async {
        guard unanswered.contains(call) else { return }
        await Task { try? await Task.sleep(for: .seconds(5)) }.value
    }

    private func name(_ source: String) -> String {
        switch source {
        case Funds.jeffy: "jeffy"
        case Funds.speck: "speck"
        default: String(source.prefix(4))
        }
    }

    func refreshedFunds() async throws -> WithdrawEntryFunds {
        events.append("refresh")
        await hangIfUnanswered(.refresh)
        if let refreshError { throw refreshError }
        let answer = funds[0]
        if funds.count > 1 { funds.removeFirst() }
        return answer
    }

    func sell(source: PublicKey, micros: Int64, currency: CurrencyCode, swapID: SwapId, fundingIntentID: PublicKey) async throws {
        events.append("sell \(name(source.base58))")
        if store?.attempt?.sells.contains(where: { $0.ids.swap == swapID && $0.ids.fundingIntent == fundingIntentID }) != true {
            idsKeptBeforeCalls = false
        }
        sells.append((source.base58, micros, swapID, fundingIntentID))
        if let error = sellErrors.removeValue(forKey: source.base58) { throw error }
        serverStates[swapID] = .funding
        await hangIfUnanswered(.sell)
    }

    func send(amountMicros: Int64, feeMicros: Int64, currency: CurrencyCode, destination: PublicKey, swapID: SwapId, fundingIntentID: PublicKey) async throws {
        events.append("send")
        sentFees.append(feeMicros)
        let kept = store?.attempt?.send?.ids
        if kept?.swap != swapID || kept?.fundingIntent != fundingIntentID {
            idsKeptBeforeCalls = false
        }
        sends.append((amountMicros, destination, swapID, fundingIntentID))
        if let sendError { throw sendError }
        if sendLands { serverStates[swapID] = .funding }
        if holdSend {
            await withCheckedContinuation { heldSend = $0 }
        }
        await hangIfUnanswered(.send)
    }

    func pendingSwaps() async throws -> [PendingCollectionSwap] {
        events.append("pending")
        return pending
    }

    func fund(_ pending: PendingCollectionSwap, fundingIntentID: PublicKey, currency: CurrencyCode) async throws {
        events.append("fund")
        funded.append((pending.swapID, fundingIntentID))
        serverStates[pending.swapID] = .funding
    }

    func state(of swapID: SwapId) async throws -> SwapState? {
        events.append("state")
        if let stateError { throw stateError }
        return serverStates[swapID]
    }

    func waitForTerminalState(of swapID: SwapId) async throws -> SwapState {
        events.append("wait")
        await hangIfUnanswered(.wait)
        let isSend = sends.contains { $0.swapID == swapID }
        let result: SwapState
        switch failWaits {
        case .all: result = .failed
        case .sends where isSend: result = .failed
        default: result = waitResults[swapID] ?? .finalized
        }
        serverStates[swapID] = result
        return result
    }

    func reportFailure(_ error: Error, metadata: [String: String]) {
        reports.append((error, metadata))
    }

    func trackWithdrawal(amountMicros: Int64, currency: CurrencyCode?, successful: Bool, error: Error?) {
        tracked.append((amountMicros, successful))
    }

    /// The calls that start or fund a swap.
    var moneyCalls: [String] {
        events.filter { $0.hasPrefix("sell") || $0 == "send" || $0 == "fund" || $0 == "pending" }
    }
}

private struct Rig {
    let transport: FakeTransport
    let store: WithdrawSubmissionStore
    let wall: Wall
    let coordinator: WithdrawSubmissionCoordinator

    @MainActor
    init(funds: [WithdrawEntryFunds], store: WithdrawSubmissionStore? = nil, callTimeout: Duration = .milliseconds(150)) {
        transport = FakeTransport(funds: funds)
        self.store = store ?? WithdrawSubmissionStore(
            userID: UserID(),
            defaults: UserDefaults(suiteName: "WithdrawV2SubmissionTests.\(UUID().uuidString)")!
        )
        transport.store = self.store
        wall = Wall()
        let wall = wall
        coordinator = WithdrawSubmissionCoordinator(
            transport: transport,
            store: self.store,
            timing: .init(
                callTimeout: callTimeout,
                waitTimeout: .milliseconds(150),
                deliveryChecks: 3,
                deliveryInterval: .zero,
                stillProcessingAfter: 30,
                sendLandingWindow: 120
            ),
            now: { wall.date },
            sleep: { _ in }
        )
    }

    @MainActor
    func submit(_ plan: WithdrawFundingPlan) async {
        await coordinator.submit(plan: plan, address: Funds.destination)
    }
}

// MARK: - Tests -

@MainActor
@Suite("Withdraw v2 submission")
struct WithdrawV2SubmissionTests {

    // MARK: Success

    @Test("Dollars alone send once, wait for finality, and report one success")
    func dollarsOnly() async throws {
        let rig = Rig(funds: [Funds.dollarsOnly])

        await rig.submit(try plan(Funds.dollarsOnly))

        #expect(rig.transport.events == ["refresh", "send", "wait"])
        #expect(rig.coordinator.state == .succeeded(WithdrawReceipt(
            receiveMicros: 9_750_000,
            usdcMicros: 9_750_000,
            currency: .usd,
            destination: Funds.destination.base58,
            celebrate: true
        )))
        #expect(rig.transport.sends.map(\.amountMicros) == [10_000_000])
        #expect(rig.transport.tracked.map(\.successful) == [true])
        #expect(rig.transport.idsKeptBeforeCalls)
        #expect(rig.store.attempt == nil)
    }

    @Test("Sells run one at a time, each waited on, before the send")
    func sellsInOrder() async throws {
        let delivered = Funds.usd(dollars: 10_000_000, others: [(Funds.jeffy, 12_898_989)])
        let rig = Rig(funds: [Funds.twoSells, delivered])

        await rig.submit(try plan(Funds.twoSells))

        #expect(rig.transport.events == [
            "refresh",
            "sell speck", "wait",
            "sell jeffy", "wait",
            "refresh",
            "send", "wait",
        ])
        #expect(rig.transport.idsKeptBeforeCalls)
        guard case .succeeded = rig.coordinator.state else {
            Issue.record("Expected success, got \(rig.coordinator.state)")
            return
        }
    }

    @Test("The send waits until the refreshed Dollars cover the amount")
    func deliveryWait() async throws {
        let rig = Rig(funds: [Funds.mixed, Funds.mixed, Funds.mixedDelivered])

        await rig.submit(try plan(Funds.mixed))

        #expect(rig.transport.events == ["refresh", "sell jeffy", "wait", "refresh", "refresh", "send", "wait"])
        guard case .succeeded = rig.coordinator.state else {
            Issue.record("Expected success, got \(rig.coordinator.state)")
            return
        }
    }

    @Test("Dollars that never arrive stop before the send, as partly converted")
    func deliveryNeverArrives() async throws {
        let rig = Rig(funds: [Funds.mixed])

        await rig.submit(try plan(Funds.mixed))

        #expect(rig.transport.sends.isEmpty)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
    }

    // MARK: Duplicates

    @Test("A second swipe while one runs starts no second send")
    func duplicateSubmit() async throws {
        let rig = Rig(funds: [Funds.dollarsOnly], callTimeout: .seconds(2))
        rig.transport.holdSend = true
        let reviewed = try plan(Funds.dollarsOnly)

        let first = Task { await rig.submit(reviewed) }
        while rig.transport.heldSend == nil { await Task.yield() }
        let second = Task { await rig.submit(reviewed) }
        for _ in 0..<20 { await Task.yield() }
        rig.transport.heldSend?.resume()
        await first.value
        await second.value

        #expect(rig.transport.sends.count == 1)
        #expect(rig.transport.tracked.count == 1)
    }

    @Test("A send that finalized before a new swipe ends on its receipt, with no second send")
    func keptSendFinalized() async throws {
        let rig = Rig(funds: [Funds.dollarsOnly])
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        var kept = WithdrawSubmissionStore.Attempt(
            startedAt: rig.wall.date, amountMicros: 10_000_000, receiveMicros: 9_750_000, usdcMicros: 9_750_000,
            currency: "usd", destination: Funds.destination.base58
        )
        kept.send = .init(ids: ids, startedAt: rig.wall.date)
        rig.store.save(kept)
        rig.transport.serverStates[ids.swap!] = .funding

        await rig.submit(try plan(Funds.dollarsOnly))

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.transport.tracked.map(\.successful) == [true])
        guard case .succeeded = rig.coordinator.state else {
            Issue.record("Expected success, got \(rig.coordinator.state)")
            return
        }
    }

    @Test("A kept send the server never saw is sent again under the same ids")
    func keptSendReusesIDs() async throws {
        let rig = Rig(funds: [Funds.dollarsOnly])
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        var kept = WithdrawSubmissionStore.Attempt(
            startedAt: rig.wall.date, amountMicros: 10_000_000, receiveMicros: 9_750_000, usdcMicros: 9_750_000,
            currency: "usd", destination: Funds.destination.base58
        )
        kept.send = .init(ids: ids, startedAt: rig.wall.date, callReturned: true)
        rig.store.save(kept)

        await rig.submit(try plan(Funds.dollarsOnly))

        #expect(rig.transport.sends.map(\.swapID) == [ids.swap!])
        #expect(rig.transport.sends.map(\.fundingIntentID) == [ids.fundingIntent!])
    }

    @Test("A different send that may still land holds the new swipe at 4.2")
    func otherSendMayLand() async throws {
        let rig = Rig(funds: [Funds.dollarsOnly])
        var kept = WithdrawSubmissionStore.Attempt(
            startedAt: rig.wall.date, amountMicros: 5_000_000, receiveMicros: 4_750_000, usdcMicros: 4_750_000,
            currency: "usd", destination: Funds.destination.base58
        )
        kept.send = .init(ids: .generate(), startedAt: rig.wall.date.addingTimeInterval(-10))
        rig.store.save(kept)

        await rig.submit(try plan(Funds.dollarsOnly))

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .stillProcessing)
    }

    // MARK: Unknown outcomes

    @Test("A send that times out unread opens 4.2, and Check Status only reads")
    func sendTimeout() async throws {
        let rig = Rig(funds: [Funds.dollarsOnly])
        rig.transport.sendLands = false
        rig.transport.unanswered = [.send]

        await rig.submit(try plan(Funds.dollarsOnly))
        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.transport.tracked.isEmpty)

        rig.transport.events = []
        await rig.coordinator.checkStatus()
        #expect(rig.transport.events == ["state"])
        #expect(rig.coordinator.state == .stillProcessing)

        let swapID = try #require(rig.store.attempt?.send?.ids.swap)
        rig.transport.serverStates[swapID] = .finalized
        await rig.coordinator.checkStatus()
        await rig.coordinator.checkStatus()

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.transport.sends.count == 1)
        #expect(rig.transport.tracked.map(\.successful) == [true])
        guard case .succeeded(let receipt) = rig.coordinator.state else {
            Issue.record("Expected success, got \(rig.coordinator.state)")
            return
        }
        #expect(receipt.celebrate)
    }

    @Test("Resume draws the outcome with no haptic and submits nothing")
    func resumeNoHaptic() async throws {
        let rig = Rig(funds: [Funds.dollarsOnly])
        rig.transport.sendLands = false
        rig.transport.unanswered = [.send]
        await rig.submit(try plan(Funds.dollarsOnly))
        let swapID = try #require(rig.store.attempt?.send?.ids.swap)
        rig.transport.serverStates[swapID] = .finalized
        rig.transport.events = []

        await rig.coordinator.resume()

        #expect(rig.transport.moneyCalls.isEmpty)
        guard case .succeeded(let receipt) = rig.coordinator.state else {
            Issue.record("Expected success, got \(rig.coordinator.state)")
            return
        }
        #expect(!receipt.celebrate)
    }

    @Test("A send the server failed reads back as 4.3c")
    func checkStatusFailedSend() async throws {
        let rig = Rig(funds: [Funds.dollarsOnly])
        rig.transport.sendLands = false
        rig.transport.unanswered = [.send]
        await rig.submit(try plan(Funds.dollarsOnly))
        let swapID = try #require(rig.store.attempt?.send?.ids.swap)
        rig.transport.serverStates[swapID] = .failed

        await rig.coordinator.checkStatus()

        #expect(rig.coordinator.state == .failed(.couldNotComplete))
        #expect(rig.transport.tracked.map(\.successful) == [false])
    }

    @Test("4.2 opens 30 seconds after the swipe in wall-clock time")
    func thirtySecondClock() async throws {
        let rig = Rig(funds: [Funds.dollarsOnly], callTimeout: .seconds(2))
        rig.transport.holdSend = true
        let reviewed = try plan(Funds.dollarsOnly)

        let run = Task { await rig.submit(reviewed) }
        while rig.transport.heldSend == nil { await Task.yield() }
        guard case .submitting = rig.coordinator.state else {
            Issue.record("Expected 4.1, got \(rig.coordinator.state)")
            return
        }
        rig.wall.date += 29
        rig.coordinator.refreshClock()
        guard case .submitting = rig.coordinator.state else {
            Issue.record("Expected 4.1 at 29s, got \(rig.coordinator.state)")
            return
        }
        rig.wall.date += 1
        rig.coordinator.refreshClock()
        #expect(rig.coordinator.state == .stillProcessing)

        rig.transport.heldSend?.resume()
        await run.value
        guard case .succeeded = rig.coordinator.state else {
            Issue.record("Expected success, got \(rig.coordinator.state)")
            return
        }
    }

    @Test("A sell still in flight at the wait bound opens 4.2 before any send")
    func delayedSell() async throws {
        let rig = Rig(funds: [Funds.mixed, Funds.mixedDelivered])
        rig.transport.unanswered = [.wait]

        await rig.submit(try plan(Funds.mixed))

        #expect(rig.transport.sends.isEmpty)
        #expect(rig.coordinator.state == .stillProcessing)
    }

    @Test("An unknown send after a finished sell routes to 4.2 ahead of 4.3d")
    func unknownBeforePartial() async throws {
        let rig = Rig(funds: [Funds.mixed, Funds.mixedDelivered])
        rig.transport.sendLands = false
        rig.transport.unanswered = [.send]

        await rig.submit(try plan(Funds.mixed))

        #expect(rig.coordinator.state == .stillProcessing)
    }

    // MARK: Retries

    @Test("A swipe funds a kept unfunded sell by its id, never an unrelated swap, and never sells it again")
    func keptCreatedSell() async throws {
        let rig = Rig(funds: [Funds.mixedDelivered])
        let reviewed = try plan(Funds.mixed)
        let jeffy = try PublicKey(base58: Funds.jeffy)
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        var kept = WithdrawSubmissionStore.Attempt(
            startedAt: rig.wall.date, amountMicros: 10_000_000, receiveMicros: 9_750_000, usdcMicros: 9_750_000,
            currency: "usd", destination: Funds.destination.base58
        )
        kept.sells = [.init(source: Funds.jeffy, soldMicros: 6_060_606, ids: ids)]
        kept.reported = true
        rig.store.save(kept)
        let recorded = PublicKey.generate()!
        let unrelated = PendingCollectionSwap(swapID: .generate(), fundingIntentID: .generate()!, fromMint: jeffy, toMint: .usdf, fundingQuarks: 1)
        rig.transport.pending = [
            unrelated,
            PendingCollectionSwap(swapID: ids.swap!, fundingIntentID: recorded, fromMint: jeffy, toMint: .usdf, fundingQuarks: 1),
        ]
        rig.transport.serverStates[ids.swap!] = .created

        await rig.submit(reviewed)

        // Funding moved the balances, so the reviewed allocation no longer holds: review again.
        #expect(rig.transport.funded.map(\.swapID) == [ids.swap!])
        #expect(rig.transport.funded.map(\.fundingIntentID) == [recorded])
        #expect(rig.transport.sells.isEmpty)
        #expect(rig.transport.sends.isEmpty)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.store.attempt?.sells.map(\.completed) == [true])

        await rig.submit(try plan(Funds.mixedDelivered))

        #expect(rig.transport.funded.count == 1)
        #expect(rig.transport.sells.isEmpty)
        #expect(rig.transport.sends.count == 1)
        guard case .succeeded = rig.coordinator.state else {
            Issue.record("Expected success, got \(rig.coordinator.state)")
            return
        }
    }

    @Test("Review Again after a partial failure never sells the converted currency again")
    func partialThenReviewAgain() async throws {
        let afterSpeck = Funds.usd(dollars: 2_970_000, others: [(Funds.jeffy, 20_000_000)])
        let rig = Rig(funds: [Funds.twoSells])
        rig.transport.sellErrors[Funds.jeffy] = URLError(.networkConnectionLost)

        await rig.submit(try plan(Funds.twoSells))

        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.transport.sends.isEmpty)
        #expect(rig.transport.tracked.map(\.successful) == [false])
        let jeffyIDs = try #require(rig.transport.sells.last?.swapID)

        rig.transport.funds = [afterSpeck, Funds.usd(dollars: 10_000_000, others: [(Funds.jeffy, 12_898_989)])]
        await rig.submit(try plan(afterSpeck))

        #expect(rig.transport.sells.map(\.source) == [Funds.speck, Funds.jeffy, Funds.jeffy])
        #expect(rig.transport.sells.last?.swapID == jeffyIDs)
        #expect(rig.transport.sends.count == 1)
        guard case .succeeded = rig.coordinator.state else {
            Issue.record("Expected success, got \(rig.coordinator.state)")
            return
        }
    }

    // MARK: Failure routes (Q43)

    @Test("A failed balance read before any swap asks to swipe again")
    func swipeAgain() async throws {
        let rig = Rig(funds: [Funds.dollarsOnly])
        rig.transport.refreshError = URLError(.notConnectedToInternet)

        await rig.submit(try plan(Funds.dollarsOnly))

        #expect(rig.coordinator.state == .failed(.swipeAgain))
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.transport.reports.count == 1)
        #expect(rig.transport.tracked.map(\.successful) == [false])
    }

    @Test("No fresh rate shows 4.3a and signs nothing")
    func rateUnavailable() async throws {
        let rig = Rig(funds: [Funds.dollarsOnly])
        rig.transport.refreshError = WithdrawTransportError.rateUnavailable

        await rig.submit(try plan(Funds.dollarsOnly))

        #expect(rig.coordinator.state == .failed(.rateUnavailable))
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    @Test("A stale pin at the first sell shows 4.3a")
    func stalePinAtSell() async throws {
        let rig = Rig(funds: [Funds.mixed])
        rig.transport.sellErrors[Funds.jeffy] = WithdrawTransportError.rateUnavailable

        await rig.submit(try plan(Funds.mixed))

        #expect(rig.coordinator.state == .failed(.rateUnavailable))
        #expect(rig.transport.sends.isEmpty)
    }

    @Test("Balances that changed since review show 4.3b, with no swap started")
    func balanceChanged() async throws {
        let rig = Rig(funds: [Funds.usd(dollars: 4_000_000, others: [(Funds.jeffy, 5_000_000)])])

        await rig.submit(try plan(Funds.mixed))

        #expect(rig.coordinator.state == .failed(.balanceChanged))
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    @Test("A quote that moved since review is never sent silently")
    func quoteMoved() async throws {
        // Same balances, a higher fee: the amount still clears the fee, but less arrives.
        let rig = Rig(funds: [Funds.usd(dollars: 20_000_000, feeMicros: 500_000)])

        await rig.submit(try plan(Funds.dollarsOnly))

        #expect(rig.coordinator.state == .failed(.balanceChanged))
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    @Test("A fee raised to the amount shows 2.10 with Enter Another Amount")
    func feeExceedsAmount() async throws {
        let rig = Rig(funds: [Funds.usd(dollars: 20_000_000, feeMicros: 1_000_000)])

        await rig.submit(try plan(Funds.dollarsOnly, 1_000_000))

        #expect(rig.coordinator.state == .failed(.feeExceedsAmount(onlyDone: false)))
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    @Test("A fee raised to the whole balance shows 2.10 with only Done")
    func feeExceedsBalance() async throws {
        let rig = Rig(funds: [Funds.usd(dollars: 1_000_000, feeMicros: 1_000_000)])

        await rig.submit(try plan(Funds.usd(dollars: 1_000_000), 1_000_000))

        #expect(rig.coordinator.state == .failed(.feeExceedsAmount(onlyDone: true)))
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    @Test("A failed send with nothing converted shows 4.3c")
    func sendFailed() async throws {
        let rig = Rig(funds: [Funds.dollarsOnly])
        rig.transport.failWaits = .all

        await rig.submit(try plan(Funds.dollarsOnly))

        #expect(rig.coordinator.state == .failed(.couldNotComplete))
        #expect(rig.transport.tracked.map(\.successful) == [false])
    }

    @Test("A failed send after a finished sell shows 4.3d")
    func sendFailedAfterSell() async throws {
        let rig = Rig(funds: [Funds.mixed, Funds.mixedDelivered])
        rig.transport.failWaits = .sends

        await rig.submit(try plan(Funds.mixed))

        #expect(rig.coordinator.state == .failed(.partiallyConverted))
    }

    @Test("A send refused before it reached the server asks to swipe again")
    func sendRefused() async throws {
        let rig = Rig(funds: [Funds.dollarsOnly])
        rig.transport.sendError = URLError(.notConnectedToInternet)

        await rig.submit(try plan(Funds.dollarsOnly))

        #expect(rig.coordinator.state == .failed(.swipeAgain))
        #expect(rig.store.attempt?.send?.callReturned == true)
    }

    @Test("The send carries the reviewed fee, and a fee or balance changed at signing shows 4.3b")
    func quoteChangedAtSend() async throws {
        let rig = Rig(funds: [Funds.dollarsOnly])
        rig.transport.sendError = WithdrawTransportError.quoteChanged

        await rig.submit(try plan(Funds.dollarsOnly))

        #expect(rig.transport.sentFees == [250_000])
        #expect(rig.coordinator.state == .failed(.balanceChanged))
        #expect(rig.store.attempt?.send?.callReturned == true)
    }

    @Test("A fee or balance changed at signing after a finished sell shows 4.3d")
    func quoteChangedAfterSell() async throws {
        let rig = Rig(funds: [Funds.mixed, Funds.mixedDelivered])
        rig.transport.sendError = WithdrawTransportError.quoteChanged

        await rig.submit(try plan(Funds.mixed))

        #expect(rig.coordinator.state == .failed(.partiallyConverted))
    }
}
