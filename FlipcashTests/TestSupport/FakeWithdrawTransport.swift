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
    /// Each of `others` holds the tokens worth that much.
    static func usd(dollars: Int64, others: [(String, Int64)] = [], feeMicros: Int64 = 250_000) -> WithdrawEntryFunds {
        usd(dollars: UInt64(dollars), tokens: others.map { ($0.0, WithdrawSource.worth($0.0, $0.1).tokenQuarks) }, feeQuarks: UInt64(feeMicros))
    }

    /// `dollars` in USDF quarks and each of `tokens` in token quarks, rows of zero included.
    static func usd(dollars: UInt64, tokens: [(String, UInt64)], feeQuarks: UInt64 = 250_000) -> WithdrawEntryFunds {
        WithdrawEntryFunds(
            currency: .usd,
            rate: .oneToOne,
            dollarsQuarks: dollars,
            sources: tokens.map { .held($0.0, $0.1) },
            feeMicros: Int64(feeQuarks),
            fee: TokenAmount(quarks: feeQuarks, mint: .usdf),
            names: [jeffy: "Jeffy", speck: "Speck"]
        )
    }

    /// US$20.00 of Dollars alone, shown in CAD at `fx`, with a US$0.25 fee shown as `feeMicros`.
    static func cad(fx: Decimal, feeMicros: Int64) -> WithdrawEntryFunds {
        WithdrawEntryFunds(
            currency: .cad,
            rate: Rate(fx: fx, currency: .cad),
            dollarsQuarks: 20_000_000,
            sources: [],
            feeMicros: feeMicros,
            fee: TokenAmount(quarks: 250_000, mint: .usdf)
        )
    }

    static let dollarsOnly = usd(dollars: 20_000_000)
    /// $4.00 of Dollars, then Jeffy sold for the $6.00 a $10.00 review is short.
    static let mixed = usd(dollars: 4_000_000, others: [(jeffy, 20_000_000)])
    /// `mixed` once its Jeffy sell delivered: $6.00 sold, less its 1% fee, is $5.94, so $9.94 shows.
    static let mixedDelivered = settled(mixed)
    /// What `mixedDelivered` holds. A review of $10.00 over it is $0.06 short, so a later swipe that sells
    /// nothing is a review of this amount.
    static let mixedDeliveredAmount: Int64 = 9_940_000
    /// No Dollars, $3.00 of Speck and $20.00 of Jeffy: two sells, Speck first.
    static let twoSells = usd(dollars: 0, others: [(speck, 3_000_000), (jeffy, 20_000_000)])
    /// `twoSells` once only its Speck sell delivered.
    static let speckDelivered = settled(twoSells, only: speck)
    /// `twoSells` once both sells delivered.
    static let twoDelivered = settled(twoSells)

    /// `funds` once the sales a send of `amountMicros` plans, or only the one of `only`, delivered.
    /// The curve's supply stays where it was.
    static func settled(_ funds: WithdrawEntryFunds, _ amountMicros: Int64 = 10_000_000, only: String? = nil) -> WithdrawEntryFunds {
        var held = funds.holdings
        for leg in funds.plan(amountMicros: amountMicros)?.legs ?? [] where leg.conversion && (only == nil || only == leg.source) {
            held[leg.source, default: 0] -= leg.tokenQuarks
            held[WithdrawEntryFunds.dollarsID, default: 0] += leg.deliveredQuarks
        }
        let dollars = held.removeValue(forKey: WithdrawEntryFunds.dollarsID) ?? 0
        return usd(dollars: dollars, tokens: held.map { ($0.key, $0.value) }, feeQuarks: funds.fee.quarks)
    }

    /// The covered plan for `amountMicros` over `funds`.
    static func plan(_ funds: WithdrawEntryFunds, _ amountMicros: Int64 = 10_000_000) throws -> WithdrawPricedPlan {
        let plan = try #require(funds.plan(amountMicros: amountMicros))
        try #require(plan.status == .ok)
        return plan
    }

    /// The sale of `source` a send of `amountMicros` over `funds` plans.
    static func sale(_ source: String, in funds: WithdrawEntryFunds, _ amountMicros: Int64 = 10_000_000) throws -> WithdrawPricedPlan.Leg {
        try #require(try plan(funds, amountMicros).legs.first { $0.source == source })
    }

    /// What `terms` authorize.
    static func authorization(_ terms: WithdrawReviewedTerms) -> WithdrawAuthorization {
        WithdrawAuthorization(
            currency: terms.currency.rawValue,
            fx: terms.fx.description,
            sells: terms.plan.legs.filter(\.conversion).map {
                .init(
                    source: $0.source,
                    soldQuarks: $0.soldQuarks,
                    quarks: $0.tokenQuarks,
                    netQuarks: $0.deliveredQuarks,
                    sellFeeBps: $0.sellFeeBps
                )
            },
            amountMicros: terms.amountMicros,
            amountQuarks: terms.sendQuarks,
            feeQuarks: terms.feeQuarks,
            enteredQuarks: terms.amountQuarks,
            sendMicros: terms.sendMicros,
            terms: WithdrawAuthorization.amountIncludesFees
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
            receiveMicros: terms.sendMicros - terms.feeMicros,
            currency: terms.currency.rawValue,
            destination: destination.base58,
            authorization: authorization(terms)
        )
    }
}

