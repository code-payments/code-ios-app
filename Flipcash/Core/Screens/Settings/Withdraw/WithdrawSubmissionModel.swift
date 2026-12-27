//
//  WithdrawSubmissionModel.swift
//  Flipcash
//

import Foundation
import Observation
import FlipcashCore
import FlipcashUI

/// What the Withdraw v2 screens show from the swipe on (§7 D2 and D3): the wait in place, the
/// trays and the receipt.
///
/// ``WithdrawSubmissionCoordinator`` moves the money and says what happened; this turns each of its
/// states into one screen and never starts a withdrawal except from ``submit(terms:address:)``.
@MainActor
@Observable
final class WithdrawSubmissionModel {

    /// Where the swipe on Review is.
    enum Phase: Equatable {
        case idle
        /// 4.1: the swipe loads in place and back is locked.
        case submitting
        /// The withdrawal confirmed in place: the check holds before 4.4 is pushed.
        case confirmed
    }

    /// The tray over the screen.
    enum Tray: Equatable, Identifiable {
        /// 4.2.
        case stillProcessing
        /// One of the 4.3 trays, or 2.10. Never ``WithdrawFailureRoute/swipeAgain``,
        /// ``WithdrawFailureRoute/feeChanged`` or ``WithdrawFailureRoute/pendingElsewhere``.
        case failure(WithdrawFailureRoute)

        var id: String { "\(self)" }
    }

    /// The tray button whose fetch is running.
    enum PendingAction: Equatable {
        case checkStatus
        case retry
        case changeAmount
    }

    /// The swipe ended with nothing to play: a tray, 4.4 or nothing shows instead.
    struct EndedQuietly: Error {}

    /// How long 3.6's shake gets before a fresh quote rebuilds the swipe under it.
    static let shakeTime: Duration = .milliseconds(500)

    private(set) var phase: Phase = .idle
    private(set) var tray: Tray?
    private(set) var pendingAction: PendingAction?

    /// Whether 3.6's "Swipe didn't go through. Swipe again to retry." shows.
    private(set) var showsRetryNotice = false

    /// The dialog over Review, or nil.
    var dialogItem: DialogItem?

    /// Bumped once per withdrawal seen to confirm, to play the success haptic.
    private(set) var confirmations = 0

    /// What 4.4 shows, once it was pushed.
    private(set) var receipt: WithdrawReceipt?

    /// Opens 4.4.
    @ObservationIgnored var onReceipt: @MainActor () -> Void = {}
    /// Returns to the page that opened the flow.
    @ObservationIgnored var onExit: @MainActor () -> Void = {}
    /// Plans the amount again from fresh funds, returning why it can't go ahead, or nil. Submits
    /// nothing.
    @ObservationIgnored var onRequote: @MainActor () async -> WithdrawFailureRoute? = { nil }
    /// Stops the swipe on Review until fresh terms land, because a fee it shows is no longer charged.
    @ObservationIgnored var onFeeChanged: @MainActor () -> Void = {}
    /// Loads Review's terms again in place, returning why they can't be sent, or nil. Submits nothing.
    @ObservationIgnored var onRefreshTerms: @MainActor () async -> WithdrawFailureRoute? = { nil }
    /// Fetches the balance amount entry shows.
    @ObservationIgnored var onReloadBalance: @MainActor () async -> Void = {}
    /// Returns to amount entry.
    @ObservationIgnored var onChangeAmount: @MainActor () -> Void = {}

