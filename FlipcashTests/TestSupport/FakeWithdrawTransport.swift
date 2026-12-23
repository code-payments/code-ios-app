//
//  FakeWithdrawTransport.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// Withdraw balances, holding one quark per micro in USD.
enum WithdrawFunds {

    static let jeffy = PublicKey.usdc.base58
    static let speck = PublicKey.mock.base58
    static let destination = PublicKey.generate()!

    /// `dollars` and `others` in USD micros at the 1% default sell fee and a $0.25 fee unless given.
    static func usd(dollars: Int64, others: [(String, Int64)] = [], feeMicros: Int64 = 250_000) -> WithdrawEntryFunds {
        let balances = [CollectionFundingBalance(id: WithdrawEntryFunds.dollarsID, fiatMicros: dollars, sellFeeBps: 0)]
            + others.map { CollectionFundingBalance(id: $0.0, fiatMicros: $0.1, sellFeeBps: 100) }
        return WithdrawEntryFunds(
            currency: .usd,
            rate: .oneToOne,
            balances: balances,
            feeMicros: feeMicros,
            fee: TokenAmount(quarks: UInt64(feeMicros), mint: .usdf),
            holdings: Dictionary(uniqueKeysWithValues: balances.map { ($0.id, UInt64($0.fiatMicros)) }),
            names: [jeffy: "Jeffy", speck: "Speck"]
        )
    }

    /// Dollars alone, shown in CAD micros at `fx`, with a US$0.25 fee shown as `feeMicros`.
    static func cad(fx: Decimal, dollars: Int64, feeMicros: Int64) -> WithdrawEntryFunds {
        WithdrawEntryFunds(
            currency: .cad,
            rate: Rate(fx: fx, currency: .cad),
            balances: [CollectionFundingBalance(id: WithdrawEntryFunds.dollarsID, fiatMicros: dollars, sellFeeBps: 0)],
            feeMicros: feeMicros,
            fee: TokenAmount(quarks: 250_000, mint: .usdf),
            holdings: [WithdrawEntryFunds.dollarsID: 20_000_000]
        )
    }

    static let dollarsOnly = usd(dollars: 20_000_000)
    /// $4.00 of Dollars, then $6.060606 of Jeffy for a $10.00 send.
    static let mixed = usd(dollars: 4_000_000, others: [(jeffy, 20_000_000)])
    /// `mixed` once its Jeffy sell delivered $6.00.
    static let mixedDelivered = usd(dollars: 10_000_000, others: [(jeffy, 13_939_394)])
    /// No Dollars, $3.00 of Speck and $20.00 of Jeffy: two sells, Speck first.
    static let twoSells = usd(dollars: 0, others: [(speck, 3_000_000), (jeffy, 20_000_000)])
    /// `twoSells` once only its Speck sell delivered.
    static let speckDelivered = usd(dollars: 2_970_000, others: [(speck, 0), (jeffy, 20_000_000)])
    /// `twoSells` once both sells delivered.
    static let twoDelivered = usd(dollars: 10_000_000, others: [(speck, 0), (jeffy, 12_898_989)])

    /// The covered plan for `amountMicros` over `funds`.
    static func plan(_ funds: WithdrawEntryFunds, _ amountMicros: Int64 = 10_000_000) throws -> WithdrawFundingPlan {
        let plan = try #require(funds.plan(amountMicros: amountMicros))
        try #require(plan.status == .ok)
        return plan
    }

    /// What `terms` authorize at one quark per micro.
    static func authorization(_ terms: WithdrawReviewedTerms, holdings: [String: UInt64]) -> WithdrawAuthorization {
        WithdrawAuthorization(
            currency: terms.currency.rawValue,
            fx: terms.fx.description,
            sells: terms.plan.legs.filter(\.conversion).map {
                .init(
                    source: $0.source,
                    soldMicros: $0.soldMicros,
                    quarks: UInt64($0.soldMicros),
                    netQuarks: UInt64($0.deliveredMicros),
                    sellFeeBps: $0.sellFeeBps
                )
            },
            amountMicros: terms.amountMicros,
            amountQuarks: terms.amountQuarks,
            feeQuarks: terms.feeQuarks,
            holdingsBefore: holdings
        )
    }

    /// An attempt an earlier swipe over `funds` kept, with no ids yet.
    static func kept(
        _ funds: WithdrawEntryFunds,
        _ amountMicros: Int64 = 10_000_000,
        startedAt: Date
    ) throws -> WithdrawSubmissionStore.Attempt {
        let terms = try #require(funds.reviewedTerms(plan: try plan(funds, amountMicros)))
        return WithdrawSubmissionStore.Attempt(
            id: UUID(),
            startedAt: startedAt,
            amountMicros: amountMicros,
            receiveMicros: amountMicros - terms.feeMicros,
            currency: terms.currency.rawValue,
            destination: destination.base58,
            authorization: authorization(terms, holdings: funds.holdings)
        )
    }
}

