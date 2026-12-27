//
//  WithdrawV2UntaggedHandoffTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// A record `f0b23b27d` left on a phone that has since upgraded: untagged, with its Jeffy sale still
/// uncertain. No review matches it, so it is only looked up by its ids, and it is gone once the server has
/// answered for them.
@MainActor
@Suite("Withdraw v2 untagged handoff")
struct WithdrawV2UntaggedHandoffTests {

    /// The record exactly as `f0b23b27d` wrote it with `JSONEncoder()`: its `Attempt`, `KeptSell` and
    /// `WithdrawAuthorization` keys and nothing a later build added (no `enteredQuarks`, `sendMicros`,
    /// `dollarsQuarks`, `terms`, `signedSendQuarks`, `signedDeliveredQuarks`; no `approvedQuarks` or
    /// `soldQuarks` on a sell; no `approvedConversionQuarks` or `priorApprovalSells` on the attempt).
    /// Dates are seconds since the 2001 reference date and `Data` is base64, as `JSONEncoder` writes them.
    private static func f0b23b27dRecord(
        attemptID: UUID,
        startedAt: Date,
        ids: WithdrawSubmissionStore.KeptIDs,
        sale: WithdrawPricedPlan.Leg,
        dollarsBefore: UInt64,
        heldBefore: UInt64
    ) -> Data {
        let json = """
        {
          "id": "\(attemptID.uuidString)",
          "startedAt": \(startedAt.timeIntervalSinceReferenceDate),
          "amountMicros": 10000000,
          "receiveMicros": 9750000,
          "currency": "\(CurrencyCode.usd.rawValue)",
          "destination": "\(WithdrawFunds.destination.base58)",
          "authorization": {
            "currency": "\(CurrencyCode.usd.rawValue)",
            "fx": "1",
            "sells": [
              {
                "source": "\(sale.source)",
                "soldQuarks": \(sale.soldQuarks),
                "quarks": \(sale.tokenQuarks),
                "netQuarks": \(sale.deliveredQuarks),
                "sellFeeBps": \(sale.sellFeeBps)
              }
            ],
            "amountMicros": 10000000,
            "amountQuarks": 10000000,
            "feeQuarks": 250000,
            "signedFeeQuarks": { "\(sale.source)": \(sale.soldQuarks - sale.deliveredQuarks) }
          },
          "sells": [
            {
              "source": "\(sale.source)",
              "quarks": \(sale.tokenQuarks),
              "netQuarks": \(sale.deliveredQuarks),
              "ids": {
                "swapID": "\(ids.swapID.base64EncodedString())",
                "fundingIntentID": "\(ids.fundingIntentID.base64EncodedString())"
              },
              "mayLand": true,
              "dollarsBefore": \(dollarsBefore),
              "heldBefore": \(heldBefore),
              "attemptID": "\(attemptID.uuidString)"
            }
          ],
          "reported": false
        }
        """
        return Data(json.utf8)
    }

