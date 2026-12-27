import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// Only a second swipe on the same review carries a kept withdrawal on. A swipe on any other review waits
/// for its answers, then sells and sends nothing itself.
@MainActor
@Suite("Withdraw v2 same review")
struct WithdrawV2SameReviewTests {

    /// A new review of `amount` over `funds`, whatever figures it shares with another.
    private static func review(_ funds: WithdrawEntryFunds, _ amount: Int64 = 10_000_000) throws -> WithdrawReviewedTerms {
        try #require(funds.reviewedTerms(plan: try WithdrawFunds.plan(funds, amount)))
    }

    /// The kept swap as the server lists it while nothing has funded it, at its exact terms.
    private static func listedUnpaid(_ kept: WithdrawSubmissionStore.Attempt?) throws -> PendingWithdrawSwap {
        let kept = try #require(kept)
        let ids = try #require(kept.send?.ids ?? kept.sells.first?.ids)
        let sale = kept.send == nil ? kept.sells.first?.sale : nil
        return PendingWithdrawSwap(
            swapID: try #require(ids.swap), state: .created, fundingIntentID: ids.fundingIntent,
            fromMint: sale?.source ?? .usdf, toMint: sale == nil ? .usdc : .usdf,
            destinationOwner: sale == nil ? WithdrawFunds.destination : nil,
            amountQuarks: sale?.quarks ?? kept.authorization.netQuarks, feeQuarks: sale == nil ? kept.authorization.feeQuarks : 0
        )
    }

    /// The app opened again after `rig` closed, on the same record and the same server.
    private static func relaunched(_ rig: WithdrawRig, funds: [WithdrawEntryFunds]) -> WithdrawRig {
        rig.coordinator.stop()
        let next = WithdrawRig(funds: funds, sharing: rig)
        next.transport.serverStates = rig.transport.serverStates
        return next
    }

    @Test("A review made before the kept send failed stops, and the next one goes through", arguments: [true, false])
    func otherReview_keptSendFailed_stopsOnce(sells: Bool) async throws {
        let rig = WithdrawRig(funds: sells ? [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered] : [WithdrawFunds.dollarsOnly])
        let again = sells ? try Self.review(WithdrawFunds.mixedDelivered, WithdrawFunds.mixedDeliveredAmount) : try Self.review(WithdrawFunds.dollarsOnly)
        rig.transport.unanswered = [.send]
        rig.transport.sendLands = false
        await rig.submit(terms: try Self.review(sells ? WithdrawFunds.mixed : WithdrawFunds.dollarsOnly))
        #expect(rig.coordinator.state == .stillProcessing)
        let first = try #require(rig.transport.sends.first)
        rig.transport.unanswered = []
        rig.transport.sendLands = true
        rig.transport.serverStates[first.swapID] = .failed
        await rig.submit(terms: again)

        #expect(rig.coordinator.state == .failed(sells ? .balanceChanged : .couldNotComplete))
        #expect(rig.transport.sends.count == 1)
        #expect(rig.transport.sells.count == (sells ? 1 : 0))
        #expect(rig.store.attempt == nil)

        await rig.submit(terms: again)
        #expect(rig.succeeded)
        #expect(rig.transport.sends.count == 2)
        #expect(rig.transport.sends.last?.swapID != first.swapID)
    }

    @Test("A review with the same figures doesn't end in the receipt of a kept send that went out")
    func otherReview_keptSendFinished_sendsNothing() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.waitAnswer = .unknown
        await rig.submit(terms: try Self.review(WithdrawFunds.dollarsOnly))
        #expect(rig.coordinator.state == .stillProcessing)
        rig.transport.waitAnswer = nil
        await rig.submit(terms: try Self.review(WithdrawFunds.dollarsOnly))

