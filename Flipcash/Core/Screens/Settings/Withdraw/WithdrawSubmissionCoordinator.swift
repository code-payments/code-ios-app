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
    /// Starts a sell of `micros` of `source`, in `currency`, into Dollars under the given ids.
    /// Returns once the funding intent is submitted.
    func sell(source: PublicKey, micros: Int64, currency: CurrencyCode, swapID: SwapId, fundingIntentID: PublicKey) async throws
    /// Starts the send of `amountMicros` of Dollars, in `currency`, out as USDC to `destination`,
    /// less the flat fee, under the given ids. Returns once the funding intent is submitted.
    /// Throws ``WithdrawTransportError/quoteChanged``, before signing, when the fee is no longer
    /// `feeMicros` or the Dollars no longer cover `amountMicros`.
    func send(amountMicros: Int64, feeMicros: Int64, currency: CurrencyCode, destination: PublicKey, swapID: SwapId, fundingIntentID: PublicKey) async throws
    /// The account's swaps waiting on their funding (GetPendingSwaps).
    func pendingSwaps() async throws -> [PendingCollectionSwap]
    /// Funds `pending` under the funding intent id the server recorded for it.
    func fund(_ pending: PendingCollectionSwap, fundingIntentID: PublicKey, currency: CurrencyCode) async throws
    /// The swap's state, or nil when the server has none under `swapID` (GetSwap).
    func state(of swapID: SwapId) async throws -> SwapState?
    /// Polls the swap until it is terminal or the poll budget is spent, returning the last state.
    func waitForTerminalState(of swapID: SwapId) async throws -> SwapState
    /// Reports a failed withdrawal to error reporting.
    func reportFailure(_ error: Error, metadata: [String: String])
    /// Fires the Withdrawal analytics event for `amountMicros` in `currency`, or in the display
    /// currency when nil.
    func trackWithdrawal(amountMicros: Int64, currency: CurrencyCode?, successful: Bool, error: Error?)
}

