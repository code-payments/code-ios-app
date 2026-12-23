//
//  WithdrawSubmissionCoordinator.swift
//  Flipcash
//

import Foundation
import FlipcashCore

nonisolated private let logger = Logger(label: "flipcash.withdraw-v2")

// MARK: - Transport -

/// The calls a Withdraw v2 send makes, so the coordinator can be driven by a fake in tests.
/// ``SessionWithdrawTransport`` is the production one.
@MainActor
protocol WithdrawTransport: AnyObject {
    /// The funds after fetching balances again. Throws ``WithdrawTransportError/rateUnavailable``
    /// when a balance or the fee can't be restated in the display currency.
    func refreshedFunds() async throws -> WithdrawEntryFunds
    /// Prices every sale and the send exactly, before any of them starts. Throws
    /// ``WithdrawTransportError`` when they can't all run as reviewed.
    func prepare(_ terms: WithdrawReviewedTerms, funds: WithdrawEntryFunds) async throws -> WithdrawAuthorization
    /// Starts `sell` into Dollars under the given ids. Returns once the funding intent is
    /// submitted. Throws ``WithdrawTransportError``, before signing, when its price or balance no
    /// longer matches `authorization`.
    func sell(_ sell: WithdrawAuthorization.Sell, under authorization: WithdrawAuthorization, swapID: SwapId, fundingIntentID: PublicKey) async throws
    /// Starts the authorized send of Dollars out as USDC to `destination`, less the flat fee, under
    /// the given ids. Returns once the funding intent is submitted. Throws
    /// ``WithdrawTransportError``, before signing, when the rate, the fee or the Dollars held no
    /// longer match `authorization`.
    func send(_ authorization: WithdrawAuthorization, destination: PublicKey, swapID: SwapId, fundingIntentID: PublicKey) async throws
    /// The account's swaps waiting on their funding (GetPendingSwaps).
    func pendingSwaps() async throws -> [PendingWithdrawSwap]
    /// Funds `pending` under the funding intent id the server recorded for it.
    func fund(_ pending: PendingWithdrawSwap, fundingIntentID: PublicKey, currency: CurrencyCode) async throws
    /// The swap's state, or nil when the server has none under `swapID` (GetSwap).
    func state(of swapID: SwapId) async throws -> SwapState?
    /// Polls the swap until it is terminal or the poll budget is spent, returning the last state,
    /// or `.unknown` when the poll was refused.
    func waitForTerminalState(of swapID: SwapId, isSend: Bool) async throws -> SwapState
    /// Reports a failed withdrawal to error reporting.
    func reportFailure(_ error: Error, metadata: [String: String])
    /// Fires the Withdrawal analytics event for `amountMicros` in `currency`.
    func trackWithdrawal(amountMicros: Int64, currency: CurrencyCode, successful: Bool, error: Error?)
}

/// A swap the server holds unfunded, with the terms it recorded.
nonisolated struct PendingWithdrawSwap: Equatable, Sendable {
    let swapID: SwapId
    let state: SwapState
    /// Nil when the swap isn't funded by an intent.
    let fundingIntentID: PublicKey?
    let fromMint: PublicKey
    let toMint: PublicKey
    /// The wallet a send pays out to, or nil for a sell.
    let destinationOwner: PublicKey?
    let amountQuarks: UInt64
    let feeQuarks: UInt64

    /// What funding the swap takes from the source.
    var fundingQuarks: UInt64 { amountQuarks + feeQuarks }
}

nonisolated enum WithdrawTransportError: Error, Equatable {
    /// No fresh rate or pinned state was available, so nothing was signed.
    case rateUnavailable
    /// The rate, fee, price or balances no longer match what the review showed, so nothing was
    /// signed.
    case quoteChanged
}

// MARK: - State -

/// Where a failed withdrawal sends the user (Q43).
nonisolated enum WithdrawFailureRoute: Equatable, Sendable {
    /// 3.6, "Swipe didn't go through. Swipe again to retry." A known failure before anything
    /// moved.
    case swipeAgain
    /// 4.3a, "Rate Unavailable".
    case rateUnavailable
    /// 4.3b, "Insufficient Balance": the balances or the plan changed before the send.
    case balanceChanged
    /// 2.10, "Enter a Larger Amount". `onlyDone` when the whole balance is at or below the fee.
    case feeExceedsAmount(onlyDone: Bool)
    /// 4.3c, "Couldn't Complete Withdrawal": the send failed, or a failure no other route names.
    case couldNotComplete
    /// 4.3d, "Withdrawal Couldn't Be Sent": a failure after at least one currency was converted.
    case partiallyConverted
}

/// What 4.4 shows once the send is finalized on chain.
nonisolated struct WithdrawReceipt: Equatable, Sendable {
    /// What arrives, in display micros.
    let receiveMicros: Int64
    /// What arrives, in USDC micros: "$9.72 USDC".
    let usdcMicros: Int64
    let currency: CurrencyCode
    /// The wallet the USDC went to, in base58: "Sent on Solana to 83udh…vMJD".
    let destination: String
    /// Whether the screen plays its haptic. False when the outcome was only read back on resume
    /// (Q35).
    let celebrate: Bool
}