    @ObservationIgnored private let coordinator: WithdrawSubmissionCoordinator?
    @ObservationIgnored private var swipe: CheckedContinuation<Void, any Error>?
    /// How a failed swipe ends. Held until its run returns, because the coordinator ignores a next
    /// swipe while one runs.
    @ObservationIgnored private var failure: Result<Void, any Error>?
    /// Whether the last run ended on a changed fee and the refresh that follows hasn't ended yet.
    @ObservationIgnored private var needsFreshTerms = false
    @ObservationIgnored private var confirmed: WithdrawReceipt?
    @ObservationIgnored private var isInBackground = false
    /// Whether the app left the foreground since the swipe, so its outcome plays nothing (Q35).
    @ObservationIgnored private var leftForeground = false
    @ObservationIgnored private var hasExited = false
    /// Whether this flow submitted. Until then the coordinator only speaks of an earlier visit's
    /// withdrawal.
    @ObservationIgnored private var hasSubmitted = false
    /// Bumped whenever the tray changes, so a fetch started from an earlier one is dropped.
    @ObservationIgnored private var trayGeneration = 0

    /// - Parameter coordinator: Runs the withdrawals, or nil where nothing may be submitted.
    init(coordinator: WithdrawSubmissionCoordinator?) {
        self.coordinator = coordinator
        coordinator?.startVisit()
        coordinator?.onStateChange = { [weak self] state in self?.apply(state) }
    }

    // MARK: - Derived -

    /// Whether a swipe can really submit.
    var isLive: Bool { coordinator != nil }

    /// What a review notes of the kept withdrawal, taken before it reads its balances.
    var keptNote: WithdrawInterruptedSwipe.Noted? { coordinator?.keptNote }

    /// Whether back is locked and the card is dimmed.
    var isBusy: Bool { phase != .idle }

    /// Whether the quote on screen must stay as it is: a swipe or a tray depends on it.
    var holdsQuote: Bool { isBusy || tray != nil || receipt != nil || hasExited }

    /// Whether Review's periodic refresh must wait: for what holds the quote, or for the refresh that
    /// follows a changed fee.
    var holdsRefresh: Bool { holdsQuote || needsFreshTerms }

    // MARK: - Swipe -

    /// Submits `terms` to `address`, returning once the withdrawal confirmed in place. Throws
    /// `SwipeControlFailure` for 3.6 and ``EndedQuietly`` when a tray or 4.4 takes over.
    func submit(terms: WithdrawReviewedTerms, address: PublicKey) async throws {
        guard let coordinator, !holdsQuote else { throw EndedQuietly() }
        guard !coordinator.isRunning else {
            // Only an earlier visit's withdrawal can still run here, and Money shows that one.
            done()
            throw EndedQuietly()
        }
        phase = .submitting
        hasSubmitted = true
        showsRetryNotice = false
        dialogItem = nil
        failure = nil
        needsFreshTerms = false
        leftForeground = isInBackground
        try await withCheckedThrowingContinuation { continuation in
            swipe = continuation
            Task {
                await coordinator.submit(terms: terms, address: address)
                endSwipe(failure ?? .failure(EndedQuietly()))
                await refreshTermsIfNeeded()
            }
        }
    }

    /// Loads fresh terms after a changed fee. The user reads them and swipes again themselves.
    private func refreshTermsIfNeeded() async {
        guard needsFreshTerms else { return }
        try? await Task.sleep(for: Self.shakeTime)
        let refusal = holdsQuote ? nil : await onRefreshTerms()
        needsFreshTerms = false
        if let refusal { present(refusal: refusal) }
    }

    /// The check held for its second: opens 4.4, once.
    func finishConfirmation() {
        guard let confirmed else { return }
        self.confirmed = nil
        show(confirmed)
    }

