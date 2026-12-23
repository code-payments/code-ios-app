//
//  WithdrawV2SubmitFlowTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
import FlipcashUI
@testable import Flipcash

/// The Withdraw v2 stack over the real coordinator, a fake transport and a wall clock the test moves.
@MainActor
private final class FlowRig {

    /// How the swipe on Review ended.
    enum Swipe: Equatable {
        /// The check plays in the thumb.
        case confirmed
        /// 3.6's shake plays.
        case shook
        /// Nothing plays: a tray or 4.4 shows instead.
        case quiet
        /// Review refused the swipe before it submitted anything.
        case refused
    }

    struct LoadFailed: Error {}

    let rig: WithdrawRig
    let submission: WithdrawSubmissionModel
    private(set) var model: WithdrawV2FlowModel!
    /// What the next fetch before or during Review answers, or nil to fail it.
    var fresh: WithdrawEntryFunds?
    private(set) var loads = 0
    private(set) var exits = 0

    /// - Parameters:
    ///   - shown: The funds the flow opens on.
    ///   - submitted: The funds each of the submission's own refreshes answers, in order.
    init(
        _ shown: WithdrawEntryFunds,
        submitted: [WithdrawEntryFunds]? = nil,
        callTimeout: Duration = .milliseconds(150),
        conversions: WithdrawConversions = .available
    ) {
        rig = WithdrawRig(funds: submitted ?? [shown], callTimeout: callTimeout)
        rig.transport.conversions = conversions
        submission = WithdrawSubmissionModel(coordinator: rig.coordinator)
        fresh = shown
        model = WithdrawV2FlowModel(
            funds: shown,
            checker: { _ in .valid },
            refresh: WithdrawQuoteRefresh(interval: .seconds(15)) { [weak self] in
                guard let self else { throw LoadFailed() }
                self.loads += 1
                guard let fresh = self.fresh else { throw LoadFailed() }
                return fresh
            },
            submission: submission,
            onExit: { [weak self] in self?.exits += 1 }
        )
    }

    var review: WithdrawReviewModel {
        get throws { try #require(model.reviewModel) }
    }

    /// Enters `amount` and a checked address, stopping before the address step's Next.
    func reachAddress(_ amount: String = "10") async throws {
        model.amountModel.enteredAmount = amount
        model.amountModel.next()
        let address = try #require(model.addressModel)
        address.paste(WithdrawFunds.destination.base58)
        try await WithdrawRig.until { address.canProceed }
    }

    func reachReview(_ amount: String = "10") async throws {
        try await reachAddress(amount)
        model.addressModel?.next()
        try await WithdrawRig.until { self.model.path.last == .review }
    }

    func swipe() async throws -> Swipe {
        let review = try review
        return await Self.outcome(of: review, arm: review.swipeArm)
    }

    static func outcome(of review: WithdrawReviewModel, arm: Int) async -> Swipe {
        do {
            try await review.commitSwipe(arm: arm)
            return .confirmed
        } catch is SwipeControlFailure {
            return .shook
        } catch is WithdrawSubmissionModel.EndedQuietly {
            return .quiet
        } catch {
            return .refused
        }
    }

    /// Swipes without waiting for the end, returning once the transport reached `reached`.
    func startSwipe(until reached: @escaping @MainActor () -> Bool) async throws -> Task<Swipe, Never> {
        let review = try review
        let task = Task { await Self.outcome(of: review, arm: review.swipeArm) }
        try await WithdrawRig.until { reached() }
        return task
    }

    /// Moves the wall clock past the 30 seconds a swipe loads in place.
    func passThirtySeconds() {
        rig.wall.date += 30
        rig.coordinator.refreshClock()
    }

    func releaseSend() {
        rig.transport.heldSend?.resume()
        rig.transport.heldSend = nil
    }

    var sentSwap: SwapId {
        get throws { try #require(rig.store.attempt?.send?.ids.swap) }
    }
}

/// Withdraw v2 from the swipe to the receipt and every failure (§7 D2 and D3), through the
/// production stack, Review, coordinator and store.
@MainActor
@Suite("Withdraw v2 submit flow")
struct WithdrawV2SubmitFlowTests {}

// MARK: - D2 · Swipe, wait, receipt -

extension WithdrawV2SubmitFlowTests {

@MainActor
@Suite("D2 · Swipe, wait and receipt")
struct Outcome {

    @Test("A confirmed swipe holds its check on Review, then opens the receipt once")
    func confirmed_opensReceiptOnce() async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly)
        try await flow.reachReview()

        #expect(try await flow.swipe() == .confirmed)
        #expect(flow.submission.phase == .confirmed)
        #expect(flow.submission.isBusy)
        #expect(flow.model.path == [.address, .review])

        flow.submission.finishConfirmation()
        flow.submission.finishConfirmation()

        #expect(flow.model.path == [.address, .review, .receipt])
        #expect(flow.submission.receipt?.usdcMicros == 9_750_000)
        #expect(flow.submission.receipt?.destination == WithdrawFunds.destination.base58)
        #expect(flow.submission.confirmations == 1)
        #expect(flow.rig.transport.sends.count == 1)
        #expect(flow.exits == 0)

        flow.submission.done()
        flow.submission.done()
        #expect(flow.exits == 1)
    }

    @Test("While the swipe loads back is locked, no tray shows and a second swipe submits nothing")
    func submitting_locksReview() async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly, callTimeout: .seconds(2))
        flow.rig.transport.holdSend = true
        try await flow.reachReview()
        let swipe = try await flow.startSwipe { flow.rig.transport.heldSend != nil }