nonisolated enum WithdrawSubmissionState: Equatable {
    case idle
    /// 4.1, "Submitting withdrawal…". `startedAt` is the swipe.
    case submitting(startedAt: Date)
    /// 4.2, "Still Processing": 30 seconds after the swipe, or an outcome no read can settle yet.
    case stillProcessing
    /// 4.4, "Withdrawal Sent".
    case succeeded(WithdrawReceipt)
    case failed(WithdrawFailureRoute)
}

// MARK: - Coordinator -

/// Runs a swiped Withdraw v2 plan: prices every leg, sells each non-Dollars one into Dollars in
/// order, waiting for each to finalize, then sends the Dollars out as USDC and waits for the send
/// to finalize.
///
/// Every swap's ids are kept in ``WithdrawSubmissionStore`` before its call, so a retry, a
/// status check or a relaunch finds the same swaps. Only ``submit(terms:address:)`` starts or
/// funds a swap; ``checkStatus()`` and ``resume()`` only read.
///
/// A failure is known only when the server or the client refused the call, or the swap itself
/// read back failed. Anything else stays at 4.2 with its ids kept.
@MainActor
@Observable
final class WithdrawSubmissionCoordinator {

    struct Timing: Sendable {
        /// The bound on one swap or balance call.
        var callTimeout: Duration = .seconds(60)
        /// The bound on one wait for a swap to finalize.
        var waitTimeout: Duration = .seconds(150)
        /// How many balance reads the delivery wait makes after the sells.
        var deliveryChecks = 20
        /// The time between delivery reads.
        var deliveryInterval: Duration = .seconds(1)
        /// When 4.2 opens, counted from the swipe (Q14).
        var stillProcessingAfter: TimeInterval = 30
        /// How long a call that never returned can still land: past its blockhash's life.
        var landingWindow: TimeInterval = 120
        /// How long after a sell finalized its Dollars may have been spent elsewhere, so a changed
        /// source balance alone proves the balances caught up.
        var deliveryEscape: TimeInterval = 600
    }

    private(set) var state: WithdrawSubmissionState = .idle

    @ObservationIgnored private let transport: any WithdrawTransport
    @ObservationIgnored private let store: WithdrawSubmissionStore
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    /// The run a swipe started, while it runs.
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var clock: Task<Void, Never>?
    @ObservationIgnored private var swipe: Swipe?

    /// The swipe the state on screen describes. Outcomes name the swipe they belong to, so a late
    /// read of an earlier one can't finish this one.
    private struct Swipe {
        let id = UUID()
        let terms: WithdrawReviewedTerms
        let address: PublicKey
        let startedAt: Date
        /// The attempt this swipe keeps, once every leg was priced.
        var attempt: WithdrawSubmissionStore.Attempt?
        /// Set once the swipe reached an outcome, so a status check and the run it races never
        /// both conclude it.
        var concluded = false
    }

    init(
        transport: any WithdrawTransport,
        store: WithdrawSubmissionStore,
        timing: Timing = Timing(),
        now: @escaping @MainActor () -> Date = { Date() },
        sleep: @escaping @Sendable (Duration) async throws -> Void = { try await Task.sleep(for: $0) }
    ) {
        self.transport = transport
        self.store = store
        self.timing = timing
        self.now = now
        self.sleep = sleep
    }

    /// Whether a swipe's run is in progress.
    var isRunning: Bool { running != nil }

    // MARK: - Swipe -

    /// Runs `terms` to `address`, returning when the run reaches an outcome. Fits
    /// ``WithdrawReviewModel``'s `onSubmit`. A call while a run is in progress is ignored, so a
    /// second swipe never starts a second send. When another coordinator's withdrawal holds the
    /// account, waits for it and then asks for a fresh review, since that one moved the balances.
    func submit(terms: WithdrawReviewedTerms, address: PublicKey) async {
        if let running {
            logger.info("Ignored a submit while a withdrawal runs")
            await running.value
            return
        }
        let swipe = Swipe(terms: terms, address: address, startedAt: now())
        self.swipe = swipe
        state = .submitting(startedAt: swipe.startedAt)
        startClock()
        let run = Task { @MainActor [weak self] in
            guard let self else { return }
            let contended = store.isBusy
            await store.exclusively {
                let outcome: Outcome = contended ? .failed(.balanceChanged, nil) : await self.execute(swipe)
                self.conclude(outcome, for: swipe.id, celebrate: true)
            }
        }
        running = run
        await run.value
        running = nil
    }

    // MARK: - Status -

    /// 4.2's Check Status: reads the kept swaps and draws what they say. Never starts or funds a
    /// swap (Q17).
    func checkStatus() async {
        await readBack(celebrate: true)
    }

    /// Re-reads the clock and the kept swaps when the app comes back to the foreground. Draws the
    /// latest state with no haptic and submits nothing (Q35).
    func resume() async {
        refreshClock()
        await readBack(celebrate: false)
    }

