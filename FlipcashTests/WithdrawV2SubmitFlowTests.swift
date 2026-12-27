//
//  WithdrawV2SubmitFlowTests.swift
//  FlipcashTests
//

import Foundation
import SwiftUI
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
    /// Whether the next fetches wait for ``releaseLoads()``.
    var holdsLoads = false
    private(set) var heldLoads: [CheckedContinuation<Void, Never>] = []
    /// How many refreshes after a changed fee have ended, including those that had nothing to load.
    private(set) var termsRefreshes = 0
    private(set) var exits = 0

    /// - Parameters:
    ///   - shown: The funds the flow opens on.
    ///   - submitted: The funds each of the submission's own refreshes answers, in order.
    ///   - other: The rig of an earlier visit by the same account, whose kept attempt this one opens over.
    init(
        _ shown: WithdrawEntryFunds,
        submitted: [WithdrawEntryFunds]? = nil,
        sharing other: WithdrawRig? = nil,
        callTimeout: Duration = .milliseconds(150),
        conversions: WithdrawConversions = .available
    ) {
        rig = WithdrawRig(funds: submitted ?? [shown], sharing: other, callTimeout: callTimeout)
        rig.transport.conversions = conversions
        submission = WithdrawSubmissionModel(coordinator: rig.coordinator)
        fresh = shown
        model = WithdrawV2FlowModel(
            funds: shown,
            checker: { _ in .valid },
            refresh: WithdrawQuoteRefresh(interval: .seconds(15)) { [weak self] in
                guard let self else { throw LoadFailed() }
                self.loads += 1
                if self.holdsLoads { await withCheckedContinuation { self.heldLoads.append($0) } }
                guard let fresh = self.fresh else { throw LoadFailed() }
                return fresh
            },
            submission: submission,
            onExit: { [weak self] in self?.exits += 1 }
        )
        let refreshTerms = submission.onRefreshTerms
        submission.onRefreshTerms = { [weak self] in
            let refusal = await refreshTerms()
            self?.termsRefreshes += 1
            return refusal
        }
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

    /// One turn of Review's periodic refresh, behind the same check the screen makes.
    func tick() async throws {
        guard !submission.holdsRefresh else { return }
        try await refresh()
    }

    /// A refresh of Review that is already past the screen's check.
    func refresh() async throws {
        let refresh = try #require(model.refresh)
        try await review.refresh(load: refresh.load)
    }

    func releaseLoads() {
        holdsLoads = false
        heldLoads.forEach { $0.resume() }
        heldLoads = []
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

    @Test("A change to the address field leaves the wallet confirmed on Review intact")
    func paysReviewedWallet() async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly)
        try await flow.reachReview()
        let address = try #require(flow.model.addressModel)
        address.edit("")
        #expect(try await flow.swipe() == .confirmed)
        #expect(flow.rig.transport.sends.map(\.destination) == [WithdrawFunds.destination])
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

    @Test("A StartSwap that never got there replaces the Still Processing tray with its failure and no tap", arguments: [false, true])
    func thirtySeconds_thenLostStart(afterSale: Bool) async throws {
        let shown = afterSale ? WithdrawFunds.mixed : WithdrawFunds.dollarsOnly
        let flow = FlowRig(shown, submitted: afterSale ? [shown, WithdrawFunds.mixedDelivered] : [shown], callTimeout: .milliseconds(500))
        if afterSale { flow.rig.transport.holdNextWait = true } else { flow.rig.transport.startHold = .beforeArriving }
        try await flow.reachReview()
        let swipe = try await flow.startSwipe { afterSale ? flow.rig.transport.heldWait != nil : !flow.rig.transport.heldStarts.isEmpty }
        if afterSale {
            flow.rig.transport.startHold = .beforeArriving
            flow.rig.transport.heldWait?.resume()
            try await WithdrawRig.until { !flow.rig.transport.heldStarts.isEmpty }
        }
        flow.passThirtySeconds()
        #expect(await swipe.value == .quiet)
        #expect(flow.submission.tray == .stillProcessing)

        try await WithdrawRig.until { flow.submission.tray != .stillProcessing }

        #expect(flow.submission.tray == .failure(afterSale ? .partiallyConverted : .couldNotComplete))
        #expect(flow.model.path == [.address, .review])
        #expect(flow.submission.receipt == nil)
        #expect(flow.rig.transport.sends.count == 1)

        // The first swipe's task ends a step after its tray opens.
        try await WithdrawRig.until { !flow.rig.store.isBusy }
        try await Task.sleep(for: .milliseconds(20))
        // Try Again goes back to Review, and only a new swipe sends.
        flow.rig.transport.startHold = nil
        if afterSale { flow.fresh = WithdrawFunds.mixedDelivered }
        await flow.submission.retry()
        #expect(flow.submission.tray == nil)
        #expect(flow.rig.transport.sends.count == 1)
        #expect(try await flow.swipe() == .confirmed)
        // The $9.94 left is $0.06 short of the $10.00 reviewed, so the new swipe sells that much more.
        #expect(flow.rig.transport.sells.count == (afterSale ? 2 : 0))
        #expect(Set(flow.rig.transport.sends.map(\.swapID)).count == 2)
        flow.rig.transport.heldStarts.first?.resume()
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

    @Test("Leaving while Check Status still reads goes to Money, and its late answer shows and sends nothing", arguments: [true, false], [SwapState.finalized, .failed, .submitting])
    func leavingDuringCheckStatus(byDone: Bool, answer: SwapState) async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly, callTimeout: .seconds(5))
        flow.rig.transport.waitAnswer = .unknown
        try await flow.reachReview()
        #expect(try await flow.swipe() == .quiet)
        #expect(flow.submission.tray == .stillProcessing)

        flow.rig.transport.serverStates[try flow.sentSwap] = answer
        flow.rig.transport.holdNextState = true
        let status = Task { await flow.submission.checkStatus() }
        try await WithdrawRig.until { flow.rig.transport.heldState != nil }
        if byDone { flow.submission.done() } else { flow.submission.trayClosed() }

        #expect(flow.exits == 1)
        #expect(flow.submission.tray == nil)
        #expect(flow.rig.coordinator.blocksRepeat)

        flow.rig.transport.heldState?.resume()
        await status.value

        #expect(flow.exits == 1)
        #expect(flow.submission.receipt == nil)
        #expect(flow.submission.tray == nil)
        #expect(flow.model.path.last != .receipt)
        #expect(flow.rig.coordinator.blocksRepeat == (answer == .submitting))
        #expect(flow.rig.transport.moneyCalls == ["send"])
    }

    @Test("The same withdrawal made twice on purpose is two sends, each with its own ids and receipt")
    func identicalWithdrawal_afterSettlement_sendsAgain() async throws {
        let first = FlowRig(WithdrawFunds.dollarsOnly, callTimeout: .seconds(5))
        try await first.reachReview()
        #expect(try await first.swipe() == .confirmed)
        first.submission.finishConfirmation()
        let firstReceipt = try #require(first.submission.receipt)
        #expect(first.rig.store.attempt == nil)
        first.submission.done()
        #expect(first.exits == 1)

        let second = FlowRig(WithdrawFunds.dollarsOnly, sharing: first.rig, callTimeout: .seconds(5))
        #expect(second.submission.receipt == nil)
        try await second.reachReview()
        #expect(second.submission.receipt == nil)
        #expect(second.rig.transport.events.isEmpty, "Only a swipe may start the second one")

        #expect(try await second.swipe() == .confirmed)
        second.submission.finishConfirmation()
        let secondReceipt = try #require(second.submission.receipt)
        #expect(second.model.path.last == .receipt)
        #expect(secondReceipt == firstReceipt, "The same terms read the same")

        let a = try #require(first.rig.transport.sends.first)
        let b = try #require(second.rig.transport.sends.first)
        #expect(first.rig.transport.sends.count == 1)
        #expect(second.rig.transport.sends.count == 1)
        #expect(a.amountMicros == b.amountMicros)
        #expect(a.swapID != b.swapID)
        #expect(a.fundingIntentID != b.fundingIntentID)
        #expect(first.rig.transport.tracked.map(\.successful) == [true])
        #expect(second.rig.transport.tracked.map(\.successful) == [true])
    }

    @Test("Withdrawing again from Money after leaving a send pending never sends it twice", arguments: [
        (SwapState.submitting, WithdrawSubmissionModel.Tray?.some(.stillProcessing)),
        (.finalized, nil),
    ])
    func reopenedAfterLeaving_sendsNothingNew(state: SwapState, tray: WithdrawSubmissionModel.Tray?) async throws {
        let left = FlowRig(WithdrawFunds.dollarsOnly)
        left.rig.transport.sendLands = false
        left.rig.transport.unanswered = [.send]
        try await left.reachReview()
        #expect(try await left.swipe() == .quiet)
        left.submission.done()
        #expect(left.exits == 1)
        let swap = try left.sentSwap

        let reopened = FlowRig(WithdrawFunds.dollarsOnly, sharing: left.rig)
        #expect(reopened.model.path.isEmpty)
        reopened.rig.transport.serverStates[swap] = state
        reopened.rig.transport.waitAnswer = state == .finalized ? nil : .unknown
        try await reopened.reachReview()
        // One that landed meanwhile closes the flow. Its receipt is not this swipe's to show.
        #expect(try await reopened.swipe() == .quiet)
        #expect(reopened.submission.receipt == nil)
        #expect(reopened.exits == (state == .finalized ? 1 : 0))

        #expect(reopened.submission.tray == tray)
        #expect(reopened.rig.store.attempt?.send?.ids.swap == (state == .finalized ? nil : swap))
        #expect(reopened.rig.transport.sends.isEmpty)
        #expect(reopened.rig.transport.sells.isEmpty)
        #expect(left.rig.transport.sends.count == 1)
    }

    @Test("Withdrawing again from Money after leaving a sale pending never sells or sends")
    func reopenedAfterLeavingSale_sellsNothingNew() async throws {
        let left = FlowRig(WithdrawFunds.mixed, submitted: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        left.rig.transport.waitAnswer = .unknown
        try await left.reachReview()
        #expect(try await left.swipe() == .quiet)
        left.submission.done()
        #expect(left.exits == 1)
        #expect(left.rig.transport.sells.count == 1)

        let reopened = FlowRig(WithdrawFunds.mixed, sharing: left.rig)
        reopened.rig.transport.waitAnswer = .unknown
        try await reopened.reachReview()
        #expect(try await reopened.swipe() == .quiet)

        #expect(reopened.submission.tray == .stillProcessing)
        #expect(reopened.rig.transport.sells.isEmpty)
        #expect(reopened.rig.transport.sends.isEmpty)
        #expect(left.rig.transport.sends.isEmpty)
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

    /// Why the pending-withdrawal check refuses the swipe.
    enum PendingBlock: CaseIterable {
        /// Another withdrawal to the same wallet is listed.
        case listed
        /// An entry of the list can't be read.
        case unreadable

        @MainActor
        func apply(to transport: FakeWithdrawTransport) {
            switch self {
            case .listed:
                transport.pending = [PendingWithdrawSwap(
                    swapID: .generate(),
                    state: .created,
                    fundingIntentID: .generate()!,
                    fromMint: .usdf,
                    toMint: .usdc,
                    destinationOwner: WithdrawFunds.destination,
                    amountQuarks: 4_750_000,
                    feeQuarks: 250_000
                )]
            case .unreadable:
                transport.pendingUnreadable = true
            }
        }
    }

    @Test("A pending withdrawal, listed or unreadable, shows the Another Transaction Is Pending dialog and moves nothing", arguments: PendingBlock.allCases)
    func pendingBlock_showsDialog(block: PendingBlock) async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly)
        try await flow.reachReview()
        block.apply(to: flow.rig.transport)

        #expect(try await flow.swipe() == .quiet)

        let dialog = try #require(flow.submission.dialogItem)
        #expect(dialog.title == "Another Transaction Is Pending")
        #expect(dialog.subtitle == "A pending transaction has to finish before you can make this withdrawal. Try again later.")
        #expect(dialog.actions.map(\.title) == ["OK"])
        #expect(!flow.submission.showsRetryNotice)
        #expect(flow.submission.tray == nil)
        #expect(!flow.submission.isBusy)
        #expect(flow.rig.transport.moneyCalls.isEmpty)
        #expect(flow.rig.store.attempt == nil)
    }

    @Test("OK closes the dialog and submits nothing; a new swipe is what sends", arguments: PendingBlock.allCases)
    func pendingBlock_okDoesNotResubmit(block: PendingBlock) async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly)
        try await flow.reachReview()
        block.apply(to: flow.rig.transport)
        #expect(try await flow.swipe() == .quiet)
        let eventsBefore = flow.rig.transport.events
        let item = try #require(flow.submission.dialogItem)

        item.actions[0].action()
        flow.submission.dialogItem = nil
        for _ in 0..<20 { await Task.yield() }

        #expect(flow.rig.transport.events == eventsBefore)
        #expect(flow.rig.transport.moneyCalls.isEmpty)
        #expect(flow.submission.dialogItem == nil)
        #expect(!flow.submission.isBusy)

        flow.rig.transport.pending = []
        flow.rig.transport.pendingUnreadable = false
        #expect(try await flow.swipe() == .confirmed)
        #expect(flow.rig.transport.sends.count == 1)
        #expect(flow.submission.dialogItem == nil)
    }

    @Test("A pending list that fails or times out keeps the swipe-again notice, with no dialog")
    func pendingListFailure_keepsRetryNotice() async throws {
        let flow = FlowRig(WithdrawFunds.dollarsOnly)
        try await flow.reachReview()
        flow.rig.transport.pendingError = URLError(.notConnectedToInternet)

        #expect(try await flow.swipe() == .shook)
        #expect(flow.submission.showsRetryNotice)
        #expect(flow.submission.dialogItem == nil)
        #expect(flow.rig.transport.moneyCalls.isEmpty)

        flow.rig.transport.pendingError = nil
        flow.rig.transport.holdPending = true
        #expect(try await flow.swipe() == .shook)
        #expect(flow.submission.showsRetryNotice)
        #expect(flow.submission.dialogItem == nil)
        flow.rig.transport.heldPending?.resume()
        #expect(flow.rig.transport.moneyCalls.isEmpty)
    }

    @Test("After a sale finished, a pending withdrawal still ends in 4.3d and not in the dialog", arguments: PendingBlock.allCases)
    func pendingBlock_afterSale_isPartiallyConverted(block: PendingBlock) async throws {
        let flow = FlowRig(WithdrawFunds.mixed, submitted: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        try await flow.reachReview()
        flow.rig.transport.pendingSequence = [[], []]
        block.apply(to: flow.rig.transport)

        #expect(try await flow.swipe() == .quiet)

        #expect(flow.submission.tray == .failure(.partiallyConverted))
        #expect(flow.submission.dialogItem == nil)
        #expect(flow.rig.transport.moneyCalls == ["sell jeffy"])
        #expect(flow.rig.transport.sends.isEmpty)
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

    /// ``WithdrawFunds/mixed`` once its flat fee rose from $0.25 to $0.50, so the $9.94 sent lands as $9.44 where it landed as $9.69.
    private static let mixedDearer = WithdrawFunds.usd(
        dollars: 4_000_000,
        others: [(WithdrawFunds.jeffy, 20_000_000)],
        feeMicros: 500_000
    )

    /// Where another refresh of Review meets the one that follows a changed fee.
    enum Overlap: CaseIterable {
        case none
        /// The periodic refresh comes due while 3.6's shake plays.
        case tickDuringShake
        /// The periodic refresh comes due while the fresh terms load.
        case tickWhileLoading
        /// Another refresh lands before the shake ends.
        case landsDuringShake
        /// Another refresh is still loading when the shake ends.
        case loadingAfterShake
    }

    /// Swipes into a changed fee and lets the refresh that follows end, with `overlap` on the way.
    private static func swipeIntoChangedFee(_ flow: FlowRig, _ overlap: Overlap) async throws {
        #expect(try await flow.swipe() == .shook)
        #expect(flow.termsRefreshes == 0)
        switch overlap {
        case .none:
            break
        case .tickDuringShake:
            try await flow.tick()
        case .tickWhileLoading:
            flow.holdsLoads = true
            try await WithdrawRig.until { flow.heldLoads.count == 1 }
            try await flow.tick()
            #expect(flow.loads == 2)
            flow.releaseLoads()
        case .landsDuringShake:
            try await flow.refresh()
        case .loadingAfterShake:
            flow.holdsLoads = true
            let other = Task { try await flow.refresh() }
            try await WithdrawRig.until { flow.heldLoads.count == 2 }
            flow.releaseLoads()
            try await other.value
        }
        try await WithdrawRig.until { flow.termsRefreshes == 1 }
    }

    @Test("A dearer fee on a mixed withdrawal waits for Accept and a fresh swipe, whatever other refresh runs", arguments: Overlap.allCases)
    func feeChanged_mixedKeepsAccept(overlap: Overlap) async throws {
        let flow = FlowRig(WithdrawFunds.mixed, submitted: [Self.mixedDearer])
        try await flow.reachReview()
        // $10.00 over $4.00 of Dollars sells $6.00 of Jeffy, which delivers $5.94: $9.94 is sent, and $9.69 lands.
        #expect(try flow.review.receiveText == "$9.69 USDC")
        flow.fresh = Self.mixedDearer

        try await Self.swipeIntoChangedFee(flow, overlap)

        let review = try flow.review
        #expect(review.phase == .dropped(previousMicros: 9_690_000, newMicros: 9_440_000))
        #expect(review.requiresAccept)
        #expect(!review.canSwipe)
        #expect(flow.submission.showsRetryNotice)
        #expect(flow.submission.tray == nil)
        #expect(try await flow.swipe() == .refused)

        let staleArm = review.swipeArm
        review.acceptNewAmount()
        #expect(review.canSwipe)
        #expect(await FlowRig.outcome(of: review, arm: staleArm) == .refused)
        #expect(flow.rig.transport.moneyCalls.isEmpty)
    }

    @Test("A dearer fee on Dollars only shows no pill and no Accept, whatever other refresh runs", arguments: Overlap.allCases)
    func feeChanged_dollarsOnlyNeverAccepts(overlap: Overlap) async throws {
        let dearer = WithdrawFunds.usd(dollars: 20_000_000, feeMicros: 500_000)
        let flow = FlowRig(WithdrawFunds.dollarsOnly, submitted: [dearer])
        try await flow.reachReview()
        flow.fresh = dearer

        try await Self.swipeIntoChangedFee(flow, overlap)

        let review = try flow.review
        #expect(review.phase == .ready)
        #expect(review.pill == nil)
        #expect(!review.requiresAccept)
        #expect(review.receiveText == "$9.50 USDC")
        #expect(review.canSwipe)
        #expect(flow.submission.showsRetryNotice)
        #expect(flow.rig.transport.moneyCalls.isEmpty)
    }

    @Test(
        "Failed terms stay locked after Cancel, and the next refresh still compares with the amount swiped",
        arguments: [Overlap.none, .tickDuringShake, .tickWhileLoading, .loadingAfterShake]
    )
    func feeChanged_failedRefreshKeepsBaseline(overlap: Overlap) async throws {
        let flow = FlowRig(WithdrawFunds.mixed, submitted: [Self.mixedDearer])
        try await flow.reachReview()
        flow.fresh = nil

        try await Self.swipeIntoChangedFee(flow, overlap)

        #expect(flow.submission.tray == .failure(.rateUnavailable))
        flow.submission.cancel()
        #expect(try !flow.review.canSwipe)
        #expect(try await flow.swipe() == .refused)

        flow.fresh = Self.mixedDearer
        try await flow.tick()
        #expect(try flow.review.phase == .dropped(previousMicros: 9_690_000, newMicros: 9_440_000))
        #expect(try !flow.review.canSwipe)
        #expect(flow.rig.transport.moneyCalls.isEmpty)
    }

    @Test("Leaving Review during the shake loads nothing, and a Review opened since keeps its own terms", arguments: [false, true])
    func feeChanged_leftDuringShake(reopens: Bool) async throws {
        let flow = FlowRig(WithdrawFunds.mixed, submitted: [Self.mixedDearer])
        try await flow.reachReview()
        flow.fresh = Self.mixedDearer
        let left = try flow.review
        #expect(try await flow.swipe() == .shook)

        flow.model.path.removeLast()
        if reopens {
            flow.model.addressModel?.next()
            try await WithdrawRig.until { flow.model.path.last == .review }
        }
        let shown = try flow.review
        let (loads, arm) = (flow.loads, shown.swipeArm)
        try await WithdrawRig.until { flow.termsRefreshes == 1 }

        #expect(!left.canSwipe)
        #expect((shown !== left) == reopens)
        #expect(shown.canSwipe == reopens)
        #expect(shown.swipeArm == arm)
        #expect(flow.loads == loads)
        #expect(flow.submission.tray == nil)
        #expect(flow.rig.transport.moneyCalls.isEmpty)
    }

    @Test("Leaving Review while the fresh terms load shows no tray when they fail and leaves the swipe locked")
    func feeChanged_leftWhileLoading() async throws {
        let flow = FlowRig(WithdrawFunds.mixed, submitted: [Self.mixedDearer])
        try await flow.reachReview()
        flow.fresh = nil
        flow.holdsLoads = true
        #expect(try await flow.swipe() == .shook)
        try await WithdrawRig.until { flow.heldLoads.count == 1 }

        flow.model.path.removeLast()
        flow.releaseLoads()
        try await WithdrawRig.until { flow.termsRefreshes == 1 }

        #expect(flow.submission.tray == nil)
        #expect(try !flow.review.canSwipe)
        #expect(flow.model.path == [.address])
        #expect(flow.rig.transport.moneyCalls.isEmpty)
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

    /// `funds` with the same holdings on a curve whose supply is `supplyQuarks`, so a sale of the same
    /// worth takes other token quantities while every balance reads as before.
    private static func repriced(_ funds: WithdrawEntryFunds, supplyQuarks: UInt64) -> WithdrawEntryFunds {
        WithdrawEntryFunds(
            currency: .usd,
            rate: .oneToOne,
            dollarsQuarks: funds.holdings[WithdrawEntryFunds.dollarsID] ?? 0,
            sources: funds.holdings.filter { $0.key != WithdrawEntryFunds.dollarsID }.map {
                WithdrawSource(id: $0.key, tokenQuarks: $0.value, supplyQuarks: supplyQuarks, sellFeeBps: 100)
            },
            feeMicros: funds.feeMicros,
            fee: funds.fee,
            names: funds.names
        )
    }

    /// B7 asks for fresh terms before any sale: the old quantities can't be swiped again, and the next
    /// swipe sells what the fresh terms plan.
    @Test(
        "A swipe stopped for fresh terms before any sale stays locked, then sells the re-planned quantities",
        arguments: [
            WithdrawFunds.mixed,
            WithdrawFunds.usd(dollars: 0, others: [(WithdrawFunds.jeffy, 20_000_000)]),
        ]
    )
    func askedForFreshTerms_sellsTheReplannedQuantities(shown: WithdrawEntryFunds) async throws {
        let fresh = Self.repriced(shown, supplyQuarks: WithdrawSource.testSupply - 5_000 * 10_000_000_000)
        let old = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: shown).tokenQuarks
        let replanned = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: fresh).tokenQuarks
        try #require(replanned != old)
        let flow = FlowRig(shown, submitted: [shown, shown, WithdrawFunds.settled(fresh)])
        try await flow.reachReview()
        flow.fresh = fresh
        flow.rig.transport.prepareError = WithdrawTransportError.feeChanged

        #expect(try await flow.swipe() == .shook)
        #expect(try !flow.review.canSwipe)
        // The quantities that were approved can't be swiped again.
        #expect(try await flow.swipe() == .refused)
        #expect(flow.rig.transport.moneyCalls.isEmpty)

        try await WithdrawRig.until { flow.model.reviewModel?.canSwipe == true }
        flow.rig.transport.prepareError = nil
        #expect(try await flow.swipe() == .confirmed)
        try await WithdrawRig.until { flow.rig.transport.sends.count == 1 }
        #expect(flow.rig.transport.sells.map(\.quarks) == [replanned])
    }

    @Test("A swipe stopped for fresh terms whose read fails stays locked and says the rate is unavailable")
    func askedForFreshTerms_failedReadStaysLocked() async throws {
        let flow = FlowRig(WithdrawFunds.mixed, submitted: [Self.mixedDearer])
        try await flow.reachReview()
        flow.fresh = nil
        flow.rig.transport.prepareError = WithdrawTransportError.feeChanged

        try await Self.swipeIntoChangedFee(flow, .none)

        #expect(flow.submission.tray == .failure(.rateUnavailable))
        flow.submission.cancel()
        #expect(try !flow.review.canSwipe)
        #expect(try await flow.swipe() == .refused)
        #expect(flow.rig.transport.moneyCalls.isEmpty)
    }

    @Test("A balance that fell from $10 to $5 names the balance, even while the fee rose from $0.25 to $0.50")
    func balanceAndFeeChanged_namesBalance() async throws {
        let flow = FlowRig(
            WithdrawFunds.usd(dollars: 10_000_000),
            submitted: [WithdrawFunds.usd(dollars: 5_000_000, feeMicros: 500_000)]
        )
        try await flow.reachReview()
        #expect(try flow.review.receiveText == "$9.75 USDC")
        #expect(try await flow.swipe() == .quiet)

        let tray = try #require(flow.submission.tray)
        #expect(tray == .failure(.balanceChanged))
        #expect(tray.title == "Insufficient Balance")
        #expect(tray.message(feeMessage: flow.model.feeMessage(refusedFee:)) == "Your balance changed before this withdrawal could be sent.")
        #expect(!flow.submission.showsRetryNotice)
        #expect(flow.termsRefreshes == 0)
        #expect(flow.rig.transport.moneyCalls.isEmpty)
        #expect(flow.rig.store.attempt == nil)
    }

    @Test("A $10 balance that still covers $10 takes the same fee rise as a changed fee, not a low balance")
    func feeRose_wholeBalance_staysOnReview() async throws {
        let dearer = WithdrawFunds.usd(dollars: 10_000_000, feeMicros: 500_000)
        let flow = FlowRig(WithdrawFunds.usd(dollars: 10_000_000), submitted: [dearer])
        try await flow.reachReview()
        flow.fresh = dearer
        #expect(try await flow.swipe() == .shook)

        #expect(flow.submission.tray == nil)
        #expect(flow.submission.showsRetryNotice)
        try await WithdrawRig.until { flow.model.reviewModel?.canSwipe == true }
        #expect(try flow.review.receiveText == "$9.50 USDC")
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
        let tray = try #require(flow.submission.tray)
        #expect(tray == .failure(.feeExceedsAmount(onlyDone: false, feeText: "$1.00")))
        #expect(tray.title == "Enter a Larger Amount")
        #expect(tray.message(feeMessage: flow.model.feeMessage(refusedFee:)) == "The $1.00 fee covers your entire $1.00 withdrawal. Enter a larger amount to continue.")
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
        let tray = try #require(flow.submission.tray)
        #expect(tray == .failure(.feeExceedsAmount(onlyDone: true, feeText: "$1.00")))
        #expect(tray.message(feeMessage: flow.model.feeMessage(refusedFee:)) == "The $1.00 fee covers your entire $1.00 withdrawal. Enter a larger amount to continue.")
    }

    @Test("A fee that outgrows the amount while Review loads it again is the one the tray names")
    func feeExceedsAmount_onRetry() async throws {
        let dearer = WithdrawFunds.usd(dollars: 20_000_000, feeMicros: 1_000_000)
        let flow = FlowRig(WithdrawFunds.dollarsOnly)
        flow.rig.transport.failWaits = .all
        try await flow.reachReview("1")
        #expect(try await flow.swipe() == .quiet)
        #expect(flow.submission.tray == .failure(.couldNotComplete))

        flow.fresh = dearer
        await flow.submission.retry()

        let tray = try #require(flow.submission.tray)
        #expect(tray.title == "Enter a Larger Amount")
        #expect(tray.message(feeMessage: flow.model.feeMessage(refusedFee:)) == "The $1.00 fee covers your entire $1.00 withdrawal. Enter a larger amount to continue.")
        #expect(flow.rig.transport.sends.count == 1)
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

        // The Review is still for $10.00, and the $9.94 shown is $0.06 short of it, so this swipe sells that
        // much more Jeffy.
        #expect(try await flow.swipe() == .confirmed)
        #expect(flow.rig.transport.sells.count == 2)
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

    @Test("The 4.3 failures are red; Still Processing and the fee tray aren't", arguments: [
        (WithdrawSubmissionModel.Tray.stillProcessing, TrayStyle.standard),
        (.failure(.feeExceedsAmount(onlyDone: false)), .standard),
        (.failure(.feeExceedsAmount(onlyDone: true)), .standard),
        (.failure(.rateUnavailable), .error),
        (.failure(.balanceChanged), .error),
        (.failure(.couldNotComplete), .error),
        (.failure(.partiallyConverted), .error),
    ])
    func trayStyle(tray: WithdrawSubmissionModel.Tray, style: TrayStyle) {
        #expect(tray.style == style)
    }

    @Test("Only Still Processing shows its X beside a secondary action", arguments: [
        (WithdrawSubmissionModel.Tray.stillProcessing, true),
        (.failure(.feeExceedsAmount(onlyDone: false)), false),
        (.failure(.rateUnavailable), false),
        (.failure(.balanceChanged), false),
        (.failure(.couldNotComplete), false),
        (.failure(.partiallyConverted), false),
    ])
    func trayCloseButton(tray: WithdrawSubmissionModel.Tray, isVisible: Bool) {
        let option: any TrayCloseButtonOption = tray
        #expect(TrayStack<Int, EmptyView>.showsCloseButton(
            canGoBack: false,
            isDismissable: tray.isDismissable,
            actions: [TrayAction("Done", role: .secondary) {}, TrayAction("Next") {}],
            alongsideSecondary: option.showsCloseButton
        ) == isVisible)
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
        #expect(tray.message(feeMessage: { _ in fee }) == message)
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
/// The scripted server's say over settled sales, which only a strict withdrawal scenario has.
@MainActor
@Suite("Withdraw v2 scripted entry")
struct WithdrawV2ScriptedEntryTests {

    @Test("Every scenario the harness serves whole is allowed", arguments: ScriptedWithdraw.scenarioIDs)
    func strictScenario_allowed(id: String) {
        #expect(ScriptedWithdraw.isAllowed(scenarioID: id, isArmed: true))
        #expect(!ScriptedWithdraw.isAllowed(scenarioID: id, isArmed: false))
    }

    @Test("Recording, a manual launch, another feature and a restart scenario are not", arguments: [
        nil, "", "request-pay", "withdraw-restart-success", "withdraw-restart-failed",
        "withdraw-restart-success-converted", "withdraw-restart-failed-converted",
    ] as [String?])
    func otherLaunches_refused(id: String?) {
        #expect(!ScriptedWithdraw.isAllowed(scenarioID: id, isArmed: true))
    }

    @Test("This launch, which serves no scenario, reports no settled sales")
    func ordinaryLaunch_refused() {
        #expect(!ScriptedWithdraw.isAllowed())
        #expect(ScriptedWithdrawCalls(session: Session.mock) == nil)
        #expect(Session.mock.withdrawConversions == .available)
    }
}
#endif
