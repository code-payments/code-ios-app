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

    /// - Parameters:
    ///   - shown: The funds the flow opens on.
    ///   - submitted: The funds each of the submission's own refreshes answers, in order.
    init(
        _ shown: WithdrawEntryFunds,
        submitted: [WithdrawEntryFunds]? = nil,
        callTimeout: Duration = .milliseconds(150)
    ) {
        rig = WithdrawRig(funds: submitted ?? [shown], callTimeout: callTimeout)
        submission = WithdrawSubmissionModel(coordinator: rig.coordinator)
        fresh = shown
        model = WithdrawV2FlowModel(
            funds: shown,
            checker: { _ in .valid },
            refresh: WithdrawQuoteRefresh(interval: .seconds(15)) { [weak self] in
                guard let self else { throw LoadFailed() }
                guard let fresh = self.fresh else { throw LoadFailed() }
                return fresh
            },
            submission: submission,
            onExit: {}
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
}

@MainActor
@Suite("Withdraw v2 submit flow")
struct WithdrawV2SubmitFlowTests {}

// MARK: - D2 · Swipe, wait, receipt -

extension WithdrawV2SubmitFlowTests {

@MainActor
@Suite("D2 · Swipe, wait and receipt")
struct Outcome {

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
}

// MARK: - D3 · Failures -

@MainActor
@Suite("D3 · Failures")
struct Failures {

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
}
}