    /// Opens 4.2 once 30 seconds have passed since the swipe, in wall-clock time, time in the
    /// background included (Q48).
    func refreshClock() {
        guard case let .submitting(startedAt) = state else { return }
        if now().timeIntervalSince(startedAt) >= timing.stillProcessingAfter {
            state = .stillProcessing
        }
    }

    /// Sleeps until 4.2 is due and checks the wall clock again on each wake, since a sleep can end
    /// before the wall clock gets there.
    private func startClock() {
        clock?.cancel()
        clock = Task { @MainActor [weak self, sleep] in
            while let wait = self?.nextClockWait() {
                do {
                    try await sleep(wait)
                } catch {
                    return
                }
                guard !Task.isCancelled else { return }
                self?.refreshClock()
            }
        }
    }

    /// How long until 4.2 is due, or nil when the state no longer waits for it.
    private func nextClockWait() -> Duration? {
        guard case let .submitting(startedAt) = state else { return nil }
        let remaining = timing.stillProcessingAfter - now().timeIntervalSince(startedAt)
        // Bounded both ways, so a clock set back can't sleep for hours and a wake just short of
        // the deadline still waits.
        let bounded = min(max(remaining, 0.001), timing.stillProcessingAfter)
        return .milliseconds(Int((bounded * 1000).rounded(.up)))
    }

    // MARK: - Outcomes -

    private enum Outcome {
        case sent(WithdrawSubmissionStore.Attempt)
        /// An earlier withdrawal with other terms turned out to have been sent. This swipe sent
        /// nothing and needs a fresh review.
        case retired(WithdrawSubmissionStore.Attempt)
        /// No read can settle it yet: 4.2.
        case unknown
        case failed(WithdrawFailureRoute, Error?)
    }

    private func conclude(_ outcome: Outcome, for id: UUID, celebrate: Bool) {
        guard let swipe, swipe.id == id, !swipe.concluded else { return }
        clock?.cancel()
        switch outcome {
        case .unknown:
            state = .stillProcessing
        case .sent(let sent):
            self.swipe?.concluded = true
            finish(sent)
            state = .succeeded(receipt(for: sent, celebrate: celebrate))
        case .retired(let earlier):
            finish(earlier)
            fail(swipe, route: .balanceChanged, error: nil)
        case .failed(let route, let error):
            fail(swipe, route: route, error: error)
        }
    }

    /// Forgets a sent attempt and fires its event, unless another reader already did either.
    private func finish(_ sent: WithdrawSubmissionStore.Attempt) {
        guard let kept = store.remove(id: sent.id), !kept.reported else { return }
        transport.trackWithdrawal(amountMicros: kept.amountMicros, currency: currency(of: kept), successful: true, error: nil)
    }

    private func fail(_ swipe: Swipe, route: WithdrawFailureRoute, error: Error?) {
        self.swipe?.concluded = true
        let failure = error ?? WithdrawSubmissionFailure(route: route)
        let attempt = swipe.attempt ?? store.attempt
        transport.reportFailure(failure, metadata: [
            "route": "\(route)",
            "amountMicros": "\(swipe.terms.amountMicros)",
            "sells": "\(attempt?.sells.count ?? 0)",
            "completedSells": "\(attempt?.completedSells.count ?? 0)",
            "sendStarted": "\(attempt?.send != nil)",
        ])
        let isKept = swipe.attempt != nil && store.attempt?.id == swipe.attempt?.id
        if !isKept || store.markReported(id: swipe.attempt!.id) {
            transport.trackWithdrawal(amountMicros: swipe.terms.amountMicros, currency: swipe.terms.currency, successful: false, error: failure)
        }
        state = .failed(route)
    }

    private func receipt(for attempt: WithdrawSubmissionStore.Attempt, celebrate: Bool) -> WithdrawReceipt {
        WithdrawReceipt(
            receiveMicros: attempt.receiveMicros,
            usdcMicros: attempt.usdcMicros,
            currency: currency(of: attempt),
            destination: attempt.destination,
            celebrate: celebrate
        )
    }

    private func currency(of attempt: WithdrawSubmissionStore.Attempt) -> CurrencyCode {
        CurrencyCode(rawValue: attempt.currency) ?? .usd
    }

    // MARK: - Run -