/// The wall clock the coordinator reads.
@MainActor
final class WithdrawWall {
    let start = Date(timeIntervalSince1970: 1_800_000_000)
    var date = Date(timeIntervalSince1970: 1_800_000_000)
    var wakes = 0
}

/// Records each call in order and answers from scripted states, the server's swaps keyed by id.
@MainActor
final class FakeWithdrawTransport: WithdrawTransport {

    enum Call: Hashable { case send, sell, wait, refresh, fund }
    enum FailWaits { case none, sends, all }

    var events: [String] = []
    /// Each refresh answers the first entry and drops it while more than one remains.
    var funds: [WithdrawEntryFunds]
    var refreshError: Error?
    var prepareError: Error?
    var sells: [(source: String, quarks: UInt64, swapID: SwapId, fundingIntentID: PublicKey)] = []
    var sends: [(amountMicros: Int64, destination: PublicKey, swapID: SwapId, fundingIntentID: PublicKey)] = []
    var funded: [(swapID: SwapId, fundingIntentID: PublicKey)] = []
    /// What `state(of:)` answers per swap id; missing means the server has no such swap.
    var serverStates: [SwapId: SwapState] = [:]
    /// Answers `state(of:)` gives per swap id before it falls back to `serverStates`.
    var stateSequence: [SwapId: [SwapState?]] = [:]
    /// The swaps `state(of:)` was asked about, in order.
    var stateReads: [SwapId] = []
    var stateError: Error?
    var pending: [PendingWithdrawSwap] = []
    /// Lists `pendingSwaps()` answers, in order, before it falls back to `pending`.
    var pendingSequence: [[PendingWithdrawSwap]] = []
    /// What every wait answers when set; a missing one leaves each swap to finalize.
    var waitAnswer: SwapState?
    /// Makes waits answer `.failed`: for every swap, or only for sends.
    var failWaits: FailWaits = .none
    /// One-shot errors a sell throws, by source.
    var sellErrors: [String: Error] = [:]
    var sendError: Error?
    var fundError: Error?
    var sentFees: [UInt64] = []
    /// Whether a send call records its swap on the server before it answers or hangs.
    var sendLands = true
    /// Whether a sell call records its swap on the server before it answers or hangs.
    var sellLands = true
    /// Calls that never answer and ignore cancellation, as a stalled stream does.
    var unanswered: Set<Call> = []
    /// Holds the send until the test resumes it.
    var holdSend = false
    var heldSend: CheckedContinuation<Void, Never>?
    /// Holds the next refresh until the test resumes it.
    var holdRefresh = false
    var heldRefresh: CheckedContinuation<Void, Never>?
    /// Holds the next state read, its answer already taken, until the test resumes it.
    var holdNextState = false
    var heldState: CheckedContinuation<Void, Never>?
    /// Holds the next wait before it answers until the test resumes it.
    var holdNextWait = false
    var heldWait: CheckedContinuation<Void, Never>?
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
        case WithdrawFunds.jeffy: "jeffy"
        case WithdrawFunds.speck: "speck"
        default: String(source.prefix(4))
        }
    }

    func refreshedFunds() async throws -> WithdrawEntryFunds {
        events.append("refresh")
        if holdRefresh {
            holdRefresh = false
            await withCheckedContinuation { heldRefresh = $0 }
        }
        await hangIfUnanswered(.refresh)
        if let refreshError { throw refreshError }
        let answer = funds[0]
        if funds.count > 1 { funds.removeFirst() }
        return answer
    }

    func prepare(_ terms: WithdrawReviewedTerms, funds: WithdrawEntryFunds) async throws -> WithdrawAuthorization {
        if let prepareError { throw prepareError }
        return WithdrawFunds.authorization(terms, holdings: funds.holdings)
    }

    func sell(
        _ sell: WithdrawAuthorization.Sell,
        under authorization: WithdrawAuthorization,
        swapID: SwapId,
        fundingIntentID: PublicKey
    ) async throws {
        events.append("sell \(name(sell.source))")
        if store?.attempt?.sells.contains(where: { $0.ids.swap == swapID && $0.ids.fundingIntent == fundingIntentID }) != true {
            idsKeptBeforeCalls = false
        }
        sells.append((sell.source, sell.quarks, swapID, fundingIntentID))
        if let error = sellErrors.removeValue(forKey: sell.source) { throw error }
        if sellLands { serverStates[swapID] = .funding }
        await hangIfUnanswered(.sell)
    }

    func send(
        _ authorization: WithdrawAuthorization,
        destination: PublicKey,
        swapID: SwapId,
        fundingIntentID: PublicKey
    ) async throws {
        events.append("send")
        sentFees.append(authorization.feeQuarks)
        let kept = store?.attempt?.send?.ids
        if kept?.swap != swapID || kept?.fundingIntent != fundingIntentID {
            idsKeptBeforeCalls = false
        }
        sends.append((authorization.amountMicros, destination, swapID, fundingIntentID))
        if let sendError { throw sendError }
        if sendLands { serverStates[swapID] = .funding }
        if holdSend {
            await withCheckedContinuation { heldSend = $0 }
        }
        await hangIfUnanswered(.send)
    }

    func pendingSwaps() async throws -> [PendingWithdrawSwap] {
        events.append("pending")
        return pendingSequence.isEmpty ? pending : pendingSequence.removeFirst()
    }

    func fund(
        _ pending: PendingWithdrawSwap,
        sell: WithdrawAuthorization.Sell?,
        under authorization: WithdrawAuthorization,
        fundingIntentID: PublicKey
    ) async throws {
        events.append("fund")
        funded.append((pending.swapID, fundingIntentID))
        if let fundError { throw fundError }
        serverStates[pending.swapID] = .funding
        await hangIfUnanswered(.fund)
    }

    func state(of swapID: SwapId) async throws -> SwapState? {
        events.append("state")
        stateReads.append(swapID)
        if let stateError { throw stateError }
        let answer: SwapState?
        if var queued = stateSequence[swapID], !queued.isEmpty {
            answer = queued.removeFirst()
            stateSequence[swapID] = queued
        } else {
            answer = serverStates[swapID]
        }
        if holdNextState {
            holdNextState = false
            await withCheckedContinuation { heldState = $0 }
        }
        return answer
    }

    func waitForTerminalState(of swapID: SwapId, isSend: Bool) async throws -> SwapState {
        events.append("wait")
        if holdNextWait {
            holdNextWait = false
            await withCheckedContinuation { heldWait = $0 }
        }
        await hangIfUnanswered(.wait)
        let result: SwapState
        switch failWaits {
        case .all: result = .failed
        case .sends where isSend: result = .failed
        // Waiting never finalizes a swap the server has not seen.
        case .sends, .none: result = waitAnswer ?? (serverStates[swapID] == nil ? .unknown : .finalized)
        }
        if result != .unknown { serverStates[swapID] = result }
        return result
    }

    func reportFailure(_ error: Error, metadata: [String: String]) {
        reports.append((error, metadata))
    }

    func trackWithdrawal(amountMicros: Int64, currency: CurrencyCode, successful: Bool, error: Error?) {
        tracked.append((amountMicros, successful))
    }

    /// The calls that start or fund a swap.
    var moneyCalls: [String] {
        events.filter { $0.hasPrefix("sell") || $0 == "send" || $0 == "fund" }
    }
}

