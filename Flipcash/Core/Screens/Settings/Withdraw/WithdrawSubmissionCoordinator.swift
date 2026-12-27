//
//  WithdrawSubmissionCoordinator.swift
//  Flipcash
//

import Foundation
import os
import FlipcashCore

nonisolated private let logger = Logger(label: "flipcash.withdraw-v2")

// MARK: - Transport -

/// Told the conversion fee a sale is about to be signed at and the Dollars it is priced to deliver after
/// it (its `expected_delivered`), both in USDF quarks. Nothing is signed when it throws.
typealias WillSignSale = @MainActor @Sendable (_ feeQuarks: UInt64, _ deliveredQuarks: UInt64) throws -> Void

/// The calls a Withdraw v2 send makes, so the coordinator can be driven by a fake in tests.
/// ``SessionWithdrawTransport`` is the production one.
@MainActor
protocol WithdrawTransport: AnyObject {
    /// The funds after fetching balances again. Throws ``WithdrawTransportError/rateUnavailable``
    /// when a balance or the fee can't be restated in the display currency.
    func refreshedFunds() async throws -> WithdrawEntryFunds
    /// The funds from an account read started only after every one of `sales` read back finalized
    /// under its exact terms, so the balances include what each paid in. Throws
    /// ``WithdrawTransportError/saleUnproven`` when one didn't, and
    /// ``WithdrawTransportError/accountsUntracked`` when the server doesn't track Dollars and each
    /// of `sources`, mints in base58, itself.
    func trackedFunds(of sources: Set<String>, after sales: [WithdrawSale]) async throws -> WithdrawEntryFunds
    /// Prices every sale and the send exactly, before any of them starts. Throws
    /// ``WithdrawTransportError`` when they can't all run as reviewed.
    func prepare(_ terms: WithdrawReviewedTerms, funds: WithdrawEntryFunds) async throws -> WithdrawAuthorization
    /// Starts `sell` into Dollars under the given ids. Returns once the funding intent is
    /// submitted. Throws ``WithdrawTransportError``, before signing, when it or any sale after it
    /// can no longer run as `authorization` allows. `willSign` is called once nothing else can
    /// refuse it. `mayFund` is read once the server has the swap, and nothing is signed when it is false.
    func sell(_ sell: WithdrawAuthorization.Sell, under authorization: WithdrawAuthorization, swapID: SwapId, fundingIntentID: PublicKey, willSign: WillSignSale, mayFund: @escaping @Sendable () -> Bool) async throws
    /// Starts the authorized send of Dollars out as USDC to `destination`, less the flat fee, under
    /// the given ids. Returns once the funding intent is submitted. Throws
    /// ``WithdrawTransportError``, before signing, when the rate, the fee or the Dollars held no
    /// longer match `authorization`. `mayFund` is read as a sale's is.
    func send(_ authorization: WithdrawAuthorization, destination: PublicKey, swapID: SwapId, fundingIntentID: PublicKey, mayFund: @escaping @Sendable () -> Bool) async throws
    /// The account's swaps waiting on their funding, whichever device started them (GetPendingSwaps).
    func pendingSwaps() async throws -> [PendingWithdrawSwap]
    /// Funds `pending`, which is `sell`, or the send when `sell` is nil, under the funding intent id
    /// the server recorded for it. Throws ``WithdrawTransportError``, before signing, when a new
    /// call for the same leg of `authorization` would be refused. `willSign` is called for a sale
    /// only, and `mayFund` is read before anything is signed.
    func fund(_ pending: PendingWithdrawSwap, sell: WithdrawAuthorization.Sell?, under authorization: WithdrawAuthorization, fundingIntentID: PublicKey, willSign: WillSignSale, mayFund: @escaping @Sendable () -> Bool) async throws
    /// The swap's state, or nil when the server has none under `swapID` (GetSwap). A swap that ended
    /// under other terms than `sale`'s is `.unknown`. `sale` is nil for a send.
    func state(of swapID: SwapId, sale: WithdrawSale?) async throws -> SwapState?
    /// Polls the swap until it is terminal or the poll budget is spent, returning the last state,
    /// or `.unknown` when the poll was refused or the swap ended under other terms than `sale`'s.
    /// `sale` is nil for a send.
    func waitForTerminalState(of swapID: SwapId, sale: WithdrawSale?) async throws -> SwapState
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
    /// The rate, price or balances no longer match what the review showed, so nothing was signed.
    case quoteChanged
    /// The review needs fresh terms (B7): the flat fee changed, a pool's sell fee rose, or the
    /// estimate it showed fell more than 1% short of what the wallet now prices, with no sale
    /// finished, so nothing was signed.
    case feeChanged
    /// The server doesn't list Dollars and every source as accounts it tracks, so no balance would
    /// prove a sale paid in.
    case accountsUntracked
    /// A sale didn't read back finalized under its exact terms.
    case saleUnproven
    /// Another withdrawal to the same wallet is waiting on its funding, so nothing was sent.
    case otherWithdrawalPending
    /// The server lists a pending withdrawal the app can't read, so it can't tell whether one pays
    /// the same wallet, and nothing was sent.
    case pendingUnreadable
    /// The account signed out before the call, so nothing was sent.
    case signedOut
}

// MARK: - State -

/// Where a failed withdrawal sends the user (Q43).
nonisolated enum WithdrawFailureRoute: Equatable, Sendable {
    /// 3.6, "Swipe didn't go through. Swipe again to retry." A known failure before anything
    /// moved.
    case swipeAgain
    /// 3.6 as well, but the review needs fresh terms (B7), so the swipe waits for a fresh one.
    case feeChanged
    /// "Another Transaction Is Pending": a withdrawal to the same wallet is listed as pending, or the
    /// pending list has an entry the app can't read. Nothing moved, and it keeps blocking while it
    /// lasts, so the swipe ends in a dialog and not in 3.6's notice.
    case pendingElsewhere
    /// 4.3a, "Rate Unavailable".
    case rateUnavailable
    /// 4.3b, "Insufficient Balance": the balances or the plan changed before the send.
    case balanceChanged
    /// 2.10, "Enter a Larger Amount". `onlyDone` when the whole balance is at or below the fee.
    /// `feeText` is the fee that refused it, which the screen may not show yet, or nil when only the
    /// server knows it.
    case feeExceedsAmount(onlyDone: Bool, feeText: String? = nil)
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
    /// Another withdrawal settled in this swipe's place. This one sent nothing, so there is no
    /// receipt and no error to show, and a new one needs a fresh review.
    case superseded
}

// MARK: - Coordinator -

/// Runs a swiped Withdraw v2 plan: prices every leg, sells each non-Dollars one into Dollars in
/// order, waiting for each to finalize, then sends the Dollars out as USDC and waits for the send
/// to finalize.
///
/// Every swap's ids are kept in ``WithdrawSubmissionStore`` before its call, so a retry, a
/// status check or a relaunch finds the same swaps. Only ``submit(terms:address:)`` starts or
/// funds a swap; ``checkStatus()``, ``resume()`` and ``reconcile()`` only read.
///
/// The session owns one of these, so a withdrawal keeps running after its screens close and
/// ``processing`` blocks another one until it settles. ``stop()`` ends it when the account signs
/// out.
///
/// A failure is known only when the server or the client refused the call, or the swap itself
/// read back failed. Anything else stays at 4.2 with its ids kept, for as long as it takes.
@MainActor
@Observable
final class WithdrawSubmissionCoordinator {

    struct Timing: Sendable {
        /// The bound on one swap or balance call.
        var callTimeout: Duration = .seconds(60)
        /// The bound on one wait for a swap to finalize.
        var waitTimeout: Duration = .seconds(150)
        /// How many times the proof that the sells paid in is read before it gives up.
        var deliveryChecks = 20
        /// The time between those reads.
        var deliveryInterval: Duration = .seconds(1)
        /// How many more times the balances are read after the sales are proven, while the Dollars
        /// they should hold haven't shown up yet.
        var balanceChecks = 20
        /// The time between those reads.
        var balanceInterval: Duration = .seconds(1)
        /// When 4.2 opens, counted from the swipe (Q14).
        var stillProcessingAfter: TimeInterval = 30
    }

    /// A withdrawal that may still move money.
    struct Processing: Equatable {
        /// When the swipe committed.
        let startedAt: Date
        /// The send, the figure the feed entry carries when it arrives.
        let amountQuarks: UInt64
    }

    /// The account's unsettled withdrawal, from the swipe on, before any id exists. Nil once the
    /// server settled it. Money shows it and takes no other withdrawal meanwhile.
    private(set) var processing: Processing?

    private(set) var state: WithdrawSubmissionState = .idle {
        didSet { onStateChange?(state) }
    }

    /// Called with each new ``state`` in order, so none is missed between two view updates.
    @ObservationIgnored var onStateChange: (@MainActor (WithdrawSubmissionState) -> Void)?

    @ObservationIgnored private let transport: any WithdrawTransport
    @ObservationIgnored private let store: WithdrawSubmissionStore
    @ObservationIgnored private let timing: Timing
    @ObservationIgnored private let now: @MainActor () -> Date
    @ObservationIgnored private let sleep: @Sendable (Duration) async throws -> Void