    private func execute(_ swipe: Swipe) async -> Outcome {
        let terms = swipe.terms
        guard terms.plan.status == .ok, let reviewedReceive = terms.plan.receiveMicros else {
            return .failed(.balanceChanged, nil)
        }

        // 1. Settle what an earlier attempt left before planning anything new (Q2, Q3).
        let carried: Carried
        switch await settleKept(for: swipe) {
        case .stop(let outcome): return outcome
        case .proceed(let value): carried = value
        }

        // 2. Check the rate, balances, fee and allocation, and price every leg, before any money
        // moves.
        let authorization: WithdrawAuthorization
        switch await authorize(terms, reviewedReceive: reviewedReceive) {
        case .success(let value): authorization = value
        case .failure(let refusal): return outcome(refusal.route, refusal.error, carried: carried)
        }

        // 3. Keep every id before the first call.
        var unseen = carried.unseen
        let sells = authorization.sells.map { sell in
            let earlier = unseen.firstIndex { $0.source == sell.source && $0.quarks == sell.quarks }.map { unseen.remove(at: $0) }
            return WithdrawSubmissionStore.KeptSell(
                source: sell.source,
                quarks: sell.quarks,
                netQuarks: sell.netQuarks,
                ids: earlier?.ids ?? .generate(),
                mayLandUntil: earlier?.mayLandUntil
            )
        }
        // A sell this plan doesn't repeat can still land and change what there is to send.
        guard unseen.isEmpty else { return .unknown }
        var attempt = WithdrawSubmissionStore.Attempt(
            id: UUID(),
            startedAt: swipe.startedAt,
            amountMicros: terms.amountMicros,
            receiveMicros: reviewedReceive,
            currency: terms.currency.rawValue,
            destination: swipe.address.base58,
            authorization: authorization,
            sells: sells,
            send: carried.send
        )
        guard store.begin(attempt, replacing: carried.keptID) else {
            return outcome(.balanceChanged, nil, carried: carried)
        }
        self.swipe?.attempt = attempt

        // 4. Sell each currency in order, waiting for each to finalize.
        for (index, sell) in authorization.sells.enumerated() {
            let settlement = await run(.sell(index), of: &attempt) { [transport] ids in
                try await transport.sell(sell, under: authorization, swapID: ids.swap, fundingIntentID: ids.funding)
            }
            switch settlement {
            case .finalized:
                attempt.sells[index].finalizedAt = now()
                guard persist(attempt) else { return .failed(.partiallyConverted, nil) }
            case .unknown:
                return .unknown
            case .abandoned:
                return .failed(partial(.balanceChanged, attempt: attempt, carried: carried), nil)
            case .failed(let route, let error):
                return .failed(partial(route, attempt: attempt, carried: carried), error)
            }
        }

        // 5. Wait for the balances to show every sale and enough Dollars.
        if !attempt.sells.isEmpty {
            guard await provesDelivery(of: attempt, covering: authorization.amountQuarks) else {
                return .failed(.partiallyConverted, nil)
            }
            for index in attempt.sells.indices { attempt.sells[index].delivered = true }
            guard persist(attempt) else { return .failed(.partiallyConverted, nil) }
        }

        // 6. Send.
        if attempt.send == nil {
            attempt.send = WithdrawSubmissionStore.KeptSend(ids: .generate())
        }
        let settlement = await run(.send, of: &attempt) { [transport] ids in
            try await transport.send(authorization, destination: swipe.address, swapID: ids.swap, fundingIntentID: ids.funding)
        }
        switch settlement {
        case .finalized:
            return .sent(attempt)
        case .unknown:
            return .unknown
        case .abandoned:
            return .failed(partial(.balanceChanged, attempt: attempt, carried: carried), nil)
        case .failed(let route, let error):
            return .failed(partial(route, attempt: attempt, carried: carried), error)
        }
    }

    private struct Refusal: Error {
        let route: WithdrawFailureRoute
        var error: Error?
    }

    /// Prices `terms` against refreshed balances, or says why the swipe can't run as reviewed.
    private func authorize(_ terms: WithdrawReviewedTerms, reviewedReceive: Int64) async -> Result<WithdrawAuthorization, Refusal> {
        do {
            let funds = try await bounded { [transport] in try await transport.refreshedFunds() }
            guard funds.currency == terms.currency, funds.rate.fx == terms.fx,
                  let plan = funds.plan(amountMicros: terms.amountMicros) else {
                return .failure(Refusal(route: .balanceChanged))
            }
            switch plan.status {
            case .ok:
                break
            case .belowMinimum:
                return .failure(Refusal(route: .feeExceedsAmount(onlyDone: funds.moneyState == .atOrBelowFee)))
            case .overCeiling, .preflightFailed:
                return .failure(Refusal(route: .balanceChanged))
            }
            guard Self.sameAllocation(plan, terms.plan),
                  plan.receiveMicros == reviewedReceive,
                  funds.feeMicros == terms.feeMicros,
                  funds.fee.quarks == terms.feeQuarks else {
                return .failure(Refusal(route: .balanceChanged))
            }
            return .success(try await bounded { [transport] in try await transport.prepare(terms, funds: funds) })
        } catch {
            return .failure(Refusal(route: WithdrawCallFailure(error).route ?? .swipeAgain, error: error))
        }
    }

    /// Whether `fresh` takes the same amounts from the same currencies in the same order.
    private static func sameAllocation(_ fresh: WithdrawFundingPlan, _ reviewed: WithdrawFundingPlan) -> Bool {
        fresh.legs.map { [$0.source, "\($0.conversion)", "\($0.soldMicros)"] }
            == reviewed.legs.map { [$0.source, "\($0.conversion)", "\($0.soldMicros)"] }
    }