    /// A rig whose store holds the `f0b23b27d` record of `mixed`'s $10.00 withdrawal, its Jeffy sale
    /// created on the server and not yet settled.
    private static func upgradedRig() throws -> (rig: WithdrawRig, swapID: SwapId) {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        let sale = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: WithdrawFunds.mixed)
        let swapID = try #require(ids.swap)
        let data = f0b23b27dRecord(
            attemptID: UUID(),
            startedAt: rig.wall.date,
            ids: ids,
            sale: sale,
            dollarsBefore: 4_000_000,
            heldBefore: WithdrawFunds.mixed.holdings[WithdrawFunds.jeffy] ?? 0
        )
        rig.defaults.set(data, forKey: "withdrawV2.attempt.\(rig.userID.uuidString)")
        #expect(!rig.store.isUnreadable)
        rig.transport.pending = [PendingWithdrawSwap(
            swapID: swapID,
            state: .created,
            fundingIntentID: try #require(ids.fundingIntent),
            fromMint: try PublicKey(base58: WithdrawFunds.jeffy),
            toMint: .usdf,
            destinationOwner: nil,
            amountQuarks: sale.tokenQuarks,
            feeQuarks: 0
        )]
        rig.transport.serverStates[swapID] = .created
        return (rig, swapID)
    }

    @Test("The upgraded record decodes as an untagged one")
    func record_decodesUntagged() throws {
        let (rig, _) = try Self.upgradedRig()
        let kept = try #require(rig.store.attempt)

        #expect(kept.authorization.terms == nil)
        #expect(kept.authorization.enteredQuarks == nil)
        #expect(kept.authorization.sendMicros == nil)
        #expect(kept.approvedConversionQuarks == nil)
        #expect(kept.sells.count == 1)
        #expect(kept.sells[0].approvedQuarks == nil)
        #expect(kept.sells[0].soldQuarks == nil)
    }

    @Test("A swipe stops once on the upgraded record's answered sale, and the review after it goes through",
          arguments: [SwapState.finalized, .failed, .cancelled], [true, false])
    func answeredSale_stopsOnce(state: SwapState, opensFirst: Bool) async throws {
        let (old, swapID) = try Self.upgradedRig()
        let isPaid = state == .finalized
        let after = isPaid ? WithdrawFunds.mixedDelivered : WithdrawFunds.dollarsOnly
        let plan = try WithdrawFunds.plan(after, isPaid ? WithdrawFunds.mixedDeliveredAmount : 10_000_000)
        let rig = WithdrawRig(funds: [after], sharing: old)
        rig.transport.serverStates[swapID] = state

        // Withdraw opening looks the record up, and so does a swipe.
        if opensFirst {
            await rig.coordinator.reconcile()
        } else {
            await rig.submit(plan)
            #expect(rig.coordinator.state == .failed(isPaid ? .balanceChanged : .couldNotComplete))
        }
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(!rig.coordinator.blocksRepeat)
        #expect(rig.store.attempt == nil)
        #expect(rig.store.sales().count == (isPaid ? 1 : 0))

        await rig.submit(plan)
        #expect(rig.succeeded)
        #expect(rig.transport.moneyCalls == ["send"])
        #expect(!rig.transport.signed.contains(swapID))
    }

    @Test("A sale the server still reports as created fails closed on every swipe: nothing is funded, sold or sent")
    func uncertainSale_sendsNothing() async throws {
        let (rig, _) = try Self.upgradedRig()
        let kept = rig.store.attempt
        rig.transport.waitAnswer = .unknown

        for funds in [WithdrawFunds.mixedDelivered, WithdrawFunds.mixed] {
            rig.transport.funds = [funds]
            await rig.submit(try WithdrawFunds.plan(funds, WithdrawFunds.mixedDeliveredAmount))
            #expect(rig.coordinator.state == .stillProcessing)
        }
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.store.attempt == kept)
    }

    @Test("A send stored by `f0b23b27d` or `469b2ae8a6` blocks until it is answered, then stops one swipe",
          arguments: [true, false])
    func storedSend_isOnlyLookedUp(isUntagged: Bool) async throws {
        let (old, sale) = try Self.upgradedRig()
        let key = "withdrawV2.attempt.\(old.userID.uuidString)"
        let send = #""send":{"ids":{"fundingIntentID":"BAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQ=","swapID":"AwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwM="},"mayLand":true},"#
        let untagged = String(decoding: try #require(old.defaults.data(forKey: key)), as: UTF8.self)
            .replacing(#""reported""#, with: send + #""reported""#)
        old.defaults.set(Data((isUntagged ? untagged : WithdrawV2StoredRecordTests.frozenRecord).utf8), forKey: key)
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], sharing: old)
        rig.transport.serverStates[sale] = .finalized
        rig.transport.waitAnswer = .unknown
        let kept = try #require(rig.store.attempt?.send?.ids)
        let plan = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)

        await rig.submit(plan)
        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.store.attempt?.send?.ids == kept)
        rig.transport.waitAnswer = nil
        rig.transport.serverStates[try #require(kept.swap)] = .failed
        await rig.submit(plan)
        #expect(rig.coordinator.state == .failed(.balanceChanged))
        #expect(rig.transport.moneyCalls.isEmpty)
        await rig.submit(plan)
        #expect(rig.transport.moneyCalls == ["send"])
    }
}