    /// The run a swipe started, while it runs.
    @ObservationIgnored private var running: Task<Void, Never>?
    @ObservationIgnored private var clock: Task<Void, Never>?
    /// The wait for a swap to finalize, while the run is in one.
    @ObservationIgnored private var polling: Task<SwapState, Error>?
    @ObservationIgnored private var swipe: Swipe?
    /// The attempts this visit made a call for. Only these can end in a receipt.
    @ObservationIgnored private var visitAttempts: Set<UUID> = []
    @ObservationIgnored private var isReconciling = false
    /// The review whose swipe made an attempt, and that attempt. Never saved, so no review matches after a
    /// relaunch.
    @ObservationIgnored var reviewed: (review: UUID, attempt: UUID)?
    /// The final answers the server gave, by swap.
    @ObservationIgnored private var answers: [SwapId: Answer] = [:]

    private enum Answer {
        case finalized(Date)
        /// Failed or cancelled.
        case ended
    }

    /// Set when the account signs out. Nothing is sent, drawn or reported after it.
    @ObservationIgnored private var isStopped = false

    /// The swipe the state on screen describes. Outcomes name the swipe they belong to, so a late
    /// read of an earlier one can't finish this one.
    private struct Swipe {
        let id = UUID()
        let terms: WithdrawReviewedTerms
        let address: PublicKey
        let startedAt: Date
        /// The earlier attempt this swipe settles first, as it was kept then, so a status check
        /// reads that one only, even once another replaced it.
        var awaited: WithdrawSubmissionStore.Attempt?
        /// The attempt this swipe keeps, once every leg was priced.
        var attempt: WithdrawSubmissionStore.Attempt?
        /// Set once the swipe reached an outcome, so a status check and the run it races never
        /// both conclude it.
        var concluded = false
        /// Whether another withdrawal held the account at the swipe, so this one sent nothing.
        var isContended = false
        /// Whether the screens this swipe came from closed and others opened while it ran.
        var isEarlierVisit = false

        /// The one attempt a status check may read for this swipe.
        var target: WithdrawSubmissionStore.Attempt? { attempt ?? awaited }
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
        refreshProcessing()
    }

    /// Whether a swipe's run is in progress.
    var isRunning: Bool { running != nil && swipe?.concluded != true }

    /// Whether Money must not start another withdrawal yet.
    var blocksRepeat: Bool { processing != nil }

    // MARK: - Lifetime -

    /// Starts a new visit to the withdraw screens. A withdrawal still running keeps running, and no
    /// earlier one can end in this visit's receipt.
    func startVisit() {
        guard !isStopped else { return }
        visitAttempts = []
        guard !isRunning else {
            swipe?.isEarlierVisit = true
            return
        }
        clock?.cancel()
        if swipe?.concluded == false { swipe = nil }
        state = .idle
    }

    /// Ends this coordinator when its account signs out. A call already sent can't be taken back,
    /// so its ids stay kept for the account's next session. Nothing further is sent, and no late
    /// answer draws or reports anything. A run that is only reading ends now and lets go of the
    /// account. One in a call that moves money holds it until that call answers or times out.
    func stop() {
        isStopped = true
        onStateChange = nil
        running?.cancel()
        clock?.cancel()
        polling?.cancel()
        processing = nil
    }

    // MARK: - Swipe -

