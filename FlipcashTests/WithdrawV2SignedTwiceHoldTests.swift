//
//  WithdrawV2SignedTwiceHoldTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// A sale signed twice at different prices (the sale, then its funding) can credit either figure, so
/// the credit-lag hold expects the higher one, while B7's 1% test and the balance wait keep the lower.
@MainActor
@Suite("Withdraw v2 sale signed twice")
struct WithdrawV2SignedTwiceHoldTests {

    private static func ms(_ rig: WithdrawRig, _ seconds: Int64 = 0) throws -> Int64 {
        try #require(WithdrawSubmissionStore.milliseconds(rig.wall.start)) + seconds * 1_000
    }

    @Test("A sale first signed at 5.94 and funded at 5.00 is held for the 5.94 it may credit")
    func fundedLower_holdsForTheHigherFigure() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        let sale = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: WithdrawFunds.mixed)
        let first: UInt64 = 5_940_000
        let second: UInt64 = 5_000_000
        try #require(sale.deliveredQuarks == first)

        // The first signing's reply was lost, so its sale is kept created and its funding signs again.
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        let swapID = try #require(ids.swap)
        var kept = try WithdrawFunds.kept(WithdrawFunds.mixed, startedAt: rig.wall.date)
        kept.sells = [.init(source: sale.source, quarks: sale.tokenQuarks, netQuarks: first, ids: ids, mayLand: true, dollarsBefore: 4_000_000)]
        kept.authorization.keepSignedFees([sale.source: sale.soldQuarks - first])
        kept.authorization.keepSignedDelivered([sale.source: first])
        try #require(rig.store.begin(kept, replacing: nil))
        rig.transport.pending = [PendingWithdrawSwap(
            swapID: swapID, state: .created, fundingIntentID: try #require(ids.fundingIntent),
            fromMint: try PublicKey(base58: WithdrawFunds.jeffy), toMint: .usdf, destinationOwner: nil,
            amountQuarks: sale.tokenQuarks, feeQuarks: 0
        )]
        rig.transport.serverStates[swapID] = .created
        rig.transport.signedDeliveries[sale.source] = [second]

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        try #require(rig.transport.moneyCalls.first == "fund")
        let recorded = try #require(rig.store.sales().first)
        #expect(recorded.expectedDelivered == first)
        // The lower figure still decides B7's test, and is what the attempt keeps for the sale.
        #expect(rig.store.attempt?.authorization.signedDeliveredQuarks?[sale.source] == second)

        // The swipe's own send proved it from the fixture's later read. A swipe 30 s on that sees only
        // the 5.00 credit, which the first signing's 5.94 would leave short: it stays held.
        var unproven = recorded
        unproven.isProven = false
        let evaluation = WithdrawCreditLagHold.evaluate(
            [unproven], nowMs: try #require(recorded.finalizedAtMs) + 30_000, dollars: 4_000_000 + second, swipeSells: true
        )
        #expect(evaluation.outcome == .hold)
    }

    @Test("Two sales, one signed twice, are held until the Dollars show the higher figure of each")
    func twoSales_oneSignedTwice_holdsForTheSum() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.twoSells, WithdrawFunds.twoDelivered])
        let speck = try WithdrawFunds.sale(WithdrawFunds.speck, in: WithdrawFunds.twoSells)
        let jeffy = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: WithdrawFunds.twoSells)
        // Alpha (Speck) was signed at the review's figure, then again 5% lower at its funding.
        let alphaHigh = speck.deliveredQuarks
        let alphaLow = alphaHigh - alphaHigh / 20
        let bravo = jeffy.deliveredQuarks

        let alphaIDs = WithdrawSubmissionStore.KeptIDs.generate()
        let bravoIDs = WithdrawSubmissionStore.KeptIDs.generate()
        var kept = try WithdrawFunds.kept(WithdrawFunds.twoSells, startedAt: rig.wall.date)
        kept.sells = [
            .init(source: speck.source, quarks: speck.tokenQuarks, netQuarks: alphaLow, ids: alphaIDs, mayLand: true, dollarsBefore: 0),
            .init(source: jeffy.source, quarks: jeffy.tokenQuarks, netQuarks: bravo, ids: bravoIDs, mayLand: true, dollarsBefore: 0),
        ]
        kept.authorization.keepSignedFees([speck.source: speck.soldQuarks - alphaLow, jeffy.source: jeffy.soldQuarks - bravo])
        kept.authorization.keepSignedDelivered([speck.source: alphaHigh])
        kept.authorization.keepSignedDelivered([speck.source: alphaLow, jeffy.source: bravo])
        try #require(rig.store.begin(kept, replacing: nil))
        rig.transport.serverStates[try #require(alphaIDs.swap)] = .finalized
        rig.transport.serverStates[try #require(bravoIDs.swap)] = .finalized

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.twoSells))

        let sales = rig.store.sales()
        try #require(sales.count == 2)
        #expect(sales.compactMap(\.expectedDelivered).reduce(0, +) == alphaHigh + bravo)
        // Alpha's higher figure lands and Bravo's credit still lags: the sum is not shown yet.
        let nowMs = try #require(sales.compactMap(\.finalizedAtMs).max()) + 30_000
        let evaluation = WithdrawCreditLagHold.evaluate(sales, nowMs: nowMs, dollars: alphaHigh, swipeSells: true)
        #expect(evaluation.outcome == .hold)
    }

    @Test("A sale signed twice keeps both figures, and a record from before the higher one was kept reads the lower")
    func authorization_keepsBothFigures() async throws {
        var authorization = try WithdrawFunds.kept(WithdrawFunds.mixed, startedAt: Date()).authorization
        let source = WithdrawFunds.jeffy
        authorization.keepSignedDelivered([source: 5_940_000])
        authorization.keepSignedDelivered([source: 5_000_000])
        authorization.keepSignedDelivered([source: 5_500_000])
        #expect(authorization.signedDeliveredQuarks?[source] == 5_000_000)
        #expect(authorization.highestDelivered(of: source, fallback: 1) == 5_940_000)

        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(authorization)) as? [String: Any])
        json.removeValue(forKey: "signedHighestDeliveredQuarks")
        let legacy = try JSONDecoder().decode(WithdrawAuthorization.self, from: JSONSerialization.data(withJSONObject: json))
        #expect(legacy.highestDelivered(of: source, fallback: 1) == 5_000_000)
        #expect(legacy.highestDelivered(of: "other", fallback: 7) == 7)
    }
}