        #expect(rig.coordinator.state == .superseded)
        #expect(rig.transport.sends.count == 1)
        #expect(rig.store.attempt == nil)
    }

    @Test("A refused sale the server created is funded by the same review only", arguments: [true, false])
    func createdSale_sameReviewOnly(isSame: Bool) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        let review = try Self.review(WithdrawFunds.mixed)
        rig.transport.startRefusal = ErrorSwap.invalidSwap(reasons: [])
        await rig.submit(terms: review)
        let sale = try #require(rig.transport.sells.first)
        rig.transport.startRefusal = nil
        rig.transport.pending = [try Self.listedUnpaid(rig.store.attempt)]
        await rig.submit(terms: isSame ? review : try Self.review(WithdrawFunds.mixed))
        #expect(rig.transport.sells.count == 1)
        #expect(rig.transport.funded.map(\.swapID) == (isSame ? [sale.swapID] : []))
        #expect(rig.transport.sends.count == (isSame ? 1 : 0))
        #expect(rig.succeeded == isSame)
        #expect((rig.store.attempt == nil) == isSame)
    }

    @Test("A swap registered but never paid blocks until the server cancels it, then Withdraw opens untouched", arguments: [true, false], [true, false])
    func createdSwap_relaunch(isSend: Bool, swipesMeanwhile: Bool) async throws {
        let funds = isSend ? WithdrawFunds.dollarsOnly : WithdrawFunds.mixed
        let closed = WithdrawRig(funds: [funds])
        closed.transport.startHold = .afterCreating
        let run = Task { await closed.submit(terms: try Self.review(funds)) }
        try await WithdrawRig.until { !closed.transport.heldStarts.isEmpty }
        closed.coordinator.stop()
        try await run.value
        let rig = Self.relaunched(closed, funds: [funds, WithdrawFunds.mixedDelivered])
        rig.transport.pending = [try Self.listedUnpaid(rig.store.attempt)]
        let old = try #require(rig.transport.pending.first).swapID
        await rig.coordinator.reconcile()
        #expect(rig.coordinator.blocksRepeat)
        if swipesMeanwhile {
            await rig.submit(terms: try Self.review(funds))
            #expect(rig.coordinator.state == .stillProcessing)
            rig.coordinator.startVisit()
            #expect(rig.coordinator.blocksRepeat)
        }
        #expect(rig.transport.moneyCalls.isEmpty)

        rig.transport.serverStates[old] = .cancelled
        rig.transport.pending = []
        await rig.coordinator.reconcile()
        #expect(!rig.coordinator.blocksRepeat)
        #expect(rig.store.attempt == nil)
        rig.transport.funds = isSend ? [funds] : [funds, WithdrawFunds.mixedDelivered]
        await rig.submit(terms: try Self.review(funds))
        #expect(rig.succeeded)
        #expect(!rig.transport.signed.contains(old))
        #expect(!rig.transport.sells.contains { $0.swapID == old } && !rig.transport.sends.contains { $0.swapID == old })

        closed.transport.heldStarts.forEach { $0.resume() }
        try await WithdrawRig.until { closed.transport.refused == [old] }
        #expect(closed.transport.signed.isEmpty)
    }

    @Test("A sale or send with no answer keeps its ids and blocks after a relaunch", arguments: [true, false])
    func unanswered_relaunch_blocks(isSend: Bool) async throws {
        let funds = isSend ? WithdrawFunds.dollarsOnly : WithdrawFunds.mixed
        let closed = WithdrawRig(funds: [funds])
        closed.transport.waitAnswer = .unknown
        let review = try Self.review(funds)
        await closed.submit(terms: review)
        let kept = try #require(closed.store.attempt)
        let rig = Self.relaunched(closed, funds: [funds])
        rig.transport.waitAnswer = .unknown
        for terms in [review, try Self.review(funds)] {
            await rig.submit(terms: terms)
            #expect(rig.coordinator.state == .stillProcessing)
        }
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.store.attempt == kept)
        #expect(rig.coordinator.blocksRepeat)
    }

    @Test("Once the sales finish and the submit stops before the send, the next review goes through")
    func salesFinished_reviewAgain_goesThrough() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        rig.transport.failProofsAt = [1, 2, 3]
        await rig.submit(terms: try Self.review(WithdrawFunds.mixed))
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.store.attempt == nil)
        #expect(rig.store.sales().count == 1)

        await rig.submit(terms: try Self.review(WithdrawFunds.mixedDelivered, WithdrawFunds.mixedDeliveredAmount))
        #expect(rig.succeeded)
        #expect(rig.transport.sells.count == 1)
        #expect(rig.transport.sends.count == 1)
    }

    /// `isAnswerKept` is whether the app had seen the sale finish before it closed.
    @Test("Closed after the sales and before the send, the review made after Withdraw opens goes through", arguments: [true, false])
    func salesFinished_relaunch_goesThrough(isAnswerKept: Bool) async throws {
        let closed = WithdrawRig(funds: [WithdrawFunds.mixed])
        closed.transport.holdNextWait = true
        let run = Task { await closed.submit(terms: try Self.review(WithdrawFunds.mixed)) }
        try await WithdrawRig.until { closed.transport.heldWait != nil }
        if isAnswerKept {
            closed.transport.holdRefresh = true
            closed.transport.heldWait?.resume()
            try await WithdrawRig.until { closed.transport.heldRefresh != nil }
        }
        let rig = Self.relaunched(closed, funds: [WithdrawFunds.mixedDelivered])
        try await run.value
        (isAnswerKept ? closed.transport.heldRefresh : closed.transport.heldWait)?.resume()
        let sale = try #require(closed.transport.sells.first)
        #expect(rig.store.attempt?.sells.first?.completed == isAnswerKept)
        rig.transport.serverStates[sale.swapID] = .finalized
        await rig.coordinator.reconcile()
        #expect(!rig.coordinator.blocksRepeat)
        #expect(rig.store.attempt == nil)
        #expect(rig.store.sales().count == 1)

        await rig.submit(terms: try Self.review(WithdrawFunds.mixedDelivered, WithdrawFunds.mixedDeliveredAmount))
        #expect(rig.succeeded)
        #expect(rig.transport.sells.isEmpty)
        #expect(rig.transport.sends.count == 1)
    }
}