nonisolated enum WithdrawTransportError: Error, Equatable {
    /// No fresh rate or pinned state was available, so nothing was signed.
    case rateUnavailable
    /// The fee or the Dollars held changed after the pre-money check, so nothing was signed.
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

/// Runs a swiped Withdraw v2 plan: sells each non-Dollars leg into Dollars in order, waiting for
/// each to finalize, then sends the Dollars out as USDC and waits for the send to finalize.
///
/// Every swap's ids are kept in ``WithdrawSubmissionStore`` before its call, so a retry, a
/// status check or a relaunch finds the same swaps. Only ``submit(plan:address:)`` starts or
/// funds a swap; ``checkStatus()`` and ``resume()`` only read.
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
        /// How long a send whose call never returned can still land: past its blockhash's life.
        var sendLandingWindow: TimeInterval = 120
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
    /// Set once the current attempt reached an outcome, so a status check and the run it races
    /// never both conclude it.
    @ObservationIgnored private var concluded = false
    /// What the current attempt's failure is reported and tracked as.
    @ObservationIgnored private var subject: Subject?

    private struct Subject {
        let amountMicros: Int64
        var currency: CurrencyCode?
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

    /// Runs `plan` to `address`, returning when the run reaches an outcome. Fits
    /// ``WithdrawReviewModel``'s `onSubmit`. A call while a run is in progress is ignored, so a
    /// second swipe never starts a second send.
    func submit(plan: WithdrawFundingPlan, address: PublicKey) async {
        if let running {
            logger.info("Ignored a submit while a withdrawal runs")
            await running.value
            return
        }
        let startedAt = now()
        concluded = false
        subject = Subject(amountMicros: plan.legs.reduce(0) { $0 + $1.deliveredMicros })
        state = .submitting(startedAt: startedAt)
        startClock(from: startedAt)
        let run = Task { @MainActor [weak self] in
            guard let self else { return }
            let outcome = await self.execute(plan: plan, address: address, startedAt: startedAt)
            self.conclude(outcome, celebrate: true)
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

    /// Re-reads the clock and, with no run in progress, the kept swaps, when the app comes back
    /// to the foreground. Draws the latest state with no haptic and submits nothing (Q35).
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

    private func startClock(from startedAt: Date) {
        clock?.cancel()
        let remaining = max(0, timing.stillProcessingAfter - now().timeIntervalSince(startedAt))
        clock = Task { @MainActor [weak self, sleep] in
            try? await sleep(.milliseconds(Int(remaining * 1000)))
            guard !Task.isCancelled else { return }
            self?.refreshClock()
        }
    }

    // MARK: - Outcomes -

    private enum Outcome {
        case sent(WithdrawSubmissionStore.Attempt)
        /// No read can settle it yet: 4.2.
        case unknown
        case failed(WithdrawFailureRoute, Error?)
    }

    private func conclude(_ outcome: Outcome, celebrate: Bool) {
        guard !concluded else { return }
        switch outcome {
        case .unknown:
            state = .stillProcessing
            return
        case .sent(let sent):
            concluded = true
            clock?.cancel()
            if !sent.reported {
                transport.trackWithdrawal(amountMicros: sent.amountMicros, currency: currency(of: sent), successful: true, error: nil)
            }
            store.clear()
            state = .succeeded(receipt(for: sent, celebrate: celebrate))
        case .failed(let route, let error):
            concluded = true
            clock?.cancel()
            let failure = error ?? WithdrawSubmissionFailure(route: route)
            let attempt = store.attempt
            transport.reportFailure(failure, metadata: [
                "route": "\(route)",
                "amountMicros": "\(subject?.amountMicros ?? 0)",
                "sells": "\(attempt?.sells.count ?? 0)",
                "completedSells": "\(attempt?.completedSells.count ?? 0)",
                "sendStarted": "\(attempt?.send != nil)",
            ])
            if let subject {
                transport.trackWithdrawal(amountMicros: subject.amountMicros, currency: subject.currency, successful: false, error: failure)
            }
            store.update { $0.reported = true }
            state = .failed(route)
        }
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

    private func execute(plan: WithdrawFundingPlan, address: PublicKey, startedAt: Date) async -> Outcome {
        guard plan.status == .ok, let reviewedReceive = plan.receiveMicros else {
            return .failed(.balanceChanged, nil)
        }
        let amountMicros = plan.legs.reduce(0) { $0 + $1.deliveredMicros }

        // 1. Settle what an earlier attempt left before planning anything new (Q2, Q3).
        let carried: Carried
        switch await settleKept(amountMicros: amountMicros, destination: address) {
        case .stop(let outcome):
            return outcome
        case .proceed(let value):
            carried = value
        }
        let partialRoute: (WithdrawFailureRoute) -> WithdrawFailureRoute = { route in
            carried.convertedNow ? .partiallyConverted : route
        }

        // 2. Check the rate, balances, fee and reviewed plan before any money moves.
        let funds: WithdrawEntryFunds
        do {
            funds = try await bounded { [transport] in try await transport.refreshedFunds() }
        } catch {
            return .failed(partialRoute(Self.preSendRoute(for: error)), error)
        }
        subject?.currency = funds.currency
        guard let fresh = funds.plan(amountMicros: amountMicros) else {
            return .failed(partialRoute(.balanceChanged), nil)
        }
        switch fresh.status {
        case .belowMinimum:
            return .failed(partialRoute(.feeExceedsAmount(onlyDone: funds.moneyState == .atOrBelowFee)), nil)
        case .overCeiling, .preflightFailed:
            return .failed(partialRoute(.balanceChanged), nil)
        case .ok:
            break
        }
        guard Self.sameAllocation(fresh, plan), fresh.receiveMicros == reviewedReceive else {
            logger.info("Plan changed since review", metadata: ["amountMicros": "\(amountMicros)"])
            return .failed(partialRoute(.balanceChanged), nil)
        }

        // 3. Keep every id before the first call.
        var attempt = WithdrawSubmissionStore.Attempt(
            startedAt: startedAt,
            amountMicros: amountMicros,
            receiveMicros: reviewedReceive,
            usdcMicros: funds.usdcMicros(reviewedReceive),
            currency: funds.currency.rawValue,
            destination: address.base58
        )
        attempt.sells = fresh.legs.filter(\.conversion).map { leg in
            WithdrawSubmissionStore.KeptSell(
                source: leg.source,
                soldMicros: leg.soldMicros,
                ids: carried.reusableSellIDs[leg.source] ?? .generate()
            )
        }
        attempt.send = carried.send
        store.save(attempt)

        // 4. Sell each leg in order, each waited on until final (Q1).
        for index in attempt.sells.indices {
            let sell = attempt.sells[index]
            switch await runSell(sell, currency: funds.currency) {
            case .completed:
                attempt.sells[index].completed = true
                store.save(attempt)
            case .unknown:
                return .unknown
            case .failed(let route, let error):
                let anyCompleted = carried.convertedNow || !attempt.completedSells.isEmpty
                return .failed(anyCompleted ? .partiallyConverted : route, error)
            }
        }
        let converted = carried.convertedNow || !attempt.completedSells.isEmpty

        // 5. The refreshed Dollars must cover the amount before the send.
        if !attempt.sells.isEmpty {
            guard await dollarsCover(amountMicros) else {
                return .failed(converted ? .partiallyConverted : .balanceChanged, nil)
            }
        } else if funds.dollarsMicros < amountMicros {
            return .failed(.balanceChanged, nil)
        }

        // 6. Send, then wait for the send to finalize on chain (Q5).
        return await runSend(&attempt, currency: funds.currency, destination: address, converted: converted)
    }

    /// Whether `fresh` draws on the same sources for the same amounts as `reviewed`.
    private static func sameAllocation(_ fresh: WithdrawFundingPlan, _ reviewed: WithdrawFundingPlan) -> Bool {
        fresh.legs.map { [$0.source, "\($0.conversion)", "\($0.soldMicros)"] }
            == reviewed.legs.map { [$0.source, "\($0.conversion)", "\($0.soldMicros)"] }
    }

    // MARK: - Settling kept swaps -

    /// What an earlier attempt hands the new one.
    private struct Carried {
        /// Whether settling finished a sell in this run, so a later failure routes to 4.3d.
        var convertedNow = false
        /// Ids of kept sells the server never saw, reused so a late landing can't add a second sell.
        var reusableSellIDs: [String: WithdrawSubmissionStore.KeptIDs] = [:]
        /// A kept send for the same amount and destination that the send step finishes.
        var send: WithdrawSubmissionStore.KeptSend?
    }

    private enum Settled {
        case proceed(Carried)
        case stop(Outcome)
    }

    /// Reads every swap the kept attempt started. Finalized sells are never sold again; in-flight
    /// ones are waited on; created ones are funded under their recorded intent, since a swipe is
    /// an explicit retry. A kept send that finalized ends the swipe on its receipt, so an earlier
    /// send that went through is never followed by a second; one still in flight stops the swipe
    /// at 4.2.
    private func settleKept(amountMicros: Int64, destination: PublicKey) async -> Settled {
        guard var kept = store.attempt else { return .proceed(Carried()) }
        var carried = Carried()
        let currency = currency(of: kept)

        if let send = kept.send, let swapID = send.ids.swap {
            let sameSend = kept.amountMicros == amountMicros && kept.destination == destination.base58
            switch await landing(of: swapID) {
            case .unreadable, .inFlight:
                // Wait on it rather than start anything beside it.
                switch await waitBounded(swapID) {
                case .finalized:
                    return .stop(.sent(kept))
                case .failed, .cancelled:
                    kept.send = nil
                default:
                    return .stop(.unknown)
                }
            case .finalized:
                return .stop(.sent(kept))
            case .failed:
                kept.send = nil
            case .created:
                if sameSend {
                    carried.send = send
                } else {
                    switch await waitBounded(swapID) {
                    case .failed, .cancelled: kept.send = nil
                    case .finalized: return .stop(.sent(kept))
                    default: return .stop(.unknown)
                    }
                }
            case .none:
                let mayLand = !send.callReturned && now().timeIntervalSince(send.startedAt) < timing.sendLandingWindow
                if sameSend {
                    // The same ids again: a late landing of the first call makes the second a duplicate the server refuses.
                    carried.send = send
                } else if mayLand {
                    return .stop(.unknown)
                } else {
                    kept.send = nil
                }
            }
        }

        var pending: [PendingCollectionSwap]?
        for index in kept.sells.indices where !kept.sells[index].completed {
            let sell = kept.sells[index]
            guard let swapID = sell.ids.swap else { continue }
            var current = await landing(of: swapID)
            if current == .created {
                // An explicit retry finishes a sell left unfunded, under its recorded intent.
                if pending == nil {
                    pending = try? await bounded { [transport] in try await transport.pendingSwaps() }
                }
                if let match = pending?.first(where: { $0.swapID == swapID }),
                   let intent = match.fundingIntentID ?? sell.ids.fundingIntent {
                    do {
                        try await bounded { [transport] in try await transport.fund(match, fundingIntentID: intent, currency: currency) }
                    } catch {
                        logger.warning("Funding a kept sell failed", metadata: ["error": "\(error)"])
                    }
                }
                current = .inFlight
            }
            switch current {
            case .finalized:
                kept.sells[index].completed = true
                carried.convertedNow = true
            case .inFlight, .unreadable:
                switch await waitBounded(swapID) {
                case .finalized:
                    kept.sells[index].completed = true
                    carried.convertedNow = true
                case .failed, .cancelled:
                    break
                default:
                    store.save(kept)
                    return .stop(.unknown)
                }
            case .none:
                carried.reusableSellIDs[sell.source] = sell.ids
            case .failed, .created:
                break
            }
        }
        store.save(kept)
        return .proceed(carried)
    }

    // MARK: - Sells -

    private enum LegResult {
        case completed
        case unknown
        case failed(WithdrawFailureRoute, Error?)
    }

    private func runSell(_ sell: WithdrawSubmissionStore.KeptSell, currency: CurrencyCode) async -> LegResult {
        guard let swapID = sell.ids.swap, let intent = sell.ids.fundingIntent,
              let source = try? PublicKey(base58: sell.source) else {
            return .failed(.couldNotComplete, nil)
        }
        do {
            try await bounded { [transport] in
                try await transport.sell(source: source, micros: sell.soldMicros, currency: currency, swapID: swapID, fundingIntentID: intent)
            }
        } catch let error where Self.isTimeout(error) {
            return await settleAfterCall(swapID, nilMeans: .unknown, createdMeans: .unknown, error: error)
        } catch {
            if let route = Self.typedRoute(for: error) {
                return .failed(route, error)
            }
            return await settleAfterCall(swapID, nilMeans: .failed(.swipeAgain, error), createdMeans: .failed(.swipeAgain, error), error: error)
        }
        return Self.legResult(await waitBounded(swapID), failedRoute: .couldNotComplete)
    }

    /// Reads `swapID` after its call threw. `nilMeans` and `createdMeans` say what a swap the
    /// server doesn't know, or holds unfunded, means for the caller.
    private func settleAfterCall(_ swapID: SwapId, nilMeans: LegResult, createdMeans: LegResult, error: Error) async -> LegResult {
        switch await landing(of: swapID) {
        case .none: return nilMeans
        case .created: return createdMeans
        case .unreadable: return .unknown
        case .finalized: return .completed
        case .failed: return .failed(.couldNotComplete, error)
        case .inFlight: return Self.legResult(await waitBounded(swapID), failedRoute: .couldNotComplete)
        }
    }

    private static func legResult(_ state: SwapState, failedRoute: WithdrawFailureRoute) -> LegResult {
        switch state {
        case .finalized: .completed
        case .failed, .cancelled: .failed(failedRoute, nil)
        default: .unknown
        }
    }

    /// Reads balances until the Dollars cover `amountMicros`, so the send never runs short of the
    /// sells' proceeds.
    private func dollarsCover(_ amountMicros: Int64) async -> Bool {
        for check in 0..<timing.deliveryChecks {
            if check > 0 { try? await sleep(timing.deliveryInterval) }
            if let funds = try? await bounded({ [transport] in try await transport.refreshedFunds() }),
               funds.dollarsMicros >= amountMicros {
                return true
            }
        }
        return false
    }

    // MARK: - Send -

    private func runSend(
        _ attempt: inout WithdrawSubmissionStore.Attempt,
        currency: CurrencyCode,
        destination: PublicKey,
        converted: Bool
    ) async -> Outcome {
        let partial: (WithdrawFailureRoute) -> WithdrawFailureRoute = { converted ? .partiallyConverted : $0 }

        // A kept send for this amount and destination the server holds unfunded: fund it under its
        // recorded intent instead of starting another.
        if let kept = attempt.send, let swapID = kept.ids.swap, await landing(of: swapID) == .created {
            let pending = try? await bounded { [transport] in try await transport.pendingSwaps() }
            guard let match = pending?.first(where: { $0.swapID == swapID }),
                  let intent = match.fundingIntentID ?? kept.ids.fundingIntent else {
                return .unknown
            }
            do {
                try await bounded { [transport] in try await transport.fund(match, fundingIntentID: intent, currency: currency) }
            } catch let error where Self.isTimeout(error) {
                return .unknown
            } catch {
                if let route = Self.typedRoute(for: error) { return .failed(partial(route), error) }
            }
            return sendOutcome(await waitBounded(swapID), attempt: attempt, converted: converted)
        }

        let ids = attempt.send?.ids ?? .generate()
        attempt.send = WithdrawSubmissionStore.KeptSend(ids: ids, startedAt: now())
        store.save(attempt)
        guard let swapID = ids.swap, let intent = ids.fundingIntent else {
            return .failed(partial(.couldNotComplete), nil)
        }

        do {
            let feeMicros = attempt.amountMicros - attempt.receiveMicros
            try await bounded { [transport, amountMicros = attempt.amountMicros] in
                try await transport.send(amountMicros: amountMicros, feeMicros: feeMicros, currency: currency, destination: destination, swapID: swapID, fundingIntentID: intent)
            }
        } catch let error where Self.isTimeout(error) {
            // The call may still land: only a read can say what happened.
            switch await landing(of: swapID) {
            case .finalized: return .sent(attempt)
            case .failed: return .failed(partial(.couldNotComplete), error)
            case .inFlight: return sendOutcome(await waitBounded(swapID), attempt: attempt, converted: converted)
            case .none, .created, .unreadable: return .unknown
            }
        } catch {
            attempt.send?.callReturned = true
            store.save(attempt)
            if let route = Self.typedRoute(for: error) {
                return .failed(partial(route), error)
            }
            switch await landing(of: swapID) {
            case .none: return .failed(partial(.swipeAgain), error)
            case .created: return .failed(partial(.couldNotComplete), error)
            case .unreadable: return .unknown
            case .finalized: return .sent(attempt)
            case .failed: return .failed(partial(.couldNotComplete), error)
            case .inFlight: return sendOutcome(await waitBounded(swapID), attempt: attempt, converted: converted)
            }
        }
        attempt.send?.callReturned = true
        store.save(attempt)
        return sendOutcome(await waitBounded(swapID), attempt: attempt, converted: converted)
    }

    private func sendOutcome(_ state: SwapState, attempt: WithdrawSubmissionStore.Attempt, converted: Bool) -> Outcome {
        switch state {
        case .finalized: .sent(attempt)
        case .failed, .cancelled: .failed(converted ? .partiallyConverted : .couldNotComplete, nil)
        default: .unknown
        }
    }

    // MARK: - Read back -

    /// Reads the kept swaps once each and concludes when they settle the attempt. Never starts or
    /// funds a swap. With a run in progress, only a finalized send concludes, so a read can't
    /// call off a run that is still on its way to the send.
    private func readBack(celebrate: Bool) async {
        switch state {
        case .stillProcessing, .submitting: break
        case .idle, .succeeded, .failed: return
        }
        guard var attempt = store.attempt else { return }
        let converted = !attempt.completedSells.isEmpty
        if subject == nil {
            subject = Subject(amountMicros: attempt.amountMicros, currency: currency(of: attempt))
        }

        if let send = attempt.send, let swapID = send.ids.swap {
            let landed = await landing(of: swapID)
            if landed == .finalized {
                conclude(.sent(attempt), celebrate: celebrate)
                return
            }
            guard running == nil else { return }
            switch landed {
            case .failed:
                conclude(.failed(converted ? .partiallyConverted : .couldNotComplete, nil), celebrate: celebrate)
            case .none:
                let mayLand = !send.callReturned && now().timeIntervalSince(send.startedAt) < timing.sendLandingWindow
                if !mayLand {
                    conclude(.failed(converted ? .partiallyConverted : .couldNotComplete, nil), celebrate: celebrate)
                }
            case .created, .inFlight, .unreadable, .finalized:
                break
            }
            return
        }

        guard running == nil else { return }
        var unsettled = false
        for index in attempt.sells.indices where !attempt.sells[index].completed {
            guard let swapID = attempt.sells[index].ids.swap else { continue }
            switch await landing(of: swapID) {
            case .finalized:
                attempt.sells[index].completed = true
            case .failed:
                break
            case .none:
                if now().timeIntervalSince(attempt.startedAt) < timing.sendLandingWindow { unsettled = true }
            case .created, .inFlight, .unreadable:
                unsettled = true
            }
        }
        store.save(attempt)
        guard !unsettled else { return }
        // Every sell settled and no send started: nothing will be sent from this attempt.
        conclude(.failed(attempt.completedSells.isEmpty ? .couldNotComplete : .partiallyConverted, nil), celebrate: celebrate)
    }

    // MARK: - Calls -

    private enum Landing: Equatable {
        /// The server has no swap under the id.
        case none
        /// Started and waiting on its funding.
        case created
        case inFlight
        case finalized
        /// Failed or cancelled: nothing moved, or it moved back.
        case failed
        /// The read failed or timed out.
        case unreadable
    }

    private func landing(of swapID: SwapId) async -> Landing {
        do {
            guard let state = try await bounded({ [transport] in try await transport.state(of: swapID) }) else {
                return .none
            }
            switch state {
            case .created: return .created
            case .finalized: return .finalized
            case .failed, .cancelled: return .failed
            case .unknown, .funding, .funded, .submitting, .cancelling: return .inFlight
            }
        } catch {
            return .unreadable
        }
    }

    /// Waits on `swapID` until the wait bound, reading a wait that ends without a terminal state,
    /// or fails, as unknown.
    private func waitBounded(_ swapID: SwapId) async -> SwapState {
        do {
            return try await withDeadline(.now + timing.waitTimeout) { @MainActor [transport] in
                try await transport.waitForTerminalState(of: swapID)
            }
        } catch {
            return .unknown
        }
    }

    /// Runs a call, throwing `CancellationError` once the call bound passes, even when the call
    /// ignores cancellation, as the swap and intent streams do.
    private func bounded<T: Sendable>(_ call: @escaping @MainActor @Sendable () async throws -> T) async throws -> T {
        try await withDeadline(.now + timing.callTimeout) { @MainActor in try await call() }
    }

    private static func isTimeout(_ error: Error) -> Bool {
        error is CancellationError
    }

    /// The route for a failure that is known before anything is signed.
    private static func typedRoute(for error: Error) -> WithdrawFailureRoute? {
        switch error {
        case WithdrawTransportError.rateUnavailable, Session.Error.verifiedStateStale:
            return .rateUnavailable
        case Session.Error.insufficientBalance, WithdrawTransportError.quoteChanged:
            return .balanceChanged
        case IntentWithdrawError.feeExceedsAmount:
            return .feeExceedsAmount(onlyDone: false)
        default:
            return nil
        }
    }

    /// The route for a failed balance read before any swap starts: nothing moved.
    private static func preSendRoute(for error: Error) -> WithdrawFailureRoute {
        typedRoute(for: error) ?? .swipeAgain
    }
}

/// The error reported for a failure no thrown error describes, such as a plan that changed.
nonisolated struct WithdrawSubmissionFailure: Error, Equatable {
    let route: WithdrawFailureRoute
}
