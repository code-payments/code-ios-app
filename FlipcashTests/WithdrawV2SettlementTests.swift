//
//  WithdrawV2SettlementTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("Withdraw v2 settlement")
struct WithdrawV2SettlementTests {

    /// The same account after a restart, over the same server.
    private func relaunched(_ rig: WithdrawRig, funds: [WithdrawEntryFunds]) -> WithdrawRig {
        let next = WithdrawRig(funds: funds, sharing: rig)
        next.transport.serverStates = rig.transport.serverStates
        next.transport.pending = rig.transport.pending
        return next
    }

    /// Keeps `mixed`'s withdrawal with its one sale made, in `state` on the server.
    private func keepSale(in rig: WithdrawRig, state: SwapState, mayLand: Bool = true) throws -> SwapId {
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        let swapID = try #require(ids.swap)
        let sale = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: WithdrawFunds.mixed)
        var kept = try WithdrawFunds.kept(WithdrawFunds.mixed, startedAt: rig.wall.date)
        kept.sells = [.init(source: sale.source, quarks: sale.tokenQuarks, netQuarks: sale.deliveredQuarks, ids: ids, mayLand: mayLand)]
        kept.keepReviewedFees()
        #expect(rig.store.begin(kept, replacing: nil))
        rig.transport.serverStates[swapID] = state
        rig.transport.pending = [PendingWithdrawSwap(
            swapID: swapID,
            state: state,
            fundingIntentID: ids.fundingIntent,
            fromMint: try PublicKey(base58: WithdrawFunds.jeffy),
            toMint: .usdf,
            destinationOwner: nil,
            amountQuarks: sale.tokenQuarks,
            feeQuarks: 0
        )]
        return swapID
    }

    // MARK: Conversions paused

    @Test("While conversions are paused a mixed withdrawal moves nothing and keeps nothing, however often it is retried")
    func paused_mixed_movesNothing() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        rig.transport.conversions = .paused
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.mixed)

        for _ in 1...3 {
            await rig.submit(reviewed)
            #expect(rig.coordinator.state == .failed(.couldNotComplete))
            #expect(rig.store.attempt == nil)
        }
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    @Test("While conversions are paused Dollars are sent, and a created Dollars send is funded")
    func paused_dollars_moves() async throws {
        let fresh = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        fresh.transport.conversions = .paused
        await fresh.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))
        #expect(fresh.transport.moneyCalls == ["send"])
        #expect(fresh.succeeded)

        let created = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        created.transport.conversions = .paused
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        let swapID = try #require(ids.swap)
        var kept = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, startedAt: created.wall.date)
        kept.send = .init(ids: ids, mayLand: true)
        #expect(created.store.begin(kept, replacing: nil))
        created.transport.serverStates[swapID] = .created
        created.transport.pending = [PendingWithdrawSwap(
            swapID: swapID,
            state: .created,
            fundingIntentID: ids.fundingIntent,
            fromMint: .usdf,
            toMint: .usdc,
            destinationOwner: WithdrawFunds.destination,
            amountQuarks: 9_750_000,
            feeQuarks: 250_000
        )]
        await created.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))
        #expect(created.transport.moneyCalls == ["fund"])
        #expect(created.transport.funded.map(\.swapID) == [swapID])
        #expect(created.succeeded)
    }

    @Test("While conversions are paused a created sale is never funded, before or after a restart", arguments: [false, true])
    func paused_createdSale_isNotFunded(mayLand: Bool) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        rig.transport.conversions = .paused
        let swapID = try keepSale(in: rig, state: .created, mayLand: mayLand)
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.mixed)

        await rig.submit(reviewed)
        let next = relaunched(rig, funds: [WithdrawFunds.mixed])
        next.transport.conversions = .paused
        await next.submit(reviewed)

        for each in [rig, next] {
            #expect(each.transport.moneyCalls.isEmpty)
            #expect(each.coordinator.state == (mayLand ? .stillProcessing : .failed(.couldNotComplete)))
        }
        if mayLand { #expect(next.store.attempt?.sells.map(\.ids.swap) == [swapID]) }
    }

    @Test("A sale that finished before conversions paused pays for no send and starts no other sale")
    func paused_finishedSale_sendsNothing() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        rig.transport.waitAnswer = .unknown
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))
        #expect(rig.coordinator.state == .stillProcessing)
        rig.transport.serverStates[try #require(rig.transport.sells.first?.swapID)] = .finalized

        let next = relaunched(rig, funds: [WithdrawFunds.mixedDelivered])
        next.transport.conversions = .paused
        for _ in 1...2 {
            await next.submit(try WithdrawFunds.plan(WithdrawFunds.mixedDelivered))
            #expect(next.coordinator.state == .failed(.partiallyConverted))
        }
        #expect(next.transport.moneyCalls.isEmpty)
        #expect(next.transport.proofs.isEmpty)
    }

    // MARK: Two withdrawals on the same terms

    enum LateAnswer: CaseIterable, Sendable {
        case failed, absent, finalized

        var state: SwapState? {
            switch self {
            case .failed: .failed
            case .absent: nil
            case .finalized: .finalized
            }
        }
    }

    @Test("A late read of a failed withdrawal never ends or changes the next one on the same terms",
          arguments: LateAnswer.allCases, [false, true])
    func sameTerms_lateReadOfFirst_leavesSecond(answer: LateAnswer, secondFinishes: Bool) async throws {
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)
        let first = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], callTimeout: .seconds(5))
        first.transport.sendError = URLError(.timedOut)
        first.transport.signsLostSends = true
        await first.submit(reviewed)
        #expect(first.coordinator.state == .stillProcessing)
        let a = try #require(first.store.attempt?.send?.ids)

        first.transport.stateSequence[a.swap!] = [answer.state]
        first.transport.holdNextState = true
        let late = Task { await first.coordinator.checkStatus() }
        try await WithdrawRig.until { first.transport.heldState != nil }

        // The server settles A as failed, and B starts on the same terms.
        let second = relaunched(first, funds: [WithdrawFunds.dollarsOnly])
        second.transport.serverStates[a.swap!] = .failed
        if !secondFinishes {
            second.transport.sendError = URLError(.timedOut)
            second.transport.signsLostSends = true
        }
        await second.submit(reviewed)
        if second.transport.sends.isEmpty { await second.submit(reviewed) }
        #expect(second.transport.sends.count == 1)
        let b = try #require(second.transport.sends.first)
        #expect(b.swapID != a.swap)
        #expect(b.fundingIntentID != a.fundingIntent)
        let kept = second.store.attempt
        let shown = second.coordinator.state
        #expect(second.succeeded == secondFinishes)

        first.transport.heldState?.resume()
        await late.value
        first.transport.serverStates[a.swap!] = answer.state
        await first.coordinator.checkStatus()
        await first.coordinator.resume()

        #expect(first.succeeded == (answer == .finalized))
        #expect(Set(first.transport.stateReads) == [a.swap!])
        #expect(first.transport.moneyCalls == ["send"])
        #expect(second.store.attempt == kept)
        #expect(first.store.attempt == kept)
        #expect(second.coordinator.state == shown)
        #expect(second.transport.moneyCalls == ["send"])
    }

    // MARK: Records from before this proof

    @Test("A kept record that lists finished sales by balance instead of by swap holds at 4.2, unchanged")
    func balanceRecord_isUnreadable() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        _ = try keepSale(in: rig, state: .finalized)
        let key = "withdrawV2.attempt.\(rig.userID.uuidString)"
        let stored = try #require(rig.defaults.data(forKey: key))
        var record = try #require(try JSONSerialization.jsonObject(with: stored) as? [String: Any])
        record["earlier"] = [
            "approved": ["currency": "usd", "amountMicros": 10_000_000, "amountQuarks": 10_000_000],
            "sourcesAtMost": [WithdrawFunds.jeffy: 0],
            "dollarsAtLeast": 10_000_000,
        ]
        let old = try JSONSerialization.data(withJSONObject: record)
        rig.defaults.set(old, forKey: key)

        let next = relaunched(rig, funds: [WithdrawFunds.mixedDelivered])
        await next.submit(try WithdrawFunds.plan(WithdrawFunds.mixedDelivered))
        await next.coordinator.checkStatus()

        #expect(next.coordinator.state == .stillProcessing)
        #expect(next.transport.moneyCalls.isEmpty)
        #expect(rig.defaults.data(forKey: key) == old)
    }
}