    /// `route`, or 4.3d once anything was converted.
    private func partial(_ route: WithdrawFailureRoute, attempt: WithdrawSubmissionStore.Attempt, carried: Carried) -> WithdrawFailureRoute {
        attempt.completedSells.isEmpty && !carried.converted ? route : .partiallyConverted
    }

    /// A failure before this swipe kept anything: 4.2 while an earlier call can still land, else
    /// 4.3d when an earlier sell finished during this run, else `route`.
    private func outcome(_ route: WithdrawFailureRoute, _ error: Error?, carried: Carried) -> Outcome {
        if !carried.unseen.isEmpty || carried.send?.mayLand(at: now()) == true { return .unknown }
        return .failed(carried.converted ? .partiallyConverted : route, error)
    }

    // MARK: - Kept attempt -

    /// What an earlier attempt hands to this one.
    private struct Carried {
        /// The attempt this swipe's replaces.
        var keptID: UUID?
        /// Sells the server doesn't know yet but may still receive.
        var unseen: [WithdrawSubmissionStore.KeptSell] = []
        /// The ids of a send with the same terms, which the server doesn't know.
        var send: WithdrawSubmissionStore.KeptSend?
        /// Whether an earlier sell read back finalized during this run.
        var converted = false
    }

    private enum Kept {
        case stop(Outcome)
        case proceed(Carried)
    }

    /// Settles every swap the kept attempt started, finishing what the server holds, before the
    /// swipe plans anything new.
    private func settleKept(for swipe: Swipe) async -> Kept {
        guard var kept = store.attempt else { return .proceed(Carried()) }
        var carried = Carried(keptID: kept.id)

        var pending: [PendingWithdrawSwap] = []
        if kept.send != nil || kept.sells.contains(where: { !$0.completed }) {
            do {
                pending = try await bounded { [transport] in try await transport.pendingSwaps() }
            } catch {
                return .stop(.unknown)
            }
        }

        if let send = kept.send {
            let isSame = Self.sameTerms(kept, swipe)
            switch await settle(.send, of: kept, pending: pending) {
            case .finalized:
                return .stop(isSame ? .sent(kept) : .retired(kept))
            case .inFlight, .unreadable:
                return .stop(.unknown)
            case .failed:
                break
            case .none:
                if isSame {
                    carried.send = send
                } else if send.mayLand(at: now()) {
                    return .stop(.unknown)
                }
            case .created where !isSame:
                // Only this device can fund it, and it no longer matches what was reviewed.
                if send.mayLand(at: now()) { return .stop(.unknown) }
            case .created:
                switch await recover(.send, of: &kept, pending: pending) {
                case .finalized: return .stop(.sent(kept))
                case .unknown: return .stop(.unknown)
                case .failed(let route, let error): return .stop(.failed(route, error))
                case .abandoned: break
                }
            }
        }

        for index in kept.sells.indices where !kept.sells[index].completed {
            var settlement: Settlement
            switch await settle(.sell(index), of: kept, pending: pending) {
            case .finalized:
                settlement = .finalized
            case .created:
                settlement = await recover(.sell(index), of: &kept, pending: pending)
            case .failed:
                settlement = .abandoned
            case .inFlight, .unreadable:
                settlement = .unknown
            case .none:
                settlement = .abandoned
                if kept.sells[index].mayLand(at: now()) { carried.unseen.append(kept.sells[index]) }
            }
            switch settlement {
            case .finalized:
                kept.sells[index].finalizedAt = now()
                carried.converted = true
                guard persist(kept) else { return .stop(.failed(.partiallyConverted, nil)) }
            case .unknown:
                return .stop(.unknown)
            case .failed(let route, let error):
                return .stop(outcome(route, error, carried: carried))
            case .abandoned:
                break
            }
        }

        // A finalized sell can be missing from the balances for a while. Planning before they show
        // it would sell the same currency again.
        if kept.sells.contains(where: { $0.completed && !$0.delivered }) {
            guard await provesDelivery(of: kept, covering: nil) else {
                return .stop(.failed(.partiallyConverted, nil))
            }
            for index in kept.sells.indices where kept.sells[index].completed { kept.sells[index].delivered = true }
            guard persist(kept) else { return .stop(.failed(.balanceChanged, nil)) }
        }
        return .proceed(carried)
    }

    /// Whether `attempt` sends exactly what `swipe` reviewed, to the same wallet.
    private static func sameTerms(_ attempt: WithdrawSubmissionStore.Attempt, _ swipe: Swipe) -> Bool {
        attempt.amountMicros == swipe.terms.amountMicros
            && attempt.currency == swipe.terms.currency.rawValue
            && attempt.authorization.amountQuarks == swipe.terms.amountQuarks
            && attempt.authorization.feeQuarks == swipe.terms.feeQuarks
            && attempt.destination == swipe.address.base58
    }

    // MARK: - Delivery -