extension WithdrawSubmissionStore.Attempt {

    /// Keeps what a swipe on a B7 review stores with its attempt: the conversion the approval covers,
    /// and each sell's share of it and the figure it was priced to sell for. A kept attempt built
    /// without them reads as one from an installed build, which a swipe plans as it did before B7.
    ///
    /// `plan` is the approved plan. The sells that finished in an earlier attempt are kept the same way.
    mutating func keepApprovedFigures(of plan: WithdrawPricedPlan) {
        approvedConversionQuarks = plan.legs.filter(\.conversion).reduce(0) { $0 + $1.takenQuarks }
        func figures(_ sell: WithdrawSubmissionStore.KeptSell) -> WithdrawSubmissionStore.KeptSell {
            var sell = sell
            sell.approvedQuarks = plan.legs.first { $0.conversion && $0.source == sell.source }?.takenQuarks
            sell.soldQuarks = authorization.sells.first { $0.source == sell.source }?.soldQuarks
            return sell
        }
        sells = sells.map(figures)
        if let earlier {
            self.earlier = .init(approved: earlier.approved, sells: earlier.sells.map(figures))
        }
    }

    /// Keeps the reviewed fee of every sale, as a call that signed them at the review would.
    mutating func keepReviewedFees() {
        for sell in authorization.sells {
            authorization.keepSignedFees([sell.source: sell.soldQuarks - sell.netQuarks])
        }
    }
}

extension WithdrawSource {

    /// The curve supply every priced test balance sits on: 50,000 tokens.
    static let testSupply: UInt64 = 50_000 * 10_000_000_000

    /// `tokenQuarks` of `id` on ``testSupply``.
    static func held(_ id: String, _ tokenQuarks: UInt64, bps: Int64 = 100) -> WithdrawSource {
        WithdrawSource(id: id, tokenQuarks: tokenQuarks, supplyQuarks: testSupply, sellFeeBps: bps)
    }

    /// The fewest tokens of `id` worth `usdQuarks` before any fee, on ``testSupply``.
    static func worth(_ id: String, _ usdQuarks: Int64, bps: Int64 = 100) -> WithdrawSource {
        guard usdQuarks > 0 else { return held(id, 0, bps: bps) }
        guard let sale = held(id, testSupply, bps: 0).smallestSale(delivering: UInt64(usdQuarks)) else {
            preconditionFailure("The test supply isn't worth \(usdQuarks) USDF quarks")
        }
        return held(id, sale.tokenQuarks, bps: bps)
    }
}

extension WithdrawTransport {

    /// Sells without keeping the fee it is signed at, for a call no attempt was kept for.
    func sell(_ sell: WithdrawAuthorization.Sell, under authorization: WithdrawAuthorization, swapID: SwapId, fundingIntentID: PublicKey) async throws {
        try await self.sell(sell, under: authorization, swapID: swapID, fundingIntentID: fundingIntentID, willSign: { _, _ in }, mayFund: { true })
    }

    /// Sends with nothing to refuse the funding, for a call no attempt was kept for.
    func send(_ authorization: WithdrawAuthorization, destination: PublicKey, swapID: SwapId, fundingIntentID: PublicKey) async throws {
        try await send(authorization, destination: destination, swapID: swapID, fundingIntentID: fundingIntentID, mayFund: { true })
    }