    /// Runs `terms` to `address`, returning when the run reaches an outcome. Fits
    /// ``WithdrawReviewModel``'s `onSubmit`. A call while a run is in progress is ignored, so a
    /// second swipe never starts a second send. When another coordinator's withdrawal holds the
    /// account, sends nothing and opens 4.2, where a status check follows that one.
    func submit(terms: WithdrawReviewedTerms, address: PublicKey) async {
        guard !isStopped else { return }
        let previous = running
        if let previous, isRunning {
            logger.info("Ignored a submit while a withdrawal runs")
            await previous.value
            return
        }
        let swipe = Swipe(terms: terms, address: address, startedAt: now())
        self.swipe = swipe
        processing = Processing(startedAt: swipe.startedAt, amountQuarks: terms.sendQuarks)
        state = .submitting(startedAt: swipe.startedAt)
        startClock()
        let run = Task { @MainActor [weak self] in
            // A status check can settle a swipe before its run returns.
            await previous?.value
            guard let self, !isStopped else { return }
            guard !store.isBusy else {
                self.swipe?.isContended = true
                self.swipe?.awaited = store.attempt
                conclude(.unknown, for: swipe.id, celebrate: true)
                return
            }
            await store.exclusively {
                var outcome = await self.execute(swipe)
                if case .unknown = outcome, let lost = await self.lostStart(of: swipe.id) { outcome = lost }
                self.conclude(outcome, for: swipe.id, celebrate: true)
            }
        }
        running = run
        await run.value
        if running == run { running = nil }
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

    /// Reads the kept swaps while Money shows the withdrawal, so another one is allowed only once the
    /// server settled this one. Starts and funds nothing, and draws no receipt.
    func reconcile() async {
        guard canReconcile, !isReconciling else { return }
        isReconciling = true
        defer { isReconciling = false }

        if let swipe, !swipe.concluded {
            await readBack(celebrate: false)
            return
        }
        guard let kept = store.attempt else {
            refreshProcessing()
            return
        }
        let outcome = await outcome(of: kept, isSame: true, isOwn: true)
        // The reads describe the attempt as it was. A new swipe may have moved it on.
        guard canReconcile, store.attempt == kept else { return }
        switch outcome {
        case nil, .unknown, .retired(nil): return
        case .sent(let settled), .retired(let settled?): finish(settled)
        case .failed(let route, let error):
            noteFailure(of: kept, route: route, error: error)
            closeIfAnswered(kept.id)
        case .neverStarted(let route, let lost):
            guard let released = store.letGo(id: kept.id, of: lost) else { return }
            noteLetGo(of: released, route: route)
        }
        refreshProcessing()
    }

    private var canReconcile: Bool {
        !isStopped && processing != nil && !isRunning && !store.isBusy && !store.isUnreadable
    }

    /// Takes ``processing`` from what the account keeps.
    private func refreshProcessing() {
        processing = keptProcessing
    }

    private var keptProcessing: Processing? {
        guard let kept = store.attempt, !kept.isKnownFailure else { return nil }
        return Processing(startedAt: kept.startedAt, amountQuarks: kept.authorization.sendQuarks)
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
        /// Another withdrawal was sent, or nil when what this swipe waited on left nothing kept.
        /// This swipe sent nothing and needs a fresh review.
        case retired(WithdrawSubmissionStore.Attempt?)
        /// No read can settle it yet: 4.2.
        case unknown
        case failed(WithdrawFailureRoute, Error?)
        /// The kept attempt waits only on `lost`, swaps the server never got, and nothing funded them. It is
        /// a failure once the store lets go of the attempt, and unknown when it doesn't.
        case neverStarted(WithdrawFailureRoute, lost: [WithdrawSubmissionStore.KeptIDs])
    }

    private func conclude(_ outcome: Outcome, for id: UUID, celebrate: Bool) {
        guard !isStopped, let swipe, swipe.id == id, !swipe.concluded else { return }
        clock?.cancel()
        var outcome = outcome
        var released: WithdrawSubmissionStore.Attempt?
        if case .neverStarted(let route, let lost) = outcome {
            released = swipe.target.flatMap { store.letGo(id: $0.id, of: lost) }
            if released != nil {
                outcome = .failed(route, nil)
            } else if swipe.isContended, let target = swipe.target, stored(target.id) == nil, !store.isUnreadable {
                // The swipe that made it already settled and reported it, so there is nothing left to wait on.
                // Not for a swipe's own attempt, whose copy may not show a funding signed since.
                outcome = .retired(nil)
            } else {
                outcome = .unknown
            }
        }
        if case .unknown = outcome {
            processing = keptProcessing ?? processing
            state = .stillProcessing
            return
        }

        self.swipe?.concluded = true
        polling?.cancel()
        let settled: WithdrawSubmissionState
        switch outcome {
        case .unknown, .neverStarted:
            return
        case .sent(let sent):
            finish(sent)
            // A send an earlier visit made is not this swipe's to show.
            settled = visitAttempts.contains(sent.id) ? .succeeded(receipt(for: sent, celebrate: celebrate)) : .superseded
        case .retired(let earlier):
            if let earlier { finish(earlier) }
            // The kept send took the Dollars this review was planned over.
            settled = earlier == nil || swipe.isContended ? .superseded : .failed(.balanceChanged)
        case .failed(let route, let error) where swipe.isContended:
            if let released {
                noteLetGo(of: released, route: route)
            } else if let target = swipe.target {
                noteFailure(of: target, route: route, error: error)
                closeIfAnswered(target.id)
            }
            settled = .superseded
        case .failed(let route, let error):
            fail(swipe, route: route, error: error, released: released)
            if let target = swipe.target { closeIfAnswered(target.id) }
            settled = .failed(route)
        }
        // Before the state, since the screens can close on it and Money shows this.
        refreshProcessing()
        state = settled
    }

    /// Forgets a sent attempt and fires its event, unless another reader already did either.
    private func finish(_ sent: WithdrawSubmissionStore.Attempt) {
        guard let kept = store.remove(id: sent.id), !kept.reported else { return }
        transport.trackWithdrawal(amountMicros: kept.amountMicros, currency: currency(of: kept), successful: true, error: nil)
    }

    /// Records that a kept attempt no swipe on screen describes failed, and reports it once.
    private func noteFailure(of attempt: WithdrawSubmissionStore.Attempt, route: WithdrawFailureRoute, error: Error?) {
        store.markFailed(id: attempt.id)
        guard store.markReported(id: attempt.id) else { return }
        reportFailure(of: attempt, route: route, error: error)
    }

    /// Reports the failure of an attempt the store just let go of, unless its event already fired. Nothing is
    /// kept to mark by then.
    private func noteLetGo(of released: WithdrawSubmissionStore.Attempt, route: WithdrawFailureRoute) {
        guard !released.reported else { return }
        reportFailure(of: released, route: route, error: nil)
    }

    private func reportFailure(of attempt: WithdrawSubmissionStore.Attempt, route: WithdrawFailureRoute, error: Error?) {
        let failure = error ?? WithdrawSubmissionFailure(route: route)
        report(failure, route: route, amountMicros: attempt.amountMicros, attempt: attempt)
        transport.trackWithdrawal(amountMicros: attempt.amountMicros, currency: currency(of: attempt), successful: false, error: failure)
    }

    private func report(_ failure: Error, route: WithdrawFailureRoute, amountMicros: Int64, attempt: WithdrawSubmissionStore.Attempt?) {
        var metadata = [
            "route": "\(route)",
            "amountMicros": "\(amountMicros)",
            "sells": "\(attempt?.sells.count ?? 0)",
            "completedSells": "\(attempt?.completedSells.count ?? 0)",
            "sendStarted": "\(attempt?.send != nil)",
        ]
        // An entry the app can't read is reported by count alone: nothing of it, or of the amount
        // beside it, belongs in a report.
        if case WithdrawTransportError.pendingUnreadable = failure { metadata["amountMicros"] = nil }
        transport.reportFailure(failure, metadata: metadata)
    }

    /// Reports a swipe that failed. `released` is the attempt the store let go of for it, or nil.
    private func fail(_ swipe: Swipe, route: WithdrawFailureRoute, error: Error?, released: WithdrawSubmissionStore.Attempt?) {
        let failure = error ?? WithdrawSubmissionFailure(route: route)
        let attempt = swipe.target.map { stored($0.id) ?? $0 }
        report(failure, route: route, amountMicros: swipe.terms.amountMicros, attempt: attempt)
        if let attempt { store.markFailed(id: attempt.id) }
        if let released, released.reported, released.id == swipe.attempt?.id { return }
        let isKept = swipe.attempt != nil && store.attempt?.id == swipe.attempt?.id
        if !isKept || store.markReported(id: swipe.attempt!.id) {
            transport.trackWithdrawal(amountMicros: swipe.terms.amountMicros, currency: swipe.terms.currency, successful: false, error: failure)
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

    private func execute(_ swipe: Swipe) async -> Outcome {
        guard swipe.terms.plan.status == .ok, swipe.terms.plan.receiveMicros != nil else {
            return .failed(.balanceChanged, nil)
        }

        // Without the attempt or the sales it kept, nothing can be told apart from money already moving.
        guard !store.isUnreadable, !store.isSalesUnreadable else { return .unknown }

        // 1. Settle what an earlier attempt left before planning anything new (Q2, Q3).
        let keptID: UUID?
        switch await settleKept(for: swipe) {
        case .stop(let outcome): return outcome
        case .proceed(let id): keptID = id
        }
        let terms = swipe.terms
        guard let reviewedReceive = terms.plan.receiveMicros else { return .failed(.balanceChanged, nil) }

        // A withdrawal to the same wallet that another device left waiting holds this one back,
        // whatever its amount.
        if let blocker = await pendingElsewhere(to: swipe.address, owned: nil) {
            guard !isStopped else { return .unknown }
            return .failed(route(blocking: blocker), blocker)
        }

        // 2. Check the rate, balances, fee and allocation, and price every leg, before any money
        // moves.
        let authorization: WithdrawAuthorization
        let read: WithdrawEntryFunds
        switch await authorize(terms) {
        case .success(let value): (authorization, read) = value
        case .failure(let refusal): return .failed(refusal.route, refusal.error)
        }

        guard !isStopped else { return .unknown }

        // The credit-lag hold, decided once per swipe that sells, before its first sale, on the balances
        // its plan was made from (CL-3).
        switch holdOutcome(dollars: read.holdings[WithdrawEntryFunds.dollarsID] ?? 0, swipeSells: !authorization.sells.isEmpty) {
        case nil: return .unknown
        case .hold: return .failed(.partiallyConverted, nil)
        case .release, .refused, .notEvaluated: break
        }

        // 3. Keep every id before the first call.
        let attemptID = UUID()
        var attempt = WithdrawSubmissionStore.Attempt(
            id: attemptID,
            startedAt: swipe.startedAt,
            amountMicros: terms.amountMicros,
            receiveMicros: reviewedReceive,
            currency: terms.currency.rawValue,
            destination: swipe.address.base58,
            authorization: authorization,
            // What the balances held before any of these sells, so a later review over balances that
            // still show exactly that isn't taken for a withdrawal none of them has paid.
            sells: authorization.sells.map { sell in
                WithdrawSubmissionStore.KeptSell(
                    source: sell.source,
                    quarks: sell.quarks,
                    netQuarks: sell.netQuarks,
                    ids: .generate(),
                    called: false,
                    dollarsBefore: read.holdings[WithdrawEntryFunds.dollarsID] ?? 0,
                    heldBefore: read.holdings[sell.source] ?? 0,
                    attemptID: attemptID,
                    approvedQuarks: terms.plan.legs.first { $0.conversion && $0.source == sell.source }?.takenQuarks,
                    soldQuarks: sell.soldQuarks,
                    fundingMaySign: false
                )
            },
            earlier: nil
        )
        attempt.approvedConversionQuarks = terms.plan.legs.filter(\.conversion).reduce(0) { $0 + $1.takenQuarks }
        guard store.begin(attempt, replacing: keptID) else { return .failed(.balanceChanged, nil) }
        reviewed = (swipe.terms.reviewID, attemptID)
        self.swipe?.attempt = attempt

        // 4. Sell each currency in order, waiting for each to finalize.
        for (index, sell) in authorization.sells.enumerated() {
            // The attempt's copy carries the fees the sales before this one were signed at.
            let signed = attempt.authorization
            let willSign = keepSignedFee(of: sell, in: attempt)
            let settlement = await run(.sell(index), of: &attempt, to: swipe.address) { [transport] ids in
                try await transport.sell(sell, under: signed, swapID: ids.swap, fundingIntentID: ids.funding, willSign: willSign, mayFund: ids.mayFund)
            }
            switch settlement {
            case .finalized:
                let finished = now()
                // The price it was signed at, which the kept copy holds, not the review's.
                takeSignedFees(into: &attempt)
                attempt.sells[index].finalizedAt = finished
                guard record(attempt.sells[index], in: attempt, finalizedAt: finished), persist(attempt) else { return .failed(.partiallyConverted, nil) }
                guard provesSignedFees(of: &attempt) else { return .unknown }
            case .unknown:
                return .unknown
            case .abandoned:
                return .failed(partial(.balanceChanged, after: attempt.converted), nil)
            case .failed(let route, let error):
                return .failed(partial(route, after: attempt.converted), error)
            }
        }

        // 5. Prove every sale paid in, and read the Dollars they left. The send is what those hold, up to
        // the send the review approved, and B7 says whether that is close enough to go ahead.
        var signedSend: UInt64?
        // The Dollars of the read the send is funded from, which the sales it draws on are proven by.
        var fundedDollars = read.holdings[WithdrawEntryFunds.dollarsID] ?? 0
        if !attempt.sells.isEmpty {
            guard let cover = try? Cover(authorization: attempt.authorization, beforeQuarks: attempt.sells.first?.dollarsBefore) else {
                return .failed(.partiallyConverted, nil)
            }
            switch await provenFunds(after: attempt.converted?.sells ?? [], covering: cover) {
            case .funds(let proven, let decision):
                guard let decision, decision.verdict == .sendApproved, let held = decision.sendQuarks else {
                    return .failed(.partiallyConverted, nil)
                }
                signedSend = held
                fundedDollars = proven.holdings[WithdrawEntryFunds.dollarsID] ?? 0
            case .unproven:
                return .failed(.partiallyConverted, nil)
            case .signedOut:
                // The account is gone: nothing is drawn, failed or reported.
                stop()
                return .unknown
            }
        }

        // 6. Send, under ids no earlier attempt kept. A send under the approved one is kept in its own
        // field with the ids, so a relaunch signs the same amount.
        var sending = authorization
        if let held = signedSend, held < authorization.amountQuarks {
            sending.keepSend(held)
            attempt.authorization.keepSend(held)
        }
        // The sales this send draws on are proven or void before it is made, and the rest are dropped.
        guard applySend(fundedDollars: fundedDollars) else { return .unknown }
        attempt.send = WithdrawSubmissionStore.KeptSend(ids: .generate(), fundingMaySign: false)
        let settlement = await run(.send, of: &attempt, to: swipe.address) { [transport, sending] ids in
            try await transport.send(sending, destination: swipe.address, swapID: ids.swap, fundingIntentID: ids.funding, mayFund: ids.mayFund)
        }
        switch settlement {
        case .finalized:
            return .sent(attempt)
        case .unknown:
            return .unknown
        case .abandoned:
            return .failed(partial(.balanceChanged, after: attempt.converted), nil)
        case .failed(let route, let error):
            return .failed(partial(route, after: attempt.converted), error)
        }
    }

    private struct Refusal: Error {
        let route: WithdrawFailureRoute
        var error: Error?
    }

    /// Checks `terms` against refreshed balances. Says why the swipe can't run as reviewed.
    private func authorize(_ terms: WithdrawReviewedTerms) async -> Result<(WithdrawAuthorization, WithdrawEntryFunds), Refusal> {
        do {
            let sources = Set(terms.plan.legs.filter(\.conversion).map(\.source))
            let funds = if sources.isEmpty {
                try await bounded { [transport] in try await transport.refreshedFunds() }
            } else {
                // A sale from or into an account the server doesn't track could never be proven.
                try await bounded { [transport] in try await transport.trackedFunds(of: sources, after: []) }
            }
            guard funds.currency == terms.currency, funds.rate.fx == terms.fx,
                  let plan = funds.plan(amountMicros: terms.amountMicros) else {
                return .failure(Refusal(route: .balanceChanged))
            }
            switch plan.status {
            case .ok, .preflightFailed:
                // The reviewed quantities decide, not the ones a fresh plan would choose: a balance
                // that grew or a new one takes nothing away from what was approved.
                break
            case .belowMinimum:
                return .failure(Refusal(route: .feeExceedsAmount(onlyDone: funds.moneyState == .atOrBelowFee, feeText: funds.feeText)))
            case .overCeiling:
                return .failure(Refusal(route: .balanceChanged))
            }
            // The same fee showing differently is the quote's doing, not a new fee.
            guard funds.fee.quarks != terms.feeQuarks || funds.feeMicros == terms.feeMicros else {
                return .failure(Refusal(route: .balanceChanged))
            }
            // Sales are sized to the Dollars reviewed. An earlier sale that already paid in would
            // otherwise be sold again.
            guard !terms.plan.legs.contains(where: \.conversion)
                    || funds.holdings[WithdrawEntryFunds.dollarsID] ?? 0 == terms.plan.heldDollarsQuarks else {
                return .failure(Refusal(route: .balanceChanged))
            }
            let authorization = try await bounded { [transport] in try await transport.prepare(terms, funds: funds) }
            // Checked last, so a new fee is only named when nothing else stops the swipe.
            guard funds.fee.quarks == terms.feeQuarks else { throw WithdrawTransportError.feeChanged }
            return .success((authorization, funds))
        } catch {
            return .failure(Refusal(route: WithdrawCallFailure(error).route ?? .swipeAgain, error: error))
        }
    }

    /// `route`, or 4.3d once anything was converted.
    private func partial(_ route: WithdrawFailureRoute, after converted: WithdrawSubmissionStore.Converted?) -> WithdrawFailureRoute {
        converted == nil ? route : .partiallyConverted
    }

    // MARK: - Kept attempt -

    private enum Kept {
        case stop(Outcome)
        /// The swipe goes on, and its attempt replaces the one named, if any.
        case proceed(replacing: UUID?)
    }

    /// Settles every swap the kept attempt started before the swipe plans anything new. A swap that may
    /// still move money stops the swipe. Only the review that made the attempt carries it on: any other
    /// one reads it, and stops once when it ended after that review was made.
    private func settleKept(for swipe: Swipe) async -> Kept {
        guard var kept = store.attempt else { return .proceed(replacing: nil) }
        let isSame = isReviewed(kept, by: swipe)
        let hadEnded = kept.isKnownFailure

        // Before any read: an attempt that was let go starts, funds and waits on nothing again.
        switch kept.letGo {
        case .none: break
        case .marked, .contradictory:
            self.swipe?.awaited = kept
            return .stop(letGoOutcome(of: kept, isSame: isSame))
        }

        // Nothing to settle, so an unreadable pending list can't hold the swipe for this record. The swipe's
        // own pending read still decides whether it goes on, and a clear one replaces the record.
        if kept.provesNoCallMade { return .proceed(replacing: kept.id) }

        self.swipe?.awaited = kept

        guard let pending = await listing(for: kept) else {
            // A call the server refused can't have landed, so a list that can't be read holds the swipe
            // at the pending-transaction dialog, with the record kept for the swipe that can read it.
            if kept.holdsOnlyRefusedCalls {
                return .stop(.failed(.pendingElsewhere, WithdrawTransportError.pendingUnreadable))
            }
            return .stop(.unknown)
        }

        var sendFailed = false
        if let send = kept.send {
            switch await settle(.send, of: kept, pending: pending) {
            case .finalized:
                return .stop(isSame ? .sent(kept) : .retired(kept))
            case .inFlight, .unreadable:
                return .stop(.unknown)
            case .lost:
                return .stop(.neverStarted(endedRoute(converted: kept.converted != nil, isSame: isSame), lost: [send.ids]))
            case .failed:
                // The server ended it, failed or cancelled, so it can't land: nothing holds the swipe
                // for it, and the next send is made under new ids.
                sendFailed = true
                kept.send?.mayLand = false
            case .none:
                // Ids no call was made under are dropped, so no two attempts ever share a swap.
                if send.mayLand { return .stop(.unknown) }
            case .created where !isSame:
                // Only this device can fund it, and only for the review that made it.
                let mayStillLand = send.mayLand || kept.hasUncertainSell()
                return .stop(mayStillLand ? .unknown : .failed(partial(.pendingElsewhere, after: kept.converted), nil))
            case .created where !kept.sells.allSatisfy(\.completed):
                if send.mayLand { return .stop(.unknown) }
            case .created:
                switch await recover(.send, of: &kept, to: swipe.address, pending: pending) {
                case .finalized: return .stop(.sent(kept))
                case .unknown: return .stop(.unknown)
                case .failed(let route, let error):
                    return .stop(kept.hasUncertainSell() ? .unknown : .failed(partial(route, after: kept.converted), error))
                case .abandoned: break
                }
            }
        }

        var paidIn = false
        for index in kept.sells.indices where !kept.sells[index].completed {
            // Without its exact terms, no answer about the sell can be trusted.
            guard kept.sells[index].sale != nil else { return .stop(.unknown) }
            let settlement: Settlement
            let landing = await settle(.sell(index), of: kept, pending: pending)
            switch landing {
            case .finalized:
                settlement = .finalized
            case .created:
                // Only this device can fund it, and funding it sells what its own review showed. Any other
                // review waits for the swap to leave CREATED, as the send above does.
                guard isSame else {
                    let mayStillLand = kept.hasUncertainSell() || kept.send?.mayLand == true
                    return .stop(mayStillLand ? .unknown : .failed(partial(.pendingElsewhere, after: kept.converted), nil))
                }
                settlement = await recover(.sell(index), of: &kept, to: swipe.address, pending: pending)
            case .failed:
                settlement = .abandoned
            case .inFlight, .unreadable:
                settlement = .unknown
            case .lost:
                return .stop(.neverStarted(endedRoute(converted: kept.converted != nil, isSame: isSame), lost: [kept.sells[index].ids]))
            case .none:
                settlement = kept.sells[index].mayLand ? .unknown : .abandoned
            }
            switch settlement {
            case .finalized:
                let finished = now()
                takeSignedFees(into: &kept)
                kept.sells[index].finalizedAt = finished
                paidIn = true
                guard record(kept.sells[index], in: kept, finalizedAt: finished), persist(kept) else {
                    return .stop(.failed(endedRoute(converted: true, isSame: isSame), nil))
                }
            case .unknown:
                return .stop(.unknown)
            case .failed(let route, let error):
                return .stop(kept.hasUncertainSell(from: index + 1) ? .unknown : .failed(partial(route, after: kept.converted), error))
            case .abandoned:
                break
            }
        }

        guard isSame else {
            // This review came after the withdrawal had failed, over what its sales left.
            if hadEnded, !paidIn { return .proceed(replacing: kept.id) }
            store.remove(id: kept.id)
            return .stop(.failed(endedRoute(converted: kept.converted != nil, isSame: false), nil))
        }

        // Nothing new is sent on top of a sale whose fee isn't known. The server's own answer that the
        // send failed still stands.
        guard provesSignedFees(of: &kept) else {
            return .stop(sendFailed ? .failed(.partiallyConverted, nil) : .unknown)
        }
        guard let converted = kept.converted else { return .proceed(replacing: kept.id) }

        // The review's own sales all finished, so what is left is its send, from the Dollars they paid in.
        guard kept.sells.allSatisfy(\.completed),
              let cover = try? Cover(authorization: kept.authorization, beforeQuarks: kept.sells.first?.dollarsBefore) else {
            return .stop(.failed(.partiallyConverted, nil))
        }
        switch await provenFunds(after: converted.sells, covering: cover) {
        case .funds(let funds, let decision):
            // 4.3d unless the send goes ahead: a quote that moved, a net that fell past 1%, a fee that
            // rose or a send under the minimum.
            guard let decision, decision.verdict == .sendApproved, let held = decision.sendQuarks, kept.send?.mayLand != true else {
                return .stop(.failed(.partiallyConverted, nil))
            }
            return await finish(&kept, sending: held, fundedDollars: funds.holdings[WithdrawEntryFunds.dollarsID] ?? 0, to: swipe.address)
        case .unproven:
            return .stop(.failed(.partiallyConverted, nil))
        case .signedOut:
            stop()
            return .stop(.unknown)
        }
    }

    /// What is left of an attempt the store marked let go: the clearing of its record, which needs no read, or
    /// nothing that can be settled when the record contradicts the marker.
    private func letGoOutcome(of kept: WithdrawSubmissionStore.Attempt, isSame: Bool) -> Outcome {
        guard kept.letGo == .marked else { return .unknown }
        return .neverStarted(endedRoute(converted: kept.converted != nil, isSame: isSame), lost: [])
    }

    // MARK: - Credit-lag hold -

    /// Decides the hold for a swipe over `dollars`, the Dollars of the balances it was planned from, and
    /// keeps the sales as the decision left them. Nil when the sales can't be kept, which stops the swipe.
    private func holdOutcome(dollars: UInt64, swipeSells: Bool) -> WithdrawCreditLagHold.Outcome? {
        guard let nowMs = WithdrawSubmissionStore.milliseconds(now()) else { return nil }
        let evaluation = WithdrawCreditLagHold.evaluate(store.sales(), nowMs: nowMs, dollars: dollars, swipeSells: swipeSells)
        guard evaluation.outcome == .notEvaluated || store.saveSales(evaluation.sales) else { return nil }
        return evaluation.outcome
    }

    /// Keeps the sale of `sell`, which read back finalized at `date`. It expects the most it was signed
    /// to deliver, since a sale signed at two prices can credit either one.
    private func record(_ sell: WithdrawSubmissionStore.KeptSell, in attempt: WithdrawSubmissionStore.Attempt, finalizedAt date: Date) -> Bool {
        store.record(.init(
            id: WithdrawSubmissionStore.saleID(of: sell),
            finalizedAtMs: WithdrawSubmissionStore.milliseconds(date),
            dollarsBefore: sell.dollarsBefore,
            expectedDelivered: attempt.authorization.highestDelivered(of: sell.source, fallback: sell.netQuarks)
        ))
    }

    /// Marks the sales a send funded by `fundedDollars` draws on proven or void, drops every other
    /// unproven one, and keeps the result. Done before the send is made, so a relaunch finds it.
    private func applySend(fundedDollars: UInt64) -> Bool {
        guard let nowMs = WithdrawSubmissionStore.milliseconds(now()) else { return false }
        return store.saveSales(WithdrawCreditLagHold.afterSend(store.sales(), nowMs: nowMs, fundedDollars: fundedDollars).sales)
    }

    /// Sends the kept approval of a swipe that finished it: every sale it made is paid in, and what the
    /// Dollars held, `held` USDF quarks, is what the send signs. The send is kept under its own ids, with
    /// the lower amount in its own field, before the call.
    private func finish(_ kept: inout WithdrawSubmissionStore.Attempt, sending held: UInt64, fundedDollars: UInt64, to address: PublicKey) async -> Kept {
        guard applySend(fundedDollars: fundedDollars) else { return .stop(.unknown) }
        // Sets the signed send either way: Dollars that cover the approved send clear a lower amount a
        // send that ended left behind.
        kept.authorization.keepSend(held)
        kept.destination = address.base58
        kept.send = WithdrawSubmissionStore.KeptSend(ids: .generate(), fundingMaySign: false)
        swipe?.attempt = kept
        let authorization = kept.authorization
        switch await run(.send, of: &kept, to: address) { [transport] ids in
            try await transport.send(authorization, destination: address, swapID: ids.swap, fundingIntentID: ids.funding, mayFund: ids.mayFund)
        } {
        case .finalized: return .stop(.sent(kept))
        case .unknown: return .stop(.unknown)
        case .abandoned: return .stop(.failed(partial(.balanceChanged, after: kept.converted), nil))
        case .failed(let route, let error): return .stop(.failed(partial(route, after: kept.converted), error))
        }
    }

    /// Whether `swipe` is on the review `attempt` was made from. Two reviews of the same figures are two
    /// withdrawals, and after a relaunch no review matches.
    private func isReviewed(_ attempt: WithdrawSubmissionStore.Attempt, by swipe: Swipe) -> Bool {
        reviewed?.attempt == attempt.id && reviewed?.review == swipe.terms.reviewID
    }

    /// Why a swipe stops on a kept withdrawal that ended. On another review, one that moved money
    /// changed the balances that review was planned over.
    private func endedRoute(converted: Bool, isSame: Bool) -> WithdrawFailureRoute {
        guard converted else { return .couldNotComplete }
        return isSame ? .partiallyConverted : .balanceChanged
    }

    /// Forgets the kept attempt `id` once the server answered for every swap it holds, keeping its finished
    /// sales for the credit-lag hold. A call the server refused is no answer, since its swap may exist.
    private func closeIfAnswered(_ id: UUID) {
        guard var kept = stored(id), kept.letGo == .none, !kept.provesNoCallMade else { return }
        if let send = kept.send {
            guard case .ended = send.ids.swap.flatMap({ answers[$0] }) else { return }
        }
        var finished: [(index: Int, date: Date)] = []
        for (index, sell) in kept.sells.enumerated() where !sell.completed {
            switch sell.ids.swap.flatMap({ answers[$0] }) {
            case .finalized(let date): finished.append((index, date))
            case .ended: break
            case nil: guard sell.called == false, !sell.mayLand else { return }
            }
        }
        takeSignedFees(into: &kept)
        guard finished.allSatisfy({ record(kept.sells[$0.index], in: kept, finalizedAt: $0.date) }) else { return }
        store.remove(id: id)
    }

    // MARK: - Delivery -

    /// What the Dollars read after the sales are held to: the approval the review made, the sales of it
    /// that finished and what each was priced to deliver, and the quote it was reviewed at.
    private struct Cover {
        let approval: WithdrawApproval
        let completed: [(source: String, expectedDeliveredQuarks: UInt64)]
        /// The Dollars before the withdrawal's first sale, nil once a relaunch lost the read.
        let beforeQuarks: UInt64?
        let currency: String
        /// Units of `currency` per US dollar, as `Decimal.description`.
        let fx: String

        /// The sales of `authorization`, which a new review's Dollars row never includes.
        init(authorization: WithdrawAuthorization, beforeQuarks: UInt64?) throws {
            approval = try authorization.approval()
            completed = authorization.sells.map { ($0.source, authorization.expectedDelivered(of: $0)) }
            self.beforeQuarks = beforeQuarks
            currency = authorization.currency
            fx = authorization.fx
        }

        /// B7's decision over `funds`, or nil when the quote is no longer the reviewed one: a new rate or
        /// currency needs a new review. `waitEnded` is whether this read is the wait's last.
        func decision(in funds: WithdrawEntryFunds, waitEnded: Bool) -> WithdrawApprovalDecision? {
            guard funds.currency.rawValue == currency, funds.rate.fx.description == fx else { return nil }
            return approval.decide(
                completed: completed,
                dollars: .init(beforeQuarks: beforeQuarks, nowQuarks: funds.holdings[WithdrawEntryFunds.dollarsID] ?? 0, waitEnded: waitEnded),
                flatFeeQuarks: funds.fee.quarks,
                sources: []
            )
        }
    }

    /// What ``provenFunds(after:covering:)`` came to.
    private enum Proof {
        /// Read after every sale was proven, and B7's decision over it: nil when the quote changed. The
        /// wait is over by then, whether the Dollars arrived or it ran out.
        case funds(WithdrawEntryFunds, WithdrawApprovalDecision?)
        /// The sales couldn't be shown paid in time.
        case unproven
        /// The account signed out. Nothing is drawn, failed or reported.
        case signedOut
    }

    /// The funds read after every one of `sells` read back finalized under its exact terms, or
    /// ``Proof/unproven`` when that couldn't be shown in time.
    ///
    /// Each check repeats the whole proof. What the balances hold never stands in for it, since a
    /// deposit looks the same as a sale that paid in. A sale can finalize before the balances show
    /// what it paid, so the proof and the read repeat while the Dollars are short and
    /// nothing else changed. The wait starts at the first short read and spends at most
    /// ``Timing/balanceChecks`` more reads, whether they came back short or failed. Past those the
    /// short funds are returned, and the caller ends as it would have. Failed reads also count
    /// against ``Timing/deliveryChecks`` over the whole proof.
    private func provenFunds(after sells: [WithdrawSubmissionStore.KeptSell], covering cover: Cover) async -> Proof {
        let sales = sells.compactMap(\.sale)
        guard sales.count == sells.count else { return .unproven }
        let tracked = Set(sells.map(\.source))
        var unproven = 0
        // The reads made since the first short one, which is when the wait for the credit starts.
        var waited: Int?
        var interval = timing.deliveryInterval
        var isFirst = true
        while true {
            if !isFirst { try? await sleep(interval) }
            isFirst = false
            guard !isStopped else { return .signedOut }
            do {
                let funds = try await bounded { [transport] in try await transport.trackedFunds(of: tracked, after: sales) }
                // This read is the wait's last once it spent every check, and the decision says so.
                let decision = cover.decision(in: funds, waitEnded: (waited ?? 0) >= timing.balanceChecks)
                guard decision?.verdict == .waitForDollars else { return .funds(funds, decision) }
                waited = (waited ?? 0) + 1
                interval = timing.balanceInterval
            } catch WithdrawTransportError.signedOut {
                // Nothing a later check reads could change that.
                return .signedOut
            } catch {
                // A sign-out that cancelled the read isn't a failed proof, and nothing more is read.
                guard !isStopped else { return .signedOut }
                logger.warning("Couldn't prove the withdrawal's sales paid in", metadata: ["error": "\(error)"])
                unproven += 1
                guard unproven < timing.deliveryChecks else { return .unproven }
                if let spent = waited {
                    guard spent < timing.balanceChecks else { return .unproven }
                    waited = spent + 1
                    interval = timing.balanceInterval
                } else {
                    interval = timing.deliveryInterval
                }
            }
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
        /// The server never got it, and no funding of it may have been signed. Only ``settle(_:of:pending:)``
        /// says this, from the pending list too.
        case lost
    }

    private struct CallIDs: Sendable {
        let swap: SwapId
        let funding: PublicKey
        /// Decides whether this start may sign the leg's funding.
        let mayFund: @Sendable () -> Bool
    }

    /// The funding gate of one start, or of one funding of a created swap. Either call outlives its
    /// budget and can go on after it. The swipe closes a start's gate before funding the swap itself, so
    /// only one of the two ever signs, and closes or revokes both kinds once their call has settled.
    nonisolated private final class StartGate: Sendable {
        private enum Progress { case unasked, asked, closed }

        private let progress = OSAllocatedUnfairLock(initialState: Progress.unasked)
        private let mayFund: @Sendable () -> Bool

        init(_ mayFund: @escaping @Sendable () -> Bool) {
            self.mayFund = mayFund
        }

        /// Whether the call can no longer ask to sign.
        var isClosed: Bool {
            progress.withLock { $0 == .closed }
        }

        /// Whether the call may sign. Counts as asked whatever the answer. The client asks again right
        /// before it signs. `mayFund` runs under the lock, so once this is closed it writes nothing.
        func allows() -> Bool {
            progress.withLock { progress in
                if progress == .unasked { progress = .asked }
                return progress == .asked && mayFund()
            }
        }

        /// Keeps the call from ever signing, or returns false and leaves it open when it already asked to.
        func close() -> Bool {
            progress.withLock { progress in
                if progress == .unasked { progress = .closed }
                return progress == .closed
            }
        }

        /// Keeps the call from signing from now on, even when it already asked to. Says nothing about a
        /// signature it already sent.
        func revoke() {
            progress.withLock { $0 = .closed }
        }
    }

    private func ids(of leg: Leg, in attempt: WithdrawSubmissionStore.Attempt) -> WithdrawSubmissionStore.KeptIDs? {
        switch leg {
        case .sell(let index): attempt.sells[index].ids
        case .send: attempt.send?.ids
        }
    }

    /// The terms the server must have recorded for a sell, or nil for the send.
    private func sale(of leg: Leg, in attempt: WithdrawSubmissionStore.Attempt) -> WithdrawSale? {
        switch leg {
        case .sell(let index): attempt.sells[index].sale
        case .send: nil
        }
    }

    private func mayLand(_ leg: Leg, in attempt: WithdrawSubmissionStore.Attempt) -> Bool {
        switch leg {
        case .sell(let index): attempt.sells[index].mayLand
        case .send: attempt.send?.mayLand ?? false
        }
    }

    private func setMayLand(_ mayLand: Bool, for leg: Leg, in attempt: inout WithdrawSubmissionStore.Attempt) {
        switch leg {
        case .sell(let index): attempt.sells[index].mayLand = mayLand
        case .send: attempt.send?.mayLand = mayLand
        }
    }

    /// Writes `attempt` when it is still the one kept, and returns whether it was. A higher fee
    /// already kept for one of its sales stays.
    private func persist(_ attempt: WithdrawSubmissionStore.Attempt) -> Bool {
        var attempt = attempt
        takeSignedFees(into: &attempt)
        guard store.save(attempt) else { return false }
        if swipe?.attempt?.id == attempt.id { swipe?.attempt = attempt }
        return true
    }

    /// Keeps the conversion fee `sell` is signed at with the attempt before it is sent, so every
    /// later check counts it. A lower fee never replaces one an earlier call was signed at, since
    /// that call can still land. Throws when the attempt is no longer the one kept.
    private func keepSignedFee(of sell: WithdrawAuthorization.Sell, in attempt: WithdrawSubmissionStore.Attempt) -> WillSignSale {
        { [weak self, id = attempt.id] feeQuarks, deliveredQuarks in
            // Changes only the kept copy's fee. A call that outlived its budget can get here late.
            guard let self, !isStopped else { throw WithdrawTransportError.signedOut }
            guard var kept = store.attempt, kept.id == id else { throw WithdrawTransportError.quoteChanged }
            kept.authorization.keepSignedFees([sell.source: feeQuarks])
            kept.authorization.keepSignedDelivered([sell.source: deliveredQuarks])
            guard persist(kept) else { throw WithdrawTransportError.quoteChanged }
        }
    }

    /// Decides whether funding `leg` may be signed, from what the account keeps when it is asked.
    private func fundingGate(for leg: Leg, in attempt: WithdrawSubmissionStore.Attempt) -> @Sendable () -> Bool {
        guard let ids = ids(of: leg, in: attempt) else { return { false } }
        return store.fundingGate(attemptID: attempt.id, ids: ids)
    }

    /// Counts the fees and priced deliveries kept with the stored copy in `attempt` too, so writing it
    /// never lowers a fee, and the sales it keeps carry what each was signed to deliver.
    private func takeSignedFees(into attempt: inout WithdrawSubmissionStore.Attempt) {
        if let kept = store.attempt, kept.id == attempt.id {
            attempt.authorization.keepSignedFees(kept.authorization.signedFeeQuarks)
            if let delivered = kept.authorization.signedDeliveredQuarks {
                attempt.authorization.keepSignedDelivered(delivered)
            }
            if let highest = kept.authorization.signedHighestDeliveredQuarks {
                attempt.authorization.keepSignedDelivered(highest)
            }
        }
        for index in attempt.sells.indices {
            guard let delivered = attempt.authorization.signedDeliveredQuarks?[attempt.sells[index].source] else { continue }
            attempt.sells[index].netQuarks = delivered
        }
    }

    /// Whether every finished sale of `attempt` has the fee it was signed at kept.
    private func provesSignedFees(of attempt: inout WithdrawSubmissionStore.Attempt) -> Bool {
        takeSignedFees(into: &attempt)
        guard let sell = attempt.completedSells.first(where: { !attempt.hasSignedFee(of: $0) }) else { return true }
        logger.warning("A finished sale has no usable signed fee", metadata: ["swapId": "\(sell.ids.swap.map { "\($0)" } ?? "nil")"])
        return false
    }

    /// Why another withdrawal to `destination` may be pending, or nil when none is listed. `owned`
    /// is the send this check is for. The error of a list that can't be read is a reason too.
    ///
    /// The server lists only the swaps waiting on a client, mostly for their funding. One funded a
    /// moment ago is already gone from it, and one another device starts after this read isn't in it
    /// yet, so a clear list narrows the chance of a second withdrawal and never rules it out.
    private func pendingElsewhere(to destination: PublicKey, owned: SwapId?) async -> Error? {
        do {
            let pending = try await bounded { [transport] in try await transport.pendingSwaps() }
            guard let other = pending.first(where: { $0.destinationOwner == destination && $0.swapID != owned }) else {
                return nil
            }
            logger.warning("Another withdrawal to the same wallet is pending", metadata: ["swapId": "\(other.swapID)"])
            return WithdrawTransportError.otherWithdrawalPending
        } catch {
            if case WithdrawTransportError.pendingUnreadable = error {
                // Counts only: the entry can't be read, and nothing of it belongs in a log.
                logger.warning("A pending withdrawal entry can't be read")
            }
            return error
        }
    }

    /// The route a failed pending check ends the swipe on: the pending-transaction dialog when
    /// another withdrawal is listed or an entry can't be read, and a retry when the list itself
    /// couldn't be fetched.
    private func route(blocking blocker: Error) -> WithdrawFailureRoute {
        switch blocker {
        case WithdrawTransportError.otherWithdrawalPending, WithdrawTransportError.pendingUnreadable: .pendingElsewhere
        default: .swipeAgain
        }
    }

    /// Starts a leg no call was made for and waits for it to finalize. `destination` is the wallet
    /// the swipe pays.
    private func run(
        _ leg: Leg,
        of attempt: inout WithdrawSubmissionStore.Attempt,
        to destination: PublicKey,
        start: @escaping @MainActor @Sendable (CallIDs) async throws -> Void
    ) async -> Settlement {
        guard let ids = ids(of: leg, in: attempt), let swap = ids.swap, let funding = ids.fundingIntent,
              leg == .send || sale(of: leg, in: attempt) != nil else {
            return .failed(.swipeAgain, nil)
        }
        let gate = StartGate(fundingGate(for: leg, in: attempt))
        let call = CallIDs(swap: swap, funding: funding, mayFund: { gate.allows() })
        return await self.call(leg, of: &attempt, to: destination, swap: swap, signing: gate, startsSwap: true) { try await start(call) }
    }

    /// Makes one call that can move money, keeping that it may land before it is sent. Makes none
    /// while another withdrawal to `destination` is pending, and changes nothing kept. `gate` is the one
    /// the call signs through. When the answer of a call that `startsSwap` is lost and the server did
    /// create the swap, the same swipe funds it.
    private func call(
        _ leg: Leg,
        of attempt: inout WithdrawSubmissionStore.Attempt,
        to destination: PublicKey,
        swap: SwapId,
        signing gate: StartGate,
        startsSwap: Bool,
        _ body: @escaping @MainActor @Sendable () async throws -> Void
    ) async -> Settlement {
        let settlement = await settleCall(leg, of: &attempt, to: destination, swap: swap, signing: gate, startsSwap: startsSwap, body)
        // The call can go on after this returns. This runs before the outcome is kept or shown.
        switch settlement {
        case .failed, .abandoned:
            // Not even a call that already asked signs for a withdrawal shown as failed.
            gate.revoke()
        case .finalized, .unknown:
            // One that asked may still land, and stays kept as one that may.
            _ = gate.close()
        }
        return settlement
    }

    /// What ``call(_:of:to:swap:signing:startsSwap:_:)`` makes and waits for, leaving `gate` as the call did
    /// unless a funding ran out of time.
    private func settleCall(
        _ leg: Leg,
        of attempt: inout WithdrawSubmissionStore.Attempt,
        to destination: PublicKey,
        swap: SwapId,
        signing gate: StartGate,
        startsSwap: Bool,
        _ body: @escaping @MainActor @Sendable () async throws -> Void
    ) async -> Settlement {
        guard !isStopped else { return .unknown }
        let earlier = mayLand(leg, in: attempt)
        let owned: SwapId? = switch leg {
        case .sell: nil
        case .send: swap
        }
        if let blocker = await pendingElsewhere(to: destination, owned: owned) {
            return earlier ? .unknown : .failed(route(blocking: blocker), blocker)
        }
        guard !isStopped else { return .unknown }
        let sale = sale(of: leg, in: attempt)
        setMayLand(true, for: leg, in: &attempt)
        if case .sell(let index) = leg { attempt.sells[index].called = true }
        attempt.failed = false
        if swipe?.isEarlierVisit != true { visitAttempts.insert(attempt.id) }
        guard persist(attempt) else { return earlier ? .unknown : .failed(.balanceChanged, nil) }

        do {
            // A task of its own, so signing out doesn't cancel it. Its answer tells a call that never
            // went out from one that may still land, and the account stays held until then.
            let sent = Task { @MainActor in try await self.bounded(body) }
            try await sent.value
            takeSignedFees(into: &attempt)
            return await wait(for: swap, sale: sale)
        } catch {
            // Pricing can outlast the call. A funding that hasn't asked to sign by now never does, not even
            // while the swap is looked up. A start may still, and the lookup below then leaves it alone.
            if !startsSwap { _ = gate.close() }
            takeSignedFees(into: &attempt)
            let failure = WithdrawCallFailure(error)
            if case .refused = failure {
                // This call can't land, but one made before it still might.
                // Written after signing out too, or the account would wait forever on a swap that was
                // never started. The account is still held here, so no newer session's write is lost.
                setMayLand(earlier, for: leg, in: &attempt)
                _ = persist(attempt)
            }
            guard !isStopped else { return .unknown }

            // A funding that may have been signed can still pay, whatever refused the call after it.
            let mayBeFunded = ids(of: leg, in: attempt).map { stored(attempt.id)?.mayBeFunded($0) == true } ?? false
            let mayLand = mayLand(leg, in: attempt)
            if !mayLand, !mayBeFunded, let route = failure.route { return .failed(route, error) }
            switch await landing(of: swap, sale: sale) {
            case .finalized: return .finalized
            case .inFlight: return await wait(for: swap, sale: sale)
            case .failed: return .failed(.couldNotComplete, error)
            case .unreadable: return .unknown
            case .none, .lost: return mayLand || mayBeFunded ? .unknown : .failed(.swipeAgain, error)
            case .created:
                if mayLand, !mayBeFunded, startsSwap {
                    return await recover(leg, of: &attempt, to: destination, pending: [], closing: gate)
                }
                return mayLand ? .unknown : .failed(failure.route ?? (leg == .send ? .couldNotComplete : .swipeAgain), error)
            }
        }
    }

    /// Funds a swap the server holds in CREATED, when its recorded terms are exactly the ones kept
    /// and a new call for the same leg would still be authorized. Never starts a swap. `destination`
    /// is the wallet the swipe pays. `start` is the gate of the call that started the swap in this swipe,
    /// closed before funding it; a swap that call may be signing for is left alone.
    private func recover(
        _ leg: Leg,
        of attempt: inout WithdrawSubmissionStore.Attempt,
        to destination: PublicKey,
        pending: [PendingWithdrawSwap],
        closing start: StartGate? = nil
    ) async -> Settlement {
        guard let ids = ids(of: leg, in: attempt), let swap = ids.swap, let funding = ids.fundingIntent else {
            return .unknown
        }
        var listed = pending.first { $0.swapID == swap }
        if listed == nil {
            // GetSwap already has the swap, so the list was read before it was created.
            guard let latest = try? await bounded({ [transport] in try await transport.pendingSwaps() }) else { return .unknown }
            listed = latest.first { $0.swapID == swap }
        }
        guard let match = listed, isExact(match, funding: funding, leg: leg, attempt: attempt) else {
            logger.warning("A created swap doesn't match its kept terms", metadata: [
                "swapId": "\(swap)",
                "isListed": "\(listed != nil)",
            ])
            return mayLand(leg, in: attempt) ? .unknown : .abandoned
        }

        // The list can be ahead of GetSwap, and shows the swap already funded.
        guard match.state == .created else { return .unknown }

        let sale = sale(of: leg, in: attempt)
        takeSignedFees(into: &attempt)
        let authorization = attempt.authorization
        // Without the fee every earlier call may have been signed at, nothing shows what funding this
        // leg would add up to.
        let signed = switch leg {
        case .sell(let index): attempt.sells[..<index] + (mayLand(leg, in: attempt) ? [attempt.sells[index]] : [])
        case .send: attempt.sells[...]
        }
        guard signed.allSatisfy(attempt.hasSignedFee) else {
            logger.warning("A kept sale has no usable signed fee", metadata: ["swapId": "\(swap)"])
            return .unknown
        }
        let paidIn = attempt.converted?.sells ?? []
        let paidInSales = paidIn.compactMap(\.sale)
        // A kept sale that can't be read back proves nothing, so nothing it paid for is funded.
        guard paidInSales.count == paidIn.count else { return .unknown }
        let sources = Set(paidIn.map(\.source) + (sale.map { [$0.source.base58] } ?? []))
        let funds: WithdrawEntryFunds
        do {
            funds = if sources.isEmpty {
                try await bounded { [transport] in try await transport.refreshedFunds() }
            } else {
                try await bounded { [transport] in try await transport.trackedFunds(of: sources, after: paidInSales) }
            }
        } catch {
            return mayLand(leg, in: attempt) ? .unknown : .failed(WithdrawCallFailure(error).route ?? .swipeAgain, error)
        }
        guard funds.currency == currency(of: attempt),
              funds.rate.fx.description == authorization.fx,
              funds.fee.quarks == authorization.feeQuarks,
              (funds.holdings[match.fromMint.base58] ?? 0) >= match.fundingQuarks else {
            return mayLand(leg, in: attempt) ? .unknown : .abandoned
        }

        // The swap may have moved on during those reads.
        switch await landing(of: swap, sale: sale) {
        case .created:
            if let start, !start.close() { return .unknown }
            let sell: WithdrawAuthorization.Sell? = switch leg {
            case .sell(let index): authorization.sells[index]
            case .send: nil
            }
            let gate = StartGate(fundingGate(for: leg, in: attempt))
            let keepFee: WillSignSale = if let sell { keepSignedFee(of: sell, in: attempt) } else { { _, _ in } }
            let willSign: WillSignSale = { feeQuarks, deliveredQuarks in
                // A fee kept for a funding that is never signed would change what the next swipe finds.
                guard !gate.isClosed else { throw WithdrawTransportError.quoteChanged }
                try keepFee(feeQuarks, deliveredQuarks)
            }
            let settlement = await call(leg, of: &attempt, to: destination, swap: swap, signing: gate, startsSwap: false) { [transport] in
                try await transport.fund(match, sell: sell, under: authorization, fundingIntentID: funding, willSign: willSign, mayFund: { gate.allows() })
            }
            // Nothing funds it at these terms again, so the swipe is planned anew.
            switch settlement {
            case .failed(_, WithdrawTransportError.quoteChanged?), .failed(_, WithdrawTransportError.feeChanged?):
                return .abandoned
            case .finalized, .unknown, .failed, .abandoned:
                return settlement
            }
        case .finalized: return .finalized
        case .inFlight: return await wait(for: swap, sale: sale)
        case .failed: return .failed(.couldNotComplete, nil)
        case .none, .unreadable, .lost: return .unknown
        }
    }

    /// Whether the server recorded exactly the kept mints, quantities, fee, funding id and wallet.
    private func isExact(_ pending: PendingWithdrawSwap, funding: PublicKey, leg: Leg, attempt: WithdrawSubmissionStore.Attempt) -> Bool {
        guard pending.fundingIntentID == funding else { return false }
        switch leg {
        case .sell(let index):
            return attempt.sells[index].sale?.matches(pending) == true
        case .send:
            return pending.fromMint == .usdf
                && pending.toMint == .usdc
                && pending.amountQuarks == attempt.authorization.netQuarks
                && pending.feeQuarks == attempt.authorization.feeQuarks
                && pending.destinationOwner?.base58 == attempt.destination
        }
    }

    // MARK: - Reads -

    private func landing(of swap: SwapId, sale: WithdrawSale?) async -> Landing {
        do {
            switch try await bounded({ [transport] in try await transport.state(of: swap, sale: sale) }) {
            case nil: return .none
            case .created: return .created
            case .finalized:
                answers[swap] = .finalized(now())
                return .finalized
            case .failed, .cancelled:
                answers[swap] = .ended
                return .failed
            case .unknown, .funding, .funded, .submitting, .cancelling: return .inFlight
            }
        } catch {
            return .unreadable
        }
    }

    /// The pending swaps to read `attempt`'s unfinished ones against, or nil when they can't be read.
    private func listing(for attempt: WithdrawSubmissionStore.Attempt) async -> [PendingWithdrawSwap]? {
        guard attempt.send != nil || attempt.sells.contains(where: { !$0.completed }) else { return [] }
        return try? await bounded { [transport] in try await transport.pendingSwaps() }
    }

    /// `landing`, read from GetSwap, with what `pending` lists under the same id. A final answer
    /// stands. A swap missing from the list says nothing, since only those waiting on a client are
    /// in it.
    private static func merged(_ landing: Landing, of swap: SwapId, pending: [PendingWithdrawSwap]) -> Landing {
        switch landing {
        case .finalized, .failed, .inFlight, .unreadable, .lost:
            return landing
        case .none, .created:
            guard let listed = pending.first(where: { $0.swapID == swap }) else { return landing }
            return listed.state == .created ? .created : .inFlight
        }
    }

    /// A kept swap's landing, waiting for one in progress and for one a call may still create. One the
    /// server doesn't have and nothing may have funded is lost, however long is waited: a call that creates
    /// it later can't have it funded once the store lets go.
    private func settle(_ leg: Leg, of attempt: WithdrawSubmissionStore.Attempt, pending: [PendingWithdrawSwap]) async -> Landing {
        guard let ids = ids(of: leg, in: attempt), let swap = ids.swap else { return .unreadable }
        let sale = sale(of: leg, in: attempt)
        let landing = Self.merged(await landing(of: swap, sale: sale), of: swap, pending: pending)
        if landing == .none, attempt.isNeverFunded(ids) { return .lost }
        let isWaitedOn = switch landing {
        case .inFlight, .unreadable: true
        case .none: mayLand(leg, in: attempt) || attempt.mayBeFunded(ids)
        case .created, .finalized, .failed, .lost: false
        }
        guard isWaitedOn else { return landing }
        switch await wait(for: swap, sale: sale) {
        case .finalized: return .finalized
        case .failed: return .failed
        case .unknown, .abandoned: return .unreadable
        }
    }

    private func wait(for swap: SwapId, sale: WithdrawSale?) async -> Settlement {
        guard !isStopped else { return .unknown }
        // A task of its own, so settling the swipe or signing out ends the wait early.
        let poll = Task { @MainActor [transport, timing] in
            try await withDeadline(.now + timing.waitTimeout) { @MainActor in
                // This starts a step later, and a cancel can land before the deadline holds the
                // task to cancel, so check both the task and `isStopped`.
                try Task.checkCancellation()
                guard !self.isStopped else { throw CancellationError() }
                return try await transport.waitForTerminalState(of: swap, sale: sale)
            }
        }
        polling = poll
        defer { if polling == poll { polling = nil } }
        let state: SwapState
        do {
            state = try await poll.value
        } catch {
            return .unknown
        }
        guard !isStopped else { return .unknown }
        switch state {
        case .finalized:
            answers[swap] = .finalized(now())
            return .finalized
        case .failed, .cancelled:
            answers[swap] = .ended
            return .failed(.couldNotComplete, nil)
        case .unknown, .created, .funding, .funded, .submitting, .cancelling: return .unknown
        }
    }

    /// Runs `call` within the call budget. Once stopped, an answer throws `CancellationError`, so
    /// nothing goes on from it, and a call not made yet throws ``WithdrawTransportError/signedOut``.
    private func bounded<T: Sendable>(_ call: @escaping @MainActor @Sendable () async throws -> T) async throws -> T {
        let answer = try await withDeadline(.now + timing.callTimeout) { @MainActor in
            // Checked here and not before, since this starts a step later.
            guard !self.isStopped else { throw WithdrawTransportError.signedOut }
            return try await call()
        }
        guard !isStopped else { throw CancellationError() }
        return answer
    }

    // MARK: - Read back -

    /// Draws what the server says about the swipe on screen, or about the earlier attempt it waits
    /// on. Starts, funds and keeps nothing.
    private func readBack(celebrate: Bool) async {
        switch state {
        case .submitting, .stillProcessing: break
        case .idle, .succeeded, .failed, .superseded: return
        }
        guard !isStopped, !store.isUnreadable else { return }
        if let swipe, !swipe.concluded, swipe.target == nil, !isRunning {
            // The withdrawal this swipe waits on had no ids yet.
            self.swipe?.awaited = store.attempt
            if store.attempt == nil, !store.isBusy { conclude(.retired(nil), for: swipe.id, celebrate: celebrate) }
        }
        guard let swipe, !swipe.concluded, let captured = swipe.target else { return }

        // Another withdrawal may be kept by now. Only the captured one is read, never that one.
        let kept = stored(captured.id)
        let attempt = kept ?? captured
        let isOwn = swipe.attempt != nil
        let outcome = await outcome(of: attempt, isSame: isOwn || isReviewed(attempt, by: swipe), isOwn: isOwn)

        // The reads describe the attempt as it was. A run may have moved it on, or replaced it.
        guard let current = self.swipe, current.id == swipe.id, !current.concluded else { return }
        // Once the store let go of the captured attempt, no other coordinator's run can move it on.
        let latest = stored(captured.id)
        let isIdle = !isRunning && (latest == nil || !store.isBusy)
        guard current.target?.id == captured.id, latest == kept else {
            if isIdle { await readBack(celebrate: celebrate) }
            return
        }

        switch outcome {
        case nil:
            return
        case .sent where isOwn:
            // The run would only read the same thing, so there is no reason to wait for it.
            conclude(outcome!, for: swipe.id, celebrate: celebrate)
        case .sent, .retired, .unknown, .failed, .neverStarted:
            guard isIdle else { return }
            conclude(outcome!, for: swipe.id, celebrate: celebrate)
        }
    }

    /// The kept attempt named `id`, or nil when none or another is kept.
    private func stored(_ id: UUID) -> WithdrawSubmissionStore.Attempt? {
        store.attempt.flatMap { $0.id == id ? $0 : nil }
    }

    /// The failure to end the run of swipe `id` on when the server never got its last call, or nil when
    /// that can't be shown and the run stays on 4.2. Reads what Check Status reads, once.
    private func lostStart(of id: UUID) async -> Outcome? {
        guard !isStopped, let swipe, swipe.id == id, !swipe.concluded,
              let own = swipe.attempt, let kept = stored(own.id),
              let outcome = await outcome(of: kept, isSame: true, isOwn: true),
              case .neverStarted = outcome else { return nil }
        return outcome
    }

    /// What the server says about `attempt`'s swaps, or nil while one may still move money. A send
    /// whose ids were kept but never used says nothing about the sales before it, so those are
    /// read too.
    private func outcome(of attempt: WithdrawSubmissionStore.Attempt, isSame: Bool, isOwn: Bool) async -> Outcome? {
        switch attempt.letGo {
        case .none: break
        case .marked: return letGoOutcome(of: attempt, isSame: isSame)
        case .contradictory: return nil
        }
        let pending = await listing(for: attempt)
        var sendFailed = false
        var lost: [WithdrawSubmissionStore.KeptIDs] = []
        if let send = attempt.send {
            switch await reading(of: send.ids, sale: nil, mayLand: send.mayLand, in: attempt, pending: pending) {
            case .finalized: return isSame ? .sent(attempt) : .retired(attempt)
            case .moving: return nil
            case .failed: sendFailed = true
            case .lost: lost.append(send.ids)
            case .neverStarted: break
            }
        }
        guard let sells = await sellsReading(attempt, pending: pending) else { return nil }
        lost += sells.lost
        let route = endedRoute(converted: sells.converted, isSame: isSame)
        if !lost.isEmpty { return .neverStarted(route, lost: lost) }
        if sells.converted { return .failed(route, nil) }
        return .failed(isOwn || !isSame || sendFailed ? route : .swipeAgain, nil)
    }

    private enum Reading {
        case finalized
        /// It may still move money.
        case moving
        /// The server says it failed or was cancelled.
        case failed
        /// Nothing funded it and nothing will.
        case neverStarted
        /// A call was made that the server never got, and no funding of it may have been signed.
        case lost
    }

    /// What GetSwap and `pending` say about one swap. Without the list, nil, only a final answer
    /// settles it.
    private func reading(
        of ids: WithdrawSubmissionStore.KeptIDs,
        sale: WithdrawSale?,
        mayLand: Bool,
        in attempt: WithdrawSubmissionStore.Attempt,
        pending: [PendingWithdrawSwap]?
    ) async -> Reading {
        guard let swap = ids.swap else { return .moving }
        switch Self.merged(await landing(of: swap, sale: sale), of: swap, pending: pending ?? []) {
        case .finalized: return .finalized
        case .failed: return .failed
        case .none where pending != nil && attempt.isNeverFunded(ids): return .lost
        case .none where attempt.mayBeFunded(ids): return .moving
        case .none, .created: return mayLand || pending == nil ? .moving : .neverStarted
        case .inFlight, .unreadable, .lost: return .moving
        }
    }

    /// Whether anything was converted and which sells the server never got, or nil while a sell may still
    /// move money.
    private func sellsReading(
        _ attempt: WithdrawSubmissionStore.Attempt,
        pending: [PendingWithdrawSwap]?
    ) async -> (converted: Bool, lost: [WithdrawSubmissionStore.KeptIDs])? {
        var converted = attempt.earlier != nil
        var lost: [WithdrawSubmissionStore.KeptIDs] = []
        for sell in attempt.sells {
            if sell.completed {
                converted = true
                continue
            }
            guard let sale = sell.sale else { return nil }
            switch await reading(of: sell.ids, sale: sale, mayLand: sell.mayLand, in: attempt, pending: pending) {
            case .finalized: converted = true
            case .moving: return nil
            case .lost: lost.append(sell.ids)
            case .failed, .neverStarted: break
            }
        }
        return (converted, lost)
    }
}

/// The error reported for a failure no thrown error describes, such as a plan that changed.
nonisolated struct WithdrawSubmissionFailure: Error, Equatable {
    let route: WithdrawFailureRoute
}