    /// Whether one refreshed snapshot shows every finished sale: each source down by what was sold,
    /// and the Dollars up. `amount` is what the Dollars must cover, or nil to compare them with
    /// what the sales were priced to deliver.
    private func provesDelivery(of attempt: WithdrawSubmissionStore.Attempt, covering amount: UInt64?) async -> Bool {
        for check in 0..<timing.deliveryChecks {
            if check > 0 { try? await sleep(timing.deliveryInterval) }
            guard let funds = try? await bounded({ [transport] in try await transport.refreshedFunds() }) else { continue }
            if isDelivered(attempt, in: funds, covering: amount) { return true }
        }
        return false
    }

    private func isDelivered(_ attempt: WithdrawSubmissionStore.Attempt, in funds: WithdrawEntryFunds, covering amount: UInt64?) -> Bool {
        let sells = attempt.sells.filter { $0.completed && !$0.delivered }
        let before = attempt.authorization.holdingsBefore
        let held = { (source: String) in funds.holdings[source] ?? 0 }
        let debited = sells.allSatisfy { sell in
            let (left, underflow) = (before[sell.source] ?? 0).subtractingReportingOverflow(sell.quarks)
            return held(sell.source) <= (underflow ? 0 : left)
        }
        let dollars = held(WithdrawEntryFunds.dollarsID)
        if let amount { return debited && dollars >= amount }

        // The chain can pay slightly less than the quote, so most of the priced proceeds is enough.
        let proceeds = sells.reduce(0) { $0 + $1.netQuarks }
        if debited, dollars >= (before[WithdrawEntryFunds.dollarsID] ?? 0) + proceeds / 100 * 95 { return true }

        // Long after the sale the proceeds may have been spent, or more of the source received.
        return sells.allSatisfy { sell in
            guard let finalizedAt = sell.finalizedAt else { return false }
            return now().timeIntervalSince(finalizedAt) >= timing.deliveryEscape
                && held(sell.source) != before[sell.source] ?? 0
        }
    }

    // MARK: - Swaps -

    /// One of an attempt's swaps.
    private enum Leg: Equatable {
        case sell(Int)
        case send
    }

    /// What a leg's swap came to, after everything this run did about it.
    private enum Settlement {
        case finalized
        /// It may still move money.
        case unknown
        case failed(WithdrawFailureRoute, Error?)
        /// Nothing funded it and nothing will, so its ids can be dropped.
        case abandoned
    }

    /// What the server says about a swap right now.
    private enum Landing: Equatable {
        case none, created, inFlight, finalized, failed, unreadable
    }

    private struct CallIDs: Sendable {
        let swap: SwapId
        let funding: PublicKey
    }

    private func ids(of leg: Leg, in attempt: WithdrawSubmissionStore.Attempt) -> WithdrawSubmissionStore.KeptIDs? {
        switch leg {
        case .sell(let index): attempt.sells[index].ids
        case .send: attempt.send?.ids
        }
    }

    private func mayLandUntil(_ leg: Leg, in attempt: WithdrawSubmissionStore.Attempt) -> Date? {
        switch leg {
        case .sell(let index): attempt.sells[index].mayLandUntil
        case .send: attempt.send?.mayLandUntil
        }
    }

    private func mayLand(_ leg: Leg, in attempt: WithdrawSubmissionStore.Attempt) -> Bool {
        mayLandUntil(leg, in: attempt).map { $0 > now() } ?? false
    }

    private func setMayLandUntil(_ date: Date?, for leg: Leg, in attempt: inout WithdrawSubmissionStore.Attempt) {
        switch leg {
        case .sell(let index): attempt.sells[index].mayLandUntil = date
        case .send: attempt.send?.mayLandUntil = date
        }
    }

    /// Writes `attempt` when it is still the one kept, and returns whether it was.
    private func persist(_ attempt: WithdrawSubmissionStore.Attempt) -> Bool {
        guard store.save(attempt) else { return false }
        if swipe?.attempt?.id == attempt.id { swipe?.attempt = attempt }
        return true
    }

    /// Starts a leg and waits for it to finalize. Ids an earlier call used are read first, so a
    /// swap the server already holds is finished rather than started again.
    private func run(
        _ leg: Leg,
        of attempt: inout WithdrawSubmissionStore.Attempt,
        start: @escaping @MainActor @Sendable (CallIDs) async throws -> Void
    ) async -> Settlement {
        guard let ids = ids(of: leg, in: attempt), let swap = ids.swap, let funding = ids.fundingIntent else {
            return .failed(.swipeAgain, nil)
        }
        if mayLandUntil(leg, in: attempt) != nil {
            switch await landing(of: swap) {
            case .none: break
            case .finalized: return .finalized
            case .inFlight: return await wait(for: swap, leg: leg)
            case .failed: return .failed(.couldNotComplete, nil)
            case .unreadable: return .unknown
            case .created:
                guard let pending = try? await bounded({ [transport] in try await transport.pendingSwaps() }) else { return .unknown }
                return await recover(leg, of: &attempt, pending: pending)
            }
        }
        return await call(leg, of: &attempt, swap: swap) { try await start(CallIDs(swap: swap, funding: funding)) }
    }