    /// Funds without keeping the fee it is signed at, for a call no attempt was kept for.
    func fund(_ pending: PendingWithdrawSwap, sell: WithdrawAuthorization.Sell?, under authorization: WithdrawAuthorization, fundingIntentID: PublicKey) async throws {
        try await fund(pending, sell: sell, under: authorization, fundingIntentID: fundingIntentID, willSign: { _, _ in }, mayFund: { true })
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
    enum StartHold {
        /// Nothing reached the server yet.
        case beforeArriving
        /// The server created the swap and nothing funds it yet.
        case afterCreating
    }

    var events: [String] = []
    /// Each refresh answers the first entry and drops it while more than one remains.
    var funds: [WithdrawEntryFunds]
    var refreshError: Error?
    var conversions: WithdrawConversions = .available
    /// What each ``trackedFunds(of:after:)`` was asked to show.
    var proofs: [(sources: Set<String>, sales: [WithdrawSale])] = []
    /// How many proofs of a sale fail before one can pass.
    var unprovenChecks = 0
    /// The `proofs` indexes (the first is 0) whose proof fails, whatever the server says.
    var failProofsAt: Set<Int> = []
    /// Thrown by ``trackedFunds(of:after:)`` once its sales are proven.
    var accountsError: Error?
    var prepareError: Error?
    var sells: [(source: String, quarks: UInt64, swapID: SwapId, fundingIntentID: PublicKey)] = []
    var sends: [(amountMicros: Int64, destination: PublicKey, swapID: SwapId, fundingIntentID: PublicKey)] = []
    /// For each send: the USDF quarks it signs, the send the review approved, and the lower send the
    /// kept attempt already held when the call began.
    var sentQuarks: [UInt64] = []
    var sentApprovedQuarks: [UInt64] = []
    var keptSendAtCall: [UInt64?] = []
    var funded: [(swapID: SwapId, fundingIntentID: PublicKey)] = []
    /// The swaps whose funding was signed, in order.
    private(set) var signed: [SwapId] = []
    /// The swaps whose funding `mayFund` refused, in order.
    private(set) var refused: [SwapId] = []
    /// Whether a send that throws `sendError` had its funding signed first, so only the answer was lost.
    var signsLostSends = false
    /// Thrown by a call that starts a swap once the swap exists, before its funding is signed.
    var startRefusal: Error?
    /// Where each call that starts a swap stops, whatever its deadline, until ``heldStarts`` resumes it.
    var startHold: StartHold?
    private(set) var heldStarts: [CheckedContinuation<Void, Never>] = []
    /// Whether each funding call stops while it is priced, whatever its deadline, until ``heldFunds``
    /// resumes it.
    var holdsFunds = false
    private(set) var heldFunds: [CheckedContinuation<Void, Never>] = []
    /// Whether each call that may fund stops between being allowed to and signing, whatever its deadline, as
    /// the client does for the server's parameters. ``heldSignings`` resumes it.
    var holdsSignings = false
    private(set) var heldSignings: [CheckedContinuation<Void, Never>] = []
    /// How many funding calls have answered or thrown.
    private(set) var endedFunds = 0
    /// What `state(of:)` answers per swap id; missing means the server has no such swap.
    var serverStates: [SwapId: SwapState] = [:]
    /// Answers `state(of:)` gives per swap id before it falls back to `serverStates`.
    var stateSequence: [SwapId: [SwapState?]] = [:]
    /// The swaps `state(of:)` was asked about, in order.
    var stateReads: [SwapId] = []
    var stateError: Error?
    /// Makes `state(of:)` answer that the server has no such swap, as a read that trails the server does.
    var stateLags = false
    var pending: [PendingWithdrawSwap] = []
    /// Lists `pendingSwaps()` answers, in order, before it falls back to `pending`.
    var pendingSequence: [[PendingWithdrawSwap]] = []
    /// Thrown by `pendingSwaps()` once `pendingSequence` is spent.
    var pendingError: Error?
    /// Makes `pendingSwaps()` throw what the real transport throws for an entry it can't read, once
    /// `pendingSequence` is spent.
    var pendingUnreadable = false
    /// Keeps the next `pendingSwaps()` from answering until ``heldPending`` resumes.
    var holdPending = false
    private(set) var heldPending: CheckedContinuation<Void, Never>?
    /// What every wait answers when set; a missing one leaves each swap to finalize.
    var waitAnswer: SwapState?
    /// Makes waits answer `.failed`: for every swap, or only for sends.
    var failWaits: FailWaits = .none
    /// One-shot errors a sell throws, by source.
    var sellErrors: [String: Error] = [:]
    /// Whether a sell reports the fee it is signed at before it is sent.
    var reportsSignedFees = true
    /// What a sale of a source is signed to deliver, one figure per signing in order; a source with
    /// none left signs the delivered figure of its sell. Lets a test sign one sale at two prices.
    var signedDeliveries: [String: [UInt64]] = [:]
    var sendError: Error?
    /// Thrown by a funding call: before it signs for an error of the transport's own checks, and after for
    /// one the server answers with.
    var fundError: Error?
    /// Runs between a funding call and its signing.
    var beforeFunding: (() -> Void)?
    var sentFees: [UInt64] = []
    /// Whether a send call records its swap on the server before it answers or hangs.
    var sendLands = true
    /// Whether a sell call records its swap on the server before it answers or hangs.
    var sellLands = true
    /// Calls that never answer and ignore cancellation, as a stalled stream does.
    var unanswered: Set<Call> = []
    /// Holds the send until the test resumes it, then throws a `sendError` set meanwhile.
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

    /// Passes only while the server reports every one of `sales` finalized, whatever `funds` hold.
    func trackedFunds(of sources: Set<String>, after sales: [WithdrawSale]) async throws -> WithdrawEntryFunds {
        proofs.append((sources, sales))
        if failProofsAt.contains(proofs.count - 1) {
            events.append("unproven")
            throw WithdrawTransportError.saleUnproven
        }
        if !sales.isEmpty {
            let isHeldBack = unprovenChecks > 0
            if isHeldBack { unprovenChecks -= 1 }
            guard !isHeldBack, sales.allSatisfy({ serverStates[$0.swapID] == .finalized }) else {
                events.append("unproven")
                throw WithdrawTransportError.saleUnproven
            }
        }
        if let accountsError { throw accountsError }
        return try await refreshedFunds()
    }

    func prepare(_ terms: WithdrawReviewedTerms, funds: WithdrawEntryFunds) async throws -> WithdrawAuthorization {
        if let prepareError { throw prepareError }
        return WithdrawFunds.authorization(terms)
    }

    /// Refuses a call for an approval with sales while conversions are paused, as the real transport does.
    private func checkConversions() throws {
        guard conversions == .available else { throw WithdrawTransportError.conversionsPaused }
    }

    private func signWillSell(_ sell: WithdrawAuthorization.Sell, _ willSign: WillSignSale) throws {
        var delivered = sell.netQuarks
        if var queue = signedDeliveries[sell.source], !queue.isEmpty {
            delivered = queue.removeFirst()
            signedDeliveries[sell.source] = queue
        }
        try willSign(sell.soldQuarks - delivered, delivered)
    }

    func sell(
        _ sell: WithdrawAuthorization.Sell,
        under authorization: WithdrawAuthorization,
        swapID: SwapId,
        fundingIntentID: PublicKey,
        willSign: WillSignSale,
        mayFund: @escaping @Sendable () -> Bool
    ) async throws {
        events.append("sell \(name(sell.source))")
        try checkConversions()
        if store?.attempt?.sells.contains(where: { $0.ids.swap == swapID && $0.ids.fundingIntent == fundingIntentID }) != true {
            idsKeptBeforeCalls = false
        }
        if reportsSignedFees { try signWillSell(sell, willSign) }
        sells.append((sell.source, sell.quarks, swapID, fundingIntentID))
        if let error = sellErrors.removeValue(forKey: sell.source) { throw error }
        try await startAndFund(swapID, lands: sellLands, mayFund: mayFund)
        await hangIfUnanswered(.sell)
    }

    func send(
        _ authorization: WithdrawAuthorization,
        destination: PublicKey,
        swapID: SwapId,
        fundingIntentID: PublicKey,
        mayFund: @escaping @Sendable () -> Bool
    ) async throws {
        events.append("send")
        if !authorization.sells.isEmpty { try checkConversions() }
        // The real transport signs the send through this check before it calls the server, so a record
        // it refuses fails here too, and a swipe can't pass on a record that could never sign.
        _ = try authorization.signedSend(
            pin: .fresh(bonded: false, currencyCode: authorization.currency, exchangeRate: Double(authorization.fx) ?? 1),
            fee: TokenAmount(quarks: authorization.feeQuarks, mint: .usdf),
            holdings: .max
        )
        sentFees.append(authorization.feeQuarks)
        let kept = store?.attempt?.send?.ids
        if kept?.swap != swapID || kept?.fundingIntent != fundingIntentID {
            idsKeptBeforeCalls = false
        }
        sends.append((authorization.amountMicros, destination, swapID, fundingIntentID))
        sentQuarks.append(authorization.sendQuarks)
        sentApprovedQuarks.append(authorization.amountQuarks)
        keptSendAtCall.append(store?.attempt?.authorization.signedSendQuarks)
        if let sendError {
            if signsLostSends { try await sign(swapID, mayFund: mayFund) }
            throw sendError
        }
        try await startAndFund(swapID, lands: sendLands, mayFund: mayFund)
        if holdSend {
            await withCheckedContinuation { heldSend = $0 }
            if let sendError { throw sendError }
        }
        await hangIfUnanswered(.send)
    }

    /// Runs a call as the client does: the server creates the swap, and its funding is signed only when
    /// `mayFund` allows it then. A swap that doesn't land has its funding signed all the same.
    private func startAndFund(_ swapID: SwapId, lands: Bool, mayFund: @Sendable () -> Bool) async throws {
        if startHold == .beforeArriving { await withCheckedContinuation { heldStarts.append($0) } }
        if lands { serverStates[swapID] = .created }
        if startHold == .afterCreating { await withCheckedContinuation { heldStarts.append($0) } }
        if let startRefusal { throw startRefusal }
        try await sign(swapID, mayFund: mayFund)
        if lands { serverStates[swapID] = .funding }
    }

    /// Records a signed funding, or throws what the client throws when `mayFund` refuses it. Asks twice as
    /// the client does: to open the intent, and once the server's parameters are in, right before signing.
    private func sign(_ swapID: SwapId, mayFund: @Sendable () -> Bool) async throws {
        try ask(swapID, mayFund: mayFund)
        if holdsSignings { await withCheckedContinuation { heldSignings.append($0) } }
        try ask(swapID, mayFund: mayFund)
        signed.append(swapID)
    }

    private func ask(_ swapID: SwapId, mayFund: @Sendable () -> Bool) throws {
        guard mayFund() else {
            refused.append(swapID)
            throw ErrorSwap.fundingIntent(.grpcError(CancellationError()))
        }
    }

    func pendingSwaps() async throws -> [PendingWithdrawSwap] {
        events.append("pending")
        if holdPending {
            holdPending = false
            await withCheckedContinuation { heldPending = $0 }
        }
        if !pendingSequence.isEmpty { return pendingSequence.removeFirst() }
        if pendingUnreadable { throw WithdrawTransportError.pendingUnreadable }
        if let pendingError { throw pendingError }
        return pending
    }

    func fund(
        _ pending: PendingWithdrawSwap,
        sell: WithdrawAuthorization.Sell?,
        under authorization: WithdrawAuthorization,
        fundingIntentID: PublicKey,
        willSign: WillSignSale,
        mayFund: @escaping @Sendable () -> Bool
    ) async throws {
        events.append("fund")
        defer { endedFunds += 1 }
        if !authorization.sells.isEmpty { try checkConversions() }
        if holdsFunds { await withCheckedContinuation { heldFunds.append($0) } }
        if let sell { try signWillSell(sell, willSign) }
        funded.append((pending.swapID, fundingIntentID))
        if let fundError = fundError as? WithdrawTransportError { throw fundError }
        beforeFunding?()
        try await sign(pending.swapID, mayFund: mayFund)
        if let fundError { throw fundError }
        serverStates[pending.swapID] = .funding
        await hangIfUnanswered(.fund)
    }

    func state(of swapID: SwapId, sale: WithdrawSale?) async throws -> SwapState? {
        events.append("state")
        stateReads.append(swapID)
        if let stateError { throw stateError }
        if stateLags { return nil }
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

    func waitForTerminalState(of swapID: SwapId, sale: WithdrawSale?) async throws -> SwapState {
        events.append("wait")
        if holdNextWait {
            holdNextWait = false
            await withCheckedContinuation { heldWait = $0 }
        }
        await hangIfUnanswered(.wait)
        let result: SwapState
        switch failWaits {
        case .all: result = .failed
        case .sends where sale == nil: result = .failed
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

/// The balance-wait sleeps a rig's coordinator asked for, in order. A log made to park holds each
/// one until ``release()``, or until the sleeping task is cancelled.
final class WithdrawSleepLog: @unchecked Sendable {
    private let lock = NSLock()
    private var sleeps: [Duration] = []
    private var isParked: Bool

    init(parks: Bool) {
        isParked = parks
    }

    func record(_ duration: Duration) {
        lock.lock()
        defer { lock.unlock() }
        sleeps.append(duration)
    }

    var all: [Duration] {
        lock.lock()
        defer { lock.unlock() }
        return sleeps
    }

    var parks: Bool {
        lock.lock()
        defer { lock.unlock() }
        return isParked
    }

    /// Lets every parked and later sleep answer at once.
    func release() {
        lock.lock()
        defer { lock.unlock() }
        isParked = false
    }
}

/// A coordinator over a fake transport and a store in its own defaults suite.
@MainActor
struct WithdrawRig {
    let transport: FakeWithdrawTransport
    /// The sleeps of exactly `balanceInterval`, which answer at once unless the rig parks them.
    let balanceSleeps: WithdrawSleepLog
    let store: WithdrawSubmissionStore
    let wall: WithdrawWall
    let coordinator: WithdrawSubmissionCoordinator
    let userID: UserID
    let defaults: UserDefaults

    init(
        funds: [WithdrawEntryFunds],
        sharing other: WithdrawRig? = nil,
        defaults ownDefaults: UserDefaults? = nil,
        callTimeout: Duration = .milliseconds(150),
        balanceChecks: Int = 4,
        balanceInterval: Duration = .zero,
        parksBalanceSleeps: Bool = false,
        wake: (@MainActor @Sendable (WithdrawWall) async throws -> Void)? = nil
    ) {
        let userID = other?.userID ?? UserID()
        let defaults = ownDefaults ?? other?.defaults ?? UserDefaults(suiteName: "WithdrawV2SubmissionTests.\(UUID().uuidString)")!
        let wall = other?.wall ?? WithdrawWall()
        self.userID = userID
        self.defaults = defaults
        self.wall = wall
        let log = WithdrawSleepLog(parks: parksBalanceSleeps)
        balanceSleeps = log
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
                balanceChecks: balanceChecks,
                balanceInterval: balanceInterval,
                stillProcessingAfter: 30
            ),
            now: { wall.date },
            sleep: { duration in
                if balanceInterval > .zero, duration == balanceInterval {
                    log.record(duration)
                    while log.parks { try await Task.sleep(for: .milliseconds(1)) }
                    return
                }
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
    func submit(_ plan: WithdrawPricedPlan) async {
        await coordinator.submit(terms: WithdrawFunds.dollarsOnly.reviewedTerms(plan: plan)!, address: WithdrawFunds.destination)
    }

    func submit(terms: WithdrawReviewedTerms) async {
        await coordinator.submit(terms: terms, address: WithdrawFunds.destination)
    }

    /// Submits `plan` as a review made over the kept withdrawal as it stands now: the review noted
    /// the record before it read its balances, so a swipe on it may sell more than the first
    /// approval left (B10).
    func submitReviewedAfterKept(_ plan: WithdrawPricedPlan) async {
        var terms = WithdrawFunds.dollarsOnly.reviewedTerms(plan: plan)!
        terms.noted = store.attempt?.interruptedNote
        await coordinator.submit(terms: terms, address: WithdrawFunds.destination)
    }

    var succeeded: Bool {
        switch coordinator.state {
        case .succeeded: true
        case .idle, .submitting, .stillProcessing, .failed, .superseded: false
        }
    }

    var submitting: Bool {
        switch coordinator.state {
        case .submitting: true
        case .idle, .succeeded, .stillProcessing, .failed, .superseded: false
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