        #expect(flow.submission.phase == .submitting)
        #expect(flow.submission.tray == nil)
        #expect(flow.submission.holdsQuote)
        flow.model.showBreakdown()
        #expect(flow.model.path == [.address, .review])
        #expect(try await flow.swipe() == .quiet)
        #expect(flow.submission.phase == .submitting)

        flow.releaseSend()
        #expect(await swipe.value == .confirmed)
        #expect(flow.rig.transport.sends.count == 1)
    }

    @Test("Thirty seconds after the swipe the Still Processing tray opens, and a later confirmation goes straight to the receipt")
    func thirtySeconds_thenConfirmed() async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly, callTimeout: .seconds(2))
        flow.rig.transport.holdSend = true
        try await flow.reachReview()
        let swipe = try await flow.startSwipe { flow.rig.transport.heldSend != nil }

        flow.rig.wall.date += 29
        flow.rig.coordinator.refreshClock()
        #expect(flow.submission.tray == nil)
        flow.rig.wall.date += 1
        flow.rig.coordinator.refreshClock()

        #expect(await swipe.value == .quiet)
        #expect(flow.submission.tray == .stillProcessing)
        #expect(!flow.submission.isBusy)

        flow.releaseSend()
        try await WithdrawRig.until { flow.submission.receipt != nil }
        #expect(flow.model.path == [.address, .review, .receipt])
        #expect(flow.submission.tray == nil)
        #expect(flow.submission.phase == .idle)
        #expect(flow.rig.transport.sends.count == 1)
    }

    @Test("The thirty seconds count the conversion, which goes on to one sale and one send")
    func thirtySeconds_duringConversion() async throws {
        let flow = FlowRig(WithdrawFunds.mixed, submitted: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered], callTimeout: .seconds(2))
        flow.rig.transport.holdNextWait = true
        try await flow.reachReview()
        let swipe = try await flow.startSwipe { flow.rig.transport.heldWait != nil }

        flow.passThirtySeconds()
        #expect(await swipe.value == .quiet)
        #expect(flow.submission.tray == .stillProcessing)
        #expect(flow.rig.transport.sends.isEmpty)

        flow.rig.transport.heldWait?.resume()
        flow.rig.transport.heldWait = nil
        try await WithdrawRig.until { flow.submission.receipt != nil }
        #expect(flow.rig.transport.sells.count == 1)
        #expect(flow.rig.transport.sends.count == 1)
    }

    @Test("Check Status reads the withdrawal without submitting, and shows what it finds", arguments: [
        (SwapState.submitting, false, WithdrawSubmissionModel.Tray?.some(.stillProcessing)),
        (.finalized, true, nil),
        (.failed, false, .some(.failure(.couldNotComplete))),
    ])
    func checkStatus(state: SwapState, opensReceipt: Bool, tray: WithdrawSubmissionModel.Tray?) async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly)
        flow.rig.transport.sendLands = false
        flow.rig.transport.unanswered = [.send]
        try await flow.reachReview()
        #expect(try await flow.swipe() == .quiet)
        #expect(flow.submission.tray == .stillProcessing)
        let calls = flow.rig.transport.moneyCalls

        flow.rig.transport.serverStates[try flow.sentSwap] = state
        await flow.submission.checkStatus()

        #expect(flow.submission.tray == tray)
        #expect((flow.model.path.last == .receipt) == opensReceipt)
        #expect(flow.submission.pendingAction == nil)
        #expect(flow.rig.transport.moneyCalls == calls)
    }

    @Test("Done and the close button both leave Still Processing for Money and keep the attempt", arguments: [true, false])
    func stillProcessing_leaves(byDone: Bool) async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly)
        flow.rig.transport.sendLands = false
        flow.rig.transport.unanswered = [.send]
        try await flow.reachReview()
        #expect(try await flow.swipe() == .quiet)

        if byDone { flow.submission.done() } else { flow.submission.trayClosed() }

        #expect(flow.exits == 1)
        #expect(flow.submission.tray == nil)
        #expect(flow.rig.store.attempt?.send != nil)
    }

    @Test("A confirmation that lands after leaving moves no screen")
    func confirmedAfterLeaving_isSilent() async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly, callTimeout: .seconds(2))
        flow.rig.transport.holdSend = true
        try await flow.reachReview()
        let swipe = try await flow.startSwipe { flow.rig.transport.heldSend != nil }
        flow.passThirtySeconds()
        _ = await swipe.value
        flow.submission.done()

        flow.releaseSend()
        try await WithdrawRig.until { flow.rig.succeeded }

        #expect(flow.model.path == [.address, .review])
        #expect(flow.submission.confirmations == 0)
        #expect(flow.exits == 1)
    }

    @Test("Coming back after a confirmation in the background opens the receipt with no haptic")
    func background_confirmed() async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly, callTimeout: .seconds(2))
        flow.rig.transport.holdSend = true
        try await flow.reachReview()
        let swipe = try await flow.startSwipe { flow.rig.transport.heldSend != nil }

        flow.submission.enterBackground()
        flow.releaseSend()
        #expect(await swipe.value == .quiet)
        await flow.submission.enterForeground()

        #expect(flow.model.path == [.address, .review, .receipt])
        #expect(flow.submission.confirmations == 0)
        #expect(flow.rig.transport.sends.count == 1)
    }

    @Test("Coming back past thirty seconds shows Still Processing and submits nothing")
    func background_stillProcessing() async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly, callTimeout: .seconds(2))
        flow.rig.transport.holdSend = true
        try await flow.reachReview()
        let swipe = try await flow.startSwipe { flow.rig.transport.heldSend != nil }

        flow.submission.enterBackground()
        flow.rig.wall.date += 45
        await flow.submission.enterForeground()

        #expect(flow.submission.tray == .stillProcessing)
        #expect(await swipe.value == .quiet)
        #expect(flow.rig.transport.sends.count == 1)
        flow.releaseSend()
        try await WithdrawRig.until { flow.submission.receipt != nil }
    }

    @Test("Leaving during the check's hold opens the receipt on return, once")
    func background_duringHold() async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly)
        try await flow.reachReview()
        #expect(try await flow.swipe() == .confirmed)

        flow.submission.enterBackground()
        await flow.submission.enterForeground()
        flow.submission.finishConfirmation()

        #expect(flow.model.path == [.address, .review, .receipt])
        #expect(flow.submission.confirmations == 1)
    }

    @Test("A Canadian user reviews CA$ figures and the receipt shows the USDC sent")
    func cad_receipt() async throws {
        let flow = FlowRig(WithdrawFunds.cad(fx: 1.4, feeMicros: 350_000))
        try await flow.reachReview("1.89")
        #expect(try flow.review.amountText == "CA$1.89")
        #expect(try flow.review.feeText == "CA$0.35")

        #expect(try await flow.swipe() == .confirmed)
        flow.submission.finishConfirmation()

        let receipt = try #require(flow.submission.receipt)
        #expect(receipt.currency == .cad)
        #expect(receipt.usdcMicros == 1_100_000)
        #expect(WithdrawReviewModel.usdcText(receipt.usdcMicros) == "$1.10 USDC")
    }

    @Test("The receipt shortens the address to its first five and last four characters")
    func receipt_shortensAddress() {
        #expect(WithdrawV2ReceiptScreen.shortened("83udhABCDEFGHJKLvMJD") == "83udh…vMJD")
    }
}