    /// Makes one call that can move money, keeping until when it can land before it is sent.
    private func call(
        _ leg: Leg,
        of attempt: inout WithdrawSubmissionStore.Attempt,
        swap: SwapId,
        _ body: @escaping @MainActor @Sendable () async throws -> Void
    ) async -> Settlement {
        let earlier = mayLandUntil(leg, in: attempt)
        setMayLandUntil(now() + timing.landingWindow, for: leg, in: &attempt)
        guard persist(attempt) else { return .failed(.balanceChanged, nil) }

        do {
            try await bounded(body)
            return await wait(for: swap, leg: leg)
        } catch {
            let failure = WithdrawCallFailure(error)
            switch failure {
            case .unknown:
                setMayLandUntil(now() + timing.landingWindow, for: leg, in: &attempt)
            case .refused:
                // This call can't land, but one made before it still might.
                setMayLandUntil(earlier, for: leg, in: &attempt)
            }
            _ = persist(attempt)

            let mayLand = mayLand(leg, in: attempt)
            if !mayLand, let route = failure.route { return .failed(route, error) }
            switch await landing(of: swap) {
            case .finalized: return .finalized
            case .inFlight: return await wait(for: swap, leg: leg)
            case .failed: return .failed(.couldNotComplete, error)
            case .unreadable: return .unknown
            case .none: return mayLand ? .unknown : .failed(.swipeAgain, error)
            case .created: return mayLand ? .unknown : .failed(leg == .send ? .couldNotComplete : .swipeAgain, error)
            }
        }
    }

    /// Funds a swap the server holds in CREATED, when its recorded terms are exactly the ones kept
    /// and the balances still cover it. Never starts a swap.
    private func recover(
        _ leg: Leg,
        of attempt: inout WithdrawSubmissionStore.Attempt,
        pending: [PendingWithdrawSwap]
    ) async -> Settlement {
        guard let ids = ids(of: leg, in: attempt), let swap = ids.swap, let funding = ids.fundingIntent else {
            return .unknown
        }
        guard let match = pending.first(where: { $0.swapID == swap }), isExact(match, funding: funding, leg: leg, attempt: attempt) else {
            logger.warning("A created swap doesn't match its kept terms", metadata: [
                "swapId": "\(swap)",
                "isListed": "\(pending.contains { $0.swapID == swap })",
            ])
            return mayLand(leg, in: attempt) ? .unknown : .abandoned
        }

        let funds: WithdrawEntryFunds
        do {
            funds = try await bounded { [transport] in try await transport.refreshedFunds() }
        } catch {
            return mayLand(leg, in: attempt) ? .unknown : .failed(WithdrawCallFailure(error).route ?? .swipeAgain, error)
        }
        if leg == .send {
            guard funds.currency == currency(of: attempt), funds.fee.quarks == attempt.authorization.feeQuarks else {
                return mayLand(leg, in: attempt) ? .unknown : .failed(.balanceChanged, nil)
            }
        }
        guard (funds.holdings[match.fromMint.base58] ?? 0) >= match.fundingQuarks else {
            return mayLand(leg, in: attempt) ? .unknown : .abandoned
        }

        // The swap may have moved on during those reads.
        switch await landing(of: swap) {
        case .created:
            let currency = currency(of: attempt)
            return await call(leg, of: &attempt, swap: swap) { [transport] in
                try await transport.fund(match, fundingIntentID: funding, currency: currency)
            }
        case .finalized: return .finalized
        case .inFlight: return await wait(for: swap, leg: leg)
        case .failed: return .failed(.couldNotComplete, nil)
        case .none, .unreadable: return .unknown
        }
    }

    /// Whether the server recorded exactly the kept mints, quantities, fee, funding id and wallet.
    private func isExact(_ pending: PendingWithdrawSwap, funding: PublicKey, leg: Leg, attempt: WithdrawSubmissionStore.Attempt) -> Bool {
        guard pending.fundingIntentID == funding else { return false }
        switch leg {
        case .sell(let index):
            let sell = attempt.sells[index]
            return pending.fromMint.base58 == sell.source
                && pending.toMint == .usdf
                && pending.amountQuarks == sell.quarks
                && pending.feeQuarks == 0
                && pending.destinationOwner == nil
        case .send:
            return pending.fromMint == .usdf
                && pending.toMint == .usdc
                && pending.amountQuarks == attempt.authorization.netQuarks
                && pending.feeQuarks == attempt.authorization.feeQuarks
                && pending.destinationOwner?.base58 == attempt.destination
        }
    }

    // MARK: - Reads -

    private func landing(of swap: SwapId) async -> Landing {
        do {
            switch try await bounded({ [transport] in try await transport.state(of: swap) }) {
            case nil: return .none
            case .created: return .created
            case .finalized: return .finalized
            case .failed, .cancelled: return .failed
            case .unknown, .funding, .funded, .submitting, .cancelling: return .inFlight
            }
        } catch {
            return .unreadable
        }
    }