/// A coordinator over a fake transport and a store in its own defaults suite.
@MainActor
struct WithdrawRig {
    let transport: FakeWithdrawTransport
    let store: WithdrawSubmissionStore
    let wall: WithdrawWall
    let coordinator: WithdrawSubmissionCoordinator
    let userID: UserID
    let defaults: UserDefaults

    init(
        funds: [WithdrawEntryFunds],
        sharing other: WithdrawRig? = nil,
        callTimeout: Duration = .milliseconds(150),
        wake: (@MainActor @Sendable (WithdrawWall) async throws -> Void)? = nil
    ) {
        let userID = other?.userID ?? UserID()
        let defaults = other?.defaults ?? UserDefaults(suiteName: "WithdrawV2SubmissionTests.\(UUID().uuidString)")!
        let wall = other?.wall ?? WithdrawWall()
        self.userID = userID
        self.defaults = defaults
        self.wall = wall
        transport = FakeWithdrawTransport(funds: funds)
        store = WithdrawSubmissionStore(userID: userID, defaults: defaults)
        transport.store = store
        coordinator = WithdrawSubmissionCoordinator(
            transport: transport,
            store: store,
            timing: .init(
                callTimeout: callTimeout,
                waitTimeout: callTimeout,
                deliveryChecks: 3,
                deliveryInterval: .zero,
                stillProcessingAfter: 30
            ),
            now: { wall.date },
            sleep: { duration in
                guard duration > .zero else { return }
                if let wake {
                    try await wake(wall)
                } else {
                    try await Task.sleep(for: .seconds(3600))
                }
            }
        )
    }

    /// Submits `plan` as reviewed at the $0.25 fee.
    func submit(_ plan: WithdrawFundingPlan) async {
        await coordinator.submit(terms: WithdrawFunds.dollarsOnly.reviewedTerms(plan: plan)!, address: WithdrawFunds.destination)
    }

    func submit(terms: WithdrawReviewedTerms) async {
        await coordinator.submit(terms: terms, address: WithdrawFunds.destination)
    }

    var succeeded: Bool {
        switch coordinator.state {
        case .succeeded: true
        case .idle, .submitting, .stillProcessing, .failed: false
        }
    }

    var submitting: Bool {
        switch coordinator.state {
        case .submitting: true
        case .idle, .succeeded, .stillProcessing, .failed: false
        }
    }

    /// Returns once `condition` holds, and fails the test when it never does.
    static func until(_ condition: () -> Bool) async throws {
        for _ in 0..<5_000 {
            if condition() { return }
            try await Task.sleep(for: .milliseconds(1))
        }
        try #require(condition(), "The awaited step never happened")
    }
}