// MARK: - D3 · Failures -

@MainActor
@Suite("D3 · Failures")
struct Failures {

    @Test("A failure before anything moved shakes the swipe and shows the retry line, and the next swipe sends")
    func swipeAgain() async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly)
        flow.rig.transport.refreshError = URLError(.notConnectedToInternet)
        try await flow.reachReview()

        #expect(try await flow.swipe() == .shook)
        #expect(flow.submission.showsRetryNotice)
        #expect(flow.submission.tray == nil)
        #expect(!flow.submission.isBusy)
        #expect(flow.rig.transport.moneyCalls.isEmpty)

        flow.rig.transport.refreshError = nil
        #expect(try await flow.swipe() == .confirmed)
        #expect(!flow.submission.showsRetryNotice)
        #expect(flow.rig.transport.sends.count == 1)
    }

    @Test("Without a fresh rate the Rate Unavailable tray opens; Try Again only plans Review again")
    func rateUnavailable() async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly)
        flow.rig.transport.refreshError = WithdrawTransportError.rateUnavailable
        try await flow.reachReview()
        #expect(try await flow.swipe() == .quiet)
        #expect(flow.submission.tray == .failure(.rateUnavailable))

        flow.fresh = nil
        await flow.submission.retry()
        #expect(flow.submission.tray == .failure(.rateUnavailable))
        #expect(flow.submission.pendingAction == nil)

        flow.fresh = WithdrawFunds.dollarsOnly
        await flow.submission.retry()
        #expect(flow.submission.tray == nil)
        #expect(flow.model.path == [.address, .review])
        #expect(flow.rig.transport.moneyCalls.isEmpty)
        #expect(try flow.review.canSwipe)
    }

    @Test("A dearer fee shows the retry line, shows the new terms in place, and sends only after a fresh swipe")
    func feeChanged_reviewsInPlace() async throws {
        let dearer = WithdrawFunds.usd(dollars: 20_000_000, feeMicros: 500_000)
        let flow = FlowRig(WithdrawFunds.dollarsOnly, submitted: [dearer])
        try await flow.reachReview()
        #expect(try flow.review.receiveText == "$9.75 USDC")
        flow.fresh = dearer

        #expect(try await flow.swipe() == .shook)
        #expect(flow.submission.showsRetryNotice)
        #expect(flow.submission.tray == nil)
        #expect(try !flow.review.canSwipe)
        #expect(try await flow.swipe() == .refused)

        try await WithdrawRig.until { flow.model.reviewModel?.canSwipe == true }
        #expect(try flow.review.receiveText == "$9.50 USDC")
        #expect(try flow.review.phase == .ready)
        #expect(try flow.review.pill == nil)
        #expect(flow.submission.showsRetryNotice)
        #expect(flow.submission.tray == nil)
        #expect(flow.model.path == [.address, .review])
        #expect(flow.rig.transport.moneyCalls.isEmpty)

        #expect(try await flow.swipe() == .confirmed)
        #expect(flow.rig.transport.sends.count == 1)
    }

    @Test("Terms that can't be fetched after a fee change never re-arm the swipe")
    func feeChanged_failedRefreshStaysLocked() async throws {
        let dearer = WithdrawFunds.usd(dollars: 20_000_000, feeMicros: 500_000)
        let flow = FlowRig(WithdrawFunds.dollarsOnly, submitted: [dearer])
        try await flow.reachReview()
        flow.fresh = nil

        #expect(try await flow.swipe() == .shook)
        try await WithdrawRig.until { flow.submission.tray != nil }
        #expect(flow.submission.tray == .failure(.rateUnavailable))
        #expect(try !flow.review.canSwipe)
        #expect(try await flow.swipe() == .refused)

        await flow.submission.retry()
        #expect(try !flow.review.canSwipe)

        flow.fresh = dearer
        await flow.submission.retry()
        #expect(flow.submission.tray == nil)
        #expect(try flow.review.canSwipe)
        #expect(try flow.review.receiveText == "$9.50 USDC")
        #expect(flow.rig.transport.moneyCalls.isEmpty)
    }

    @Test("A pool fee one point higher needs a fresh swipe even though the shown amounts don't move")
    func poolFeeChanged_needsFreshSwipe() async throws {
        let shownFunds = WithdrawFunds.mixed
        let dearer = WithdrawEntryFunds(
            currency: .usd,
            rate: .oneToOne,
            dollarsQuarks: 4_000_000,
            sources: [.held(WithdrawFunds.jeffy, WithdrawSource.worth(WithdrawFunds.jeffy, 20_000_000).tokenQuarks, bps: 101)],
            feeMicros: shownFunds.feeMicros,
            fee: shownFunds.fee,
            names: shownFunds.names
        )
        let flow = FlowRig(shownFunds, submitted: [dearer])
        try await flow.reachReview()
        let shown = try (flow.review.receiveText, flow.review.conversionFeesText)
        flow.fresh = dearer
        // The transport's own tests prove a pool fee one point higher is refused this way.
        flow.rig.transport.prepareError = WithdrawTransportError.feeChanged

        #expect(try await flow.swipe() == .shook)
        #expect(flow.submission.showsRetryNotice)
        #expect(flow.submission.tray == nil)
        #expect(try !flow.review.canSwipe)

        try await WithdrawRig.until { flow.model.reviewModel?.canSwipe == true }
        #expect(try flow.review.funds == dearer)
        #expect(try (flow.review.receiveText, flow.review.conversionFeesText) == shown)
        #expect(flow.rig.transport.moneyCalls.isEmpty)
    }

    @Test("A smaller balance names the balance even when the fee rose too")
    func balanceAndFeeChanged_namesBalance() async throws {
        let flow = FlowRig(
            WithdrawFunds.dollarsOnly,
            submitted: [WithdrawFunds.usd(dollars: 5_000_000, feeMicros: 500_000)]
        )
        try await flow.reachReview()
        #expect(try await flow.swipe() == .quiet)
        #expect(flow.submission.tray == .failure(.balanceChanged))
        #expect(!flow.submission.showsRetryNotice)
        #expect(flow.rig.transport.moneyCalls.isEmpty)
    }

    @Test("A smaller balance opens Insufficient Balance; Change Amount keeps the amount over the new balance")
    func balanceChanged_changeAmount() async throws {
        let smaller = WithdrawFunds.usd(dollars: 5_000_000)
        let flow = FlowRig(WithdrawFunds.dollarsOnly, submitted: [smaller])
        try await flow.reachReview()
        #expect(try await flow.swipe() == .quiet)
        #expect(flow.submission.tray == .failure(.balanceChanged))
        #expect(flow.rig.transport.moneyCalls.isEmpty)

        flow.fresh = smaller
        await flow.submission.changeAmount()

        #expect(flow.submission.tray == nil)
        #expect(flow.model.path.isEmpty)
        #expect(flow.model.amountModel.enteredAmount == "10")
        #expect(flow.model.amountModel.funds == smaller)
        #expect(flow.exits == 0)
    }

    @Test("A fee that grew over the amount names both; Cancel returns to Review and Change Amount keeps the address")
    func feeExceedsAmount() async throws {
        let dearer = WithdrawFunds.usd(dollars: 20_000_000, feeMicros: 1_000_000)
        let flow = FlowRig(WithdrawFunds.dollarsOnly, submitted: [dearer])
        try await flow.reachReview("1")
        #expect(try await flow.swipe() == .quiet)
        #expect(flow.submission.tray == .failure(.feeExceedsAmount(onlyDone: false)))
        flow.submission.cancel()
        #expect(flow.model.path == [.address, .review])

        #expect(try await flow.swipe() == .quiet)
        flow.fresh = dearer
        await flow.submission.changeAmount()
        #expect(flow.model.path.isEmpty)
        #expect(flow.model.addressModel?.address == WithdrawFunds.destination.base58)
        #expect(flow.rig.transport.moneyCalls.isEmpty)
    }

    @Test("When the fee covers the whole balance the tray offers only Done")
    func feeExceedsBalance() async throws {
        let short = WithdrawFunds.usd(dollars: 1_000_000, feeMicros: 1_000_000)
        let flow = FlowRig(WithdrawFunds.dollarsOnly, submitted: [short])
        try await flow.reachReview("1")
        #expect(try await flow.swipe() == .quiet)
        #expect(flow.submission.tray == .failure(.feeExceedsAmount(onlyDone: true)))
    }

    @Test("A confirmed failure offers a retry that waits for a new swipe under new ids")
    func couldNotComplete_retry() async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly)
        flow.rig.transport.failWaits = .all
        try await flow.reachReview()
        #expect(try await flow.swipe() == .quiet)
        #expect(flow.submission.tray == .failure(.couldNotComplete))

        flow.rig.transport.failWaits = .none
        await flow.submission.retry()
        #expect(flow.submission.tray == nil)
        #expect(flow.rig.transport.sends.count == 1)

        #expect(try await flow.swipe() == .confirmed)
        #expect(flow.rig.transport.sends.count == 2)
        #expect(Set(flow.rig.transport.sends.map(\.swapID)).count == 2)
    }

    @Test("After a sale the failure says the money is in Dollars; Review Again sells nothing more")
    func partiallyConverted_reviewAgain() async throws {
        let flow = FlowRig(WithdrawFunds.mixed, submitted: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        flow.rig.transport.failWaits = .sends
        try await flow.reachReview()
        #expect(try await flow.swipe() == .quiet)
        #expect(flow.submission.tray == .failure(.partiallyConverted))
        #expect(flow.rig.transport.sells.count == 1)

        flow.rig.transport.failWaits = .none
        flow.fresh = WithdrawFunds.mixedDelivered
        await flow.submission.retry()
        #expect(flow.submission.tray == nil)
        #expect(try flow.review.funds == WithdrawFunds.mixedDelivered)
        #expect(flow.rig.transport.sends.count == 1)

        #expect(try await flow.swipe() == .confirmed)
        #expect(flow.rig.transport.sells.count == 1)
        #expect(flow.rig.transport.sends.count == 2)
    }

    @Test("Only Still Processing closes without a choice", arguments: [
        WithdrawFailureRoute.rateUnavailable, .balanceChanged, .feeExceedsAmount(onlyDone: false),
        .couldNotComplete, .partiallyConverted,
    ])
    func failureTrays_needAChoice(route: WithdrawFailureRoute) {
        let flow = FlowRig(WithdrawFunds.dollarsOnly)
        flow.submission.present(refusal: route)
        flow.submission.trayClosed()
        #expect(flow.submission.tray == .failure(route))
        #expect(flow.exits == 0)
        #expect(!WithdrawSubmissionModel.Tray.failure(route).isDismissable)
        #expect(WithdrawSubmissionModel.Tray.stillProcessing.isDismissable)
    }

    @Test("Each tray carries the frame's words", arguments: [
        (WithdrawSubmissionModel.Tray.stillProcessing, "Still Processing", "This is taking longer than usual. Your withdrawal will show in Recent Activity once it settles."),
        (.failure(.rateUnavailable), "Rate Unavailable", "Couldn't get a fresh rate. Please try again."),
        (.failure(.balanceChanged), "Insufficient Balance", "Your balance changed before this withdrawal could be sent."),
        (.failure(.couldNotComplete), "Couldn’t Complete Withdrawal", "Please try again."),
        (.failure(.partiallyConverted), "Withdrawal Couldn't Be Sent", "Some currencies were converted to Dollars, and your money is safe in Flipcash. Review your updated balance to try again."),
        (.failure(.feeExceedsAmount(onlyDone: false)), "Enter a Larger Amount", "The $1.00 fee covers your entire $0.75 withdrawal. Enter a larger amount to continue."),
    ])
    func trayCopy(tray: WithdrawSubmissionModel.Tray, title: String, message: String) {
        let fee = WithdrawAddressEntryModel.feeTrayMessage(fee: "$1.00", amount: "$0.75")
        #expect(tray.title == title)
        #expect(tray.message(feeMessage: fee) == message)
    }
}