    /// A kept swap's landing, waiting for one in progress. A swap GetSwap doesn't know yet but
    /// GetPendingSwaps lists is the state listed.
    private func settle(_ leg: Leg, of attempt: WithdrawSubmissionStore.Attempt, pending: [PendingWithdrawSwap]) async -> Landing {
        guard let swap = ids(of: leg, in: attempt)?.swap else { return .unreadable }
        var landing = await landing(of: swap)
        if landing == .none, let listed = pending.first(where: { $0.swapID == swap }) {
            landing = listed.state == .created ? .created : .inFlight
        }
        guard landing == .inFlight || landing == .unreadable else { return landing }
        switch await wait(for: swap, leg: leg) {
        case .finalized: return .finalized
        case .failed: return .failed
        case .unknown, .abandoned: return .unreadable
        }
    }

    private func wait(for swap: SwapId, leg: Leg) async -> Settlement {
        let state: SwapState
        do {
            state = try await withDeadline(.now + timing.waitTimeout) { @MainActor [transport] in
                try await transport.waitForTerminalState(of: swap, isSend: leg == .send)
            }
        } catch {
            return .unknown
        }
        switch state {
        case .finalized: return .finalized
        case .failed, .cancelled: return .failed(.couldNotComplete, nil)
        case .unknown, .created, .funding, .funded, .submitting, .cancelling: return .unknown
        }
    }

    private func bounded<T: Sendable>(_ call: @escaping @MainActor @Sendable () async throws -> T) async throws -> T {
        try await withDeadline(.now + timing.callTimeout) { @MainActor in try await call() }
    }

    // MARK: - Read back -

    /// Draws what the server says about the swipe on screen, or about the earlier attempt it waits
    /// on. Starts, funds and keeps nothing.
    private func readBack(celebrate: Bool) async {
        switch state {
        case .submitting, .stillProcessing: break
        case .idle, .succeeded, .failed: return
        }
        guard let swipe, !swipe.concluded else { return }

        let kept = store.attempt
        let isOwn = swipe.attempt != nil
        guard let attempt = kept?.id == swipe.attempt?.id ? kept : (swipe.attempt ?? kept) else {
            // The earlier withdrawal this swipe waited on was settled elsewhere.
            if isIdle { conclude(.failed(.balanceChanged, nil), for: swipe.id, celebrate: celebrate) }
            return
        }

        let outcome: Outcome?
        if let send = attempt.send {
            outcome = switch await sendReading(send) {
            case .finalized: isOwn || Self.sameTerms(attempt, swipe) ? .sent(attempt) : .retired(attempt)
            case .moving: nil
            case .settled: .failed(settledRoute(isOwn: isOwn, converted: !attempt.completedSells.isEmpty), nil)
            }
        } else {
            outcome = await sellsReading(attempt).map { .failed(settledRoute(isOwn: isOwn, converted: $0), nil) }
        }

        switch outcome {
        case nil:
            return
        case .sent where isOwn:
            // The run would only read the same thing, so there is no reason to wait for it.
            conclude(outcome!, for: swipe.id, celebrate: celebrate)
        case .sent, .retired, .unknown, .failed:
            guard isIdle else { return }
            conclude(outcome!, for: swipe.id, celebrate: celebrate)
        }
    }

    /// Whether no withdrawal runs for the account, so a read describes a settled attempt.
    private var isIdle: Bool { !isRunning && !store.isBusy }

    private func settledRoute(isOwn: Bool, converted: Bool) -> WithdrawFailureRoute {
        if converted { return .partiallyConverted }
        return isOwn ? .couldNotComplete : .swipeAgain
    }

    private enum Reading {
        case finalized
        /// It may still move money.
        case moving
        /// It failed, or nothing funded it and nothing will.
        case settled
    }

    private func reading(of ids: WithdrawSubmissionStore.KeptIDs, mayLand: Bool) async -> Reading {
        guard let swap = ids.swap else { return .moving }
        switch await landing(of: swap) {
        case .finalized: return .finalized
        case .failed: return .settled
        case .none, .created: return mayLand ? .moving : .settled
        case .inFlight, .unreadable: return .moving
        }
    }

    private func sendReading(_ send: WithdrawSubmissionStore.KeptSend) async -> Reading {
        await reading(of: send.ids, mayLand: send.mayLand(at: now()))
    }

    /// Whether anything was converted, or nil while a sell may still move money.
    private func sellsReading(_ attempt: WithdrawSubmissionStore.Attempt) async -> Bool? {
        var converted = false
        for sell in attempt.sells {
            if sell.completed {
                converted = true
                continue
            }
            switch await reading(of: sell.ids, mayLand: sell.mayLand(at: now())) {
            case .finalized: converted = true
            case .moving: return nil
            case .settled: break
            }
        }
        return converted
    }
}

/// The error reported for a failure no thrown error describes, such as a plan that changed.
nonisolated struct WithdrawSubmissionFailure: Error, Equatable {
    let route: WithdrawFailureRoute
}