    private func apply(_ state: WithdrawSubmissionState) {
        guard hasSubmitted, !hasExited, receipt == nil, confirmed == nil else { return }
        switch state {
        case .idle, .submitting:
            return
        case .stillProcessing:
            phase = .idle
            present(.stillProcessing)
            endSwipe(.failure(EndedQuietly()))
        case .succeeded(let sent):
            let plays = sent.celebrate && !leftForeground
            if plays { confirmations += 1 }
            if plays, phase == .submitting {
                phase = .confirmed
                confirmed = sent
                endSwipe(.success(()))
            } else {
                show(sent)
                endSwipe(.failure(EndedQuietly()))
            }
        case .failed(let route):
            let plays = phase == .submitting && !leftForeground
            phase = .idle
            switch route {
            case .pendingElsewhere:
                // A dialog, not a tray or 3.6's notice. "OK" only dismisses it.
                present(nil)
                dialogItem = .anotherTransactionIsPending
                failure = .failure(EndedQuietly())
            case .swipeAgain, .feeChanged:
                present(nil)
                showsRetryNotice = true
                failure = .failure(plays ? SwipeControlFailure() : EndedQuietly())
                if route == .feeChanged {
                    needsFreshTerms = true
                    onFeeChanged()
                }
            case .rateUnavailable, .balanceChanged, .feeExceedsAmount, .couldNotComplete, .partiallyConverted:
                present(.failure(route))
                failure = .failure(EndedQuietly())
            }
        case .superseded:
            phase = .idle
            failure = .failure(EndedQuietly())
            done()
        }
    }

    private func endSwipe(_ result: Result<Void, any Error>) {
        swipe?.resume(with: result)
        swipe = nil
        failure = nil
    }

    private func show(_ sent: WithdrawReceipt) {
        present(nil)
        phase = .idle
        receipt = sent
        onReceipt()
    }

    // MARK: - Lifecycle -

    /// The app left the foreground: the outcome of a swipe in progress plays nothing.
    func enterBackground() {
        isInBackground = true
        leftForeground = true
    }

    /// The app came back: draws the withdrawal's latest state, submitting nothing (Q35).
    func enterForeground() async {
        guard isInBackground else { return }
        isInBackground = false
        guard !hasExited, receipt == nil else { return }
        if confirmed != nil {
            finishConfirmation()
            return
        }
        guard phase == .submitting || tray == .stillProcessing else { return }
        await coordinator?.resume()
    }

    // MARK: - Trays -

    /// Shows the tray for `route`, which was found without a swipe.
    func present(refusal route: WithdrawFailureRoute) {
        guard !holdsQuote else { return }
        present(.failure(route))
    }

    private func present(_ next: Tray?) {
        guard tray != next else { return }
        trayGeneration += 1
        pendingAction = nil
        tray = next
    }

    /// The tray was closed by its X, a drag or the scrim. Only 4.2 can be.
    func trayClosed() {
        guard tray == .stillProcessing else { return }
        done()
    }

    /// "Done" and 4.3b's "Cancel" return to the opener. A withdrawal still running goes on.
    func done() {
        guard !hasExited else { return }
        hasExited = true
        present(nil)
        onExit()
    }

    /// "Cancel" on 4.3a and 2.10: back to the screen under the tray.
    func cancel() {
        present(nil)
    }

    /// 4.2's "Check Status": reads the withdrawal and never submits (Q17).
    func checkStatus() async {
        guard tray == .stillProcessing, pendingAction == nil else { return }
        let generation = trayGeneration
        pendingAction = .checkStatus
        await coordinator?.checkStatus()
        if generation == trayGeneration { pendingAction = nil }
    }

    /// "Try Again" and "Review Again": back to Review with a fresh quote. The user swipes again
    /// themselves.
    func retry() async {
        guard tray != nil, tray != .stillProcessing, pendingAction == nil else { return }
        let generation = trayGeneration
        pendingAction = .retry
        let refusal = await onRequote()
        guard generation == trayGeneration else { return }
        pendingAction = nil
        showsRetryNotice = false
        present(refusal.map(Tray.failure))
    }

    /// "Change Amount": back to amount entry, the amount kept, with the balance fetched again.
    func changeAmount() async {
        guard tray != nil, tray != .stillProcessing, pendingAction == nil else { return }
        let generation = trayGeneration
        pendingAction = .changeAmount
        await onReloadBalance()
        guard generation == trayGeneration else { return }
        present(nil)
        showsRetryNotice = false
        onChangeAmount()
    }
}