// MARK: - Opening Review -

@MainActor
@Suite("Fresh funds before Review")
struct OpeningReview {

    @Test("Review opens on funds fetched after Next, not on the ones amount entry showed")
    func opensOnFreshFunds() async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly)
        let fresher = WithdrawFunds.usd(dollars: 15_000_000, feeMicros: 500_000)
        flow.fresh = fresher
        try await flow.reachReview()

        #expect(flow.loads == 1)
        #expect(try flow.review.funds == fresher)
        #expect(flow.model.amountModel.funds == fresher)
        #expect(flow.rig.transport.moneyCalls.isEmpty)
    }

    @Test("A failed fetch shows Rate Unavailable over the address, and Try Again opens Review")
    func failedFetch_thenRetry() async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly)
        flow.fresh = nil
        try await flow.reachAddress()
        flow.model.addressModel?.next()
        try await WithdrawRig.until { flow.submission.tray != nil }
        #expect(flow.submission.tray == .failure(.rateUnavailable))
        #expect(flow.model.path == [.address])
        #expect(!flow.model.isOpeningReview)

        flow.fresh = WithdrawFunds.dollarsOnly
        await flow.submission.retry()
        #expect(flow.model.path == [.address, .review])
        #expect(flow.submission.tray == nil)
    }

    @Test("Funds that no longer cover the amount never open Review")
    func shortFunds_stayOnAddress() async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly)
        flow.fresh = WithdrawFunds.usd(dollars: 5_000_000)
        try await flow.reachAddress()
        flow.model.addressModel?.next()
        try await WithdrawRig.until { flow.submission.tray != nil }
        #expect(flow.submission.tray == .failure(.balanceChanged))
        #expect(flow.model.path == [.address])
        #expect(flow.model.reviewModel == nil)
    }

    @Test("While conversions are paused only the Dollars can be spent, and that withdrawal sends")
    func paused_dollarsOnly() async throws {
        let spendable = WithdrawFunds.mixed.spendable(under: .paused)
        #expect(spendable.plan(amountMicros: 10_000_000)?.legs.contains(where: \.conversion) != true)
        #expect(WithdrawFunds.mixed.spendable(under: .available) == WithdrawFunds.mixed)

        let flow = FlowRig(spendable, conversions: .paused)
        flow.model.amountModel.enteredAmount = "10"
        #expect(!flow.model.amountModel.canProceed)

        try await flow.reachReview("3")
        #expect(try flow.review.card == .dollarsOnly)
        #expect(try await flow.swipe() == .confirmed)
        #expect(flow.rig.transport.sells.isEmpty)
        #expect(flow.rig.transport.sends.count == 1)
    }
}
}

