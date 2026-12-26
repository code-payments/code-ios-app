//
//  WithdrawV2UntaggedHandoffTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// A record `f0b23b27d` left on a phone that has since upgraded: untagged, with its Jeffy sale still
/// uncertain when the next review was made. The swipe that picks it up reads that sale as settled and
/// carries on with a send, which can still fail. The record that send leaves behind must read as the
/// withdrawal it is, so the swipe after it goes through instead of failing closed for good (F1).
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
        heldBefore: UInt64,
        finalizedAt: Date? = nil
    ) -> Data {
        let finalized = finalizedAt.map { "\n              \"finalizedAt\": \($0.timeIntervalSinceReferenceDate)," } ?? ""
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
              "mayLand": true,\(finalized)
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
    private static func upgradedRig(sellFinished: Bool = false) throws -> (rig: WithdrawRig, swapID: SwapId) {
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
            heldBefore: WithdrawFunds.mixed.holdings[WithdrawFunds.jeffy] ?? 0,
            finalizedAt: sellFinished ? rig.wall.date : nil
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

    /// The review of what `mixedDelivered` holds, made while the sale was still uncertain: it noted
    /// the record as it stood then.
    private static func reviewNotingUncertainSale(in rig: WithdrawRig) throws -> WithdrawReviewedTerms {
        var terms = try #require(WithdrawFunds.mixedDelivered.reviewedTerms(
            plan: try WithdrawFunds.plan(WithdrawFunds.mixedDelivered, WithdrawFunds.mixedDeliveredAmount)
        ))
        terms.noted = rig.store.attempt?.interruptedNote
        #expect(terms.noted != nil)
        return terms
    }

    /// B9: what the swipe kept in place of the upgraded record still reads as an installed build's
    /// terms, never as fee-inclusive ones. The swipe after it going through shows it carries the figures that reading needs.
    private static func expectReadsAsInstalledTerms(_ rig: WithdrawRig) throws {
        let kept = try #require(rig.store.attempt)
        #expect(kept.authorization.terms == nil)
        #expect(kept.authorization.enteredQuarks == nil)
        #expect(kept.approvedConversionQuarks == nil)
        #expect(kept.priorApprovalSells == nil)
        #expect((kept.earlier?.sells ?? []).allSatisfy { $0.approvedQuarks == nil && $0.soldQuarks == nil })
        #expect(kept.sells.allSatisfy { $0.approvedQuarks == nil && $0.soldQuarks == nil })
        let record = kept.interruptedRecord
        #expect(WithdrawInterruptedSwipe.terms(of: record) == .amountIsTheSend)
    }

    /// Dollars and a Jeffy balance in `currency`: $4.00 of Dollars and $20.00 of Jeffy, shown at `fx`.
    private static func sellingFunds(_ currency: CurrencyCode, fx: Decimal, feeMicros: Int64) -> WithdrawEntryFunds {
        WithdrawEntryFunds(
            currency: currency,
            rate: Rate(fx: fx, currency: currency),
            dollarsQuarks: 4_000_000,
            sources: [.worth(WithdrawFunds.jeffy, 20_000_000)],
            feeMicros: feeMicros,
            fee: TokenAmount(quarks: 250_000, mint: .usdf),
            names: [WithdrawFunds.jeffy: "Jeffy"]
        )
    }

    @Test("A selling authorization still signs its send once the swipe has replaced an untagged record",
          arguments: [(CurrencyCode.usd, Decimal(1), Int64(250_000), Int64(10_000_000)),
                      (.cad, Decimal(string: "1.4")!, 350_000, 14_000_000)])
    func signedSend_afterDropTags_signsTheSend(currency: CurrencyCode, fx: Decimal, feeMicros: Int64, amountMicros: Int64) throws {
        let funds = Self.sellingFunds(currency, fx: fx, feeMicros: feeMicros)
        let terms = try #require(funds.reviewedTerms(plan: try WithdrawFunds.plan(funds, amountMicros)))
        #expect(!terms.plan.legs.filter(\.conversion).isEmpty)
        // The amount entered is more than the send: the sale's fee came out of it.
        #expect(terms.sendQuarks < terms.amountQuarks)
        var kept = try WithdrawFunds.kept(funds, amountMicros, startedAt: Date())
        kept.authorization.dropTags()
        // B9: the replacement still reads as an installed build's terms.
        #expect(WithdrawInterruptedSwipe.terms(of: kept.interruptedRecord) == .amountIsTheSend)
        let authorization = kept.authorization

        let signed = try authorization.signedSend(
            pin: .fresh(bonded: false, currencyCode: currency.rawValue, exchangeRate: Double(truncating: fx as NSDecimalNumber)),
            fee: funds.fee,
            holdings: terms.sendQuarks
        )

        #expect(signed.onChainAmount.quarks == terms.sendQuarks)
        #expect(signed.nativeAmount.value == Decimal(terms.sendMicros) / 1_000_000)
        #expect(authorization.netQuarks == terms.netQuarks)
    }

    @Test("The upgraded record decodes as an untagged one, and reads as the old terms")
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
        let record = kept.interruptedRecord
        // B9: the old terms are never read as fee-inclusive ones.
        #expect(WithdrawInterruptedSwipe.terms(of: record) == .amountIsTheSend)
    }

    @Test("A send that fails after the upgraded record's sale settled doesn't leave the account stuck")
    func finalizedSale_failedSend_nextSwipeSends() async throws {
        let (rig, swapID) = try Self.upgradedRig()
        let terms = try Self.reviewNotingUncertainSale(in: rig)

        rig.transport.serverStates[swapID] = .finalized
        rig.transport.funds = [WithdrawFunds.mixedDelivered]
        rig.transport.failWaits = .sends
        await rig.submit(terms: terms)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.transport.sells.isEmpty)
        try Self.expectReadsAsInstalledTerms(rig)

        rig.transport.failWaits = .none
        await rig.submitReviewedAfterKept(try WithdrawFunds.plan(WithdrawFunds.mixedDelivered, WithdrawFunds.mixedDeliveredAmount))

        #expect(rig.coordinator.state != .stillProcessing)
        #expect(rig.succeeded)
        #expect(rig.transport.sells.isEmpty)
        #expect(rig.transport.sends.count == 2)
    }

    @Test("A send that fails after the upgraded record's sale failed or was cancelled doesn't leave the account stuck",
          arguments: [SwapState.failed, .cancelled])
    func failedSale_failedSend_nextSwipeSends(state: SwapState) async throws {
        let (rig, swapID) = try Self.upgradedRig()
        let terms = try Self.reviewNotingUncertainSale(in: rig)

        rig.transport.serverStates[swapID] = state
        rig.transport.pending = []
        rig.transport.funds = [WithdrawFunds.mixed]
        rig.transport.failWaits = .sends
        await rig.submit(terms: terms)
        let afterFirst = rig.coordinator.state
        #expect(afterFirst != .stillProcessing)

        rig.transport.failWaits = .none
        await rig.submitReviewedAfterKept(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.coordinator.state != .stillProcessing)
    }

    @Test("A review that noted the upgraded record's sale as finished is a new review, and its failed send doesn't leave the account stuck")
    func newReview_finishedSale_failedSend_nextSwipeSends() async throws {
        let (rig, swapID) = try Self.upgradedRig(sellFinished: true)
        let terms = try Self.reviewNotingUncertainSale(in: rig)

        rig.transport.serverStates[swapID] = .finalized
        rig.transport.funds = [WithdrawFunds.mixedDelivered]
        rig.transport.failWaits = .sends
        await rig.submit(terms: terms)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.transport.sells.isEmpty)

        rig.transport.failWaits = .none
        await rig.submitReviewedAfterKept(try WithdrawFunds.plan(WithdrawFunds.mixedDelivered, WithdrawFunds.mixedDeliveredAmount))

        #expect(rig.coordinator.state != .stillProcessing)
        #expect(rig.succeeded)
        #expect(rig.transport.sends.count == 2)
    }

    @Test("A sale the server still reports as created fails closed: nothing is sent")
    func uncertainSale_sendsNothing() async throws {
        let (rig, _) = try Self.upgradedRig()
        let terms = try Self.reviewNotingUncertainSale(in: rig)

        rig.transport.funds = [WithdrawFunds.mixedDelivered]
        rig.transport.waitAnswer = .unknown
        await rig.submit(terms: terms)

        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.transport.sends.isEmpty)
        #expect(rig.transport.sells.isEmpty)
        #expect(rig.store.attempt != nil)
    }

    @Test("A swipe that sells more on the upgraded record keeps it readable too")
    func sellingRetry_failedSend_nextSwipeSends() async throws {
        // The sale was finished when the record was kept; this swipe finalizes nothing, so it may sell.
        let (rig, swapID) = try Self.upgradedRig(sellFinished: true)
        // A review that noted nothing is no new review, and $10.00 is $0.06 more than the Dollars hold now.
        let terms = try #require(WithdrawFunds.mixedDelivered.reviewedTerms(plan: try WithdrawFunds.plan(WithdrawFunds.mixedDelivered, 10_000_000)))
        #expect(terms.noted == nil)

        rig.transport.serverStates[swapID] = .finalized
        rig.transport.funds = [WithdrawFunds.mixedDelivered]
        rig.transport.failWaits = .sends
        // The credit-lag hold has run out by the time the account is opened again.
        rig.wall.date += 601
        await rig.submit(terms: terms)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.transport.sells.count == 1)
        #expect(rig.store.attempt?.sells.count == 1)
        try Self.expectReadsAsInstalledTerms(rig)

        // The first swipe's sale has credited by now, so a review of what the Dollars hold sells nothing.
        let credited = WithdrawFunds.settled(WithdrawFunds.mixedDelivered, 10_000_000)
        let held = Int64(try #require(credited.holdings[WithdrawEntryFunds.dollarsID]))
        rig.transport.failWaits = .none
        rig.transport.funds = [credited]
        rig.wall.date += 601
        await rig.submitReviewedAfterKept(try WithdrawFunds.plan(credited, held))

        #expect(rig.coordinator.state != .stillProcessing)
        #expect(rig.succeeded)
        // The second swipe sells nothing beyond what the first sold, and both signed a send.
        #expect(rig.transport.sells.count == 1)
        #expect(rig.transport.sends.count == 2)
    }
}
