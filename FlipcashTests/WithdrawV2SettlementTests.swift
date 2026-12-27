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
    private func keepSale(in rig: WithdrawRig, state: SwapState) throws -> SwapId {
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        let swapID = try #require(ids.swap)
        let sale = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: WithdrawFunds.mixed)
        var kept = try WithdrawFunds.kept(WithdrawFunds.mixed, startedAt: rig.wall.date)
        kept.sells = [.init(source: sale.source, quarks: sale.tokenQuarks, netQuarks: sale.deliveredQuarks, ids: ids, mayLand: true)]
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