// MARK: - Scripted entry -

#if DEBUG
/// The scripted UI test's way into the flow, which nothing but a strict withdrawal scenario opens.
@MainActor
@Suite("Withdraw v2 scripted entry")
struct WithdrawV2ScriptedEntryTests {

    @Test("Every scenario the harness serves whole may open the flow", arguments: ScriptedWithdraw.scenarioIDs)
    func strictScenario_allowed(id: String) {
        #expect(ScriptedWithdraw.isAllowed(scenarioID: id, isArmed: true))
        #expect(!ScriptedWithdraw.isAllowed(scenarioID: id, isArmed: false))
    }

    @Test("Recording, a manual launch, another feature and a restart scenario may not", arguments: [
        nil, "", "request-pay", "withdraw-restart-success", "withdraw-restart-failed",
        "withdraw-restart-success-converted", "withdraw-restart-failed-converted",
    ] as [String?])
    func otherLaunches_refused(id: String?) {
        #expect(!ScriptedWithdraw.isAllowed(scenarioID: id, isArmed: true))
    }

    @Test("This launch, which serves no scenario, neither presents the flow nor reports settled sales")
    func ordinaryLaunch_refused() {
        #expect(!ScriptedWithdraw.isAllowed())
        #expect(ScriptedWithdrawCalls(session: Session.mock) == nil)
        #expect(Session.mock.withdrawConversions == .paused)

        let entry = ScriptedWithdraw()
        entry.present(isSignedIn: true)
        #expect(!entry.isPresented)
    }

    @Test("An allowed launch waits for a signed-in account")
    func signedOut_refused() {
        let entry = ScriptedWithdraw()
        entry.present(isSignedIn: false, isAllowed: true)
        #expect(!entry.isPresented)
        entry.present(isSignedIn: true, isAllowed: true)
        #expect(entry.isPresented)
        entry.dismiss()
        #expect(!entry.isPresented)
    }
}
#endif
