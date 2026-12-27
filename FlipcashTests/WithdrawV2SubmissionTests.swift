//
//  WithdrawV2SubmissionTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("Withdraw v2 submission")
struct WithdrawV2SubmissionTests {

    // MARK: Success

    @Test("Dollars alone send once, wait for finality, and report one success")
    func dollarsOnly() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.events == ["pending", "refresh", "pending", "send", "wait"])
        #expect(rig.coordinator.state == .succeeded(WithdrawReceipt(
            receiveMicros: 9_750_000,
            usdcMicros: 9_750_000,
            currency: .usd,
            destination: WithdrawFunds.destination.base58,
            celebrate: true
        )))
        #expect(rig.transport.sends.map(\.amountMicros) == [10_000_000])
        #expect(rig.transport.tracked.map(\.successful) == [true])
        #expect(rig.transport.idsKeptBeforeCalls)
        #expect(rig.store.attempt == nil)
    }

    @Test("Sells run one at a time, each waited on, before the send")
    func sellsInOrder() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.twoSells, WithdrawFunds.twoDelivered])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.twoSells))

        #expect(rig.transport.events == [
            "pending", "refresh",
            "pending", "sell speck", "wait",
            "pending", "sell jeffy", "wait",
            "refresh",
            "pending", "send", "wait",
        ])
        #expect(rig.transport.idsKeptBeforeCalls)
        #expect(rig.succeeded)
    }

    @Test("Two sales with only one proven are not topped up with another sale")
    func staggeredCredits_sellNothing() async throws {
        let before = WithdrawFunds.usd(dollars: 0, others: [(WithdrawFunds.speck, 3_010_101), (WithdrawFunds.jeffy, 120_000_000)])
        let rig = WithdrawRig(funds: [before])
        var kept = try WithdrawFunds.kept(before, 100_000_000, startedAt: rig.wall.date)
        kept.sells = kept.authorization.sells.map {
            .init(source: $0.source, quarks: $0.quarks, netQuarks: $0.netQuarks, ids: .generate(), finalizedAt: rig.wall.date)
        }
        try #require(kept.sells.count == 2)
        kept.keepReviewedFees()
        kept.keepApprovedFigures(of: try WithdrawFunds.plan(before, 100_000_000))
        #expect(rig.keep(kept))
        var left = before.holdings
        for sell in kept.sells { left[sell.source, default: 0] -= sell.quarks }
        let swaps = try kept.sells.map { try #require($0.ids.swap) }
        rig.transport.serverStates = [swaps[0]: .finalized, swaps[1]: .submitting]
        let delivered = { (dollars: UInt64) in
            WithdrawFunds.usd(dollars: dollars, tokens: [
                (WithdrawFunds.speck, left[WithdrawFunds.speck] ?? 0),
                (WithdrawFunds.jeffy, left[WithdrawFunds.jeffy] ?? 0),
            ])
        }

        // Both debits show, but only the larger sale's Dollars.
        let partly = delivered(kept.sells.map(\.netQuarks).max()!)
        rig.transport.funds = [partly]
        let topUp = try WithdrawFunds.plan(partly, 100_000_000)
        try #require(!topUp.legs.filter(\.conversion).isEmpty)
        await rig.submit(topUp)
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))

        // Each sale delivered its gross less the 1% fee, so the Dollars show a little under the $100.00: a swipe
        // sized to what they hold sells nothing.
        let fullNet = kept.sells.map(\.netQuarks).reduce(0, +)
        let fully = delivered(fullNet)
        rig.transport.funds = [fully]
        rig.transport.serverStates[swaps[1]] = .finalized
        await rig.submit(try WithdrawFunds.plan(fully, Int64(fullNet)))
        #expect(rig.transport.moneyCalls == ["send"])
        #expect(rig.succeeded)
    }

    /// $1.00 of Dollars and $9.00 of Jeffy: a $5.00 withdrawal sells Jeffy for $4.00.
    private static let oneAndNine = WithdrawFunds.usd(dollars: 1_000_000, others: [(WithdrawFunds.jeffy, 9_000_000)])
    /// `oneAndNine` once that sale delivered.
    private static let oneAndNineSold = WithdrawFunds.settled(oneAndNine, 5_000_000)

    /// What the balances list for Jeffy.
    enum JeffyRow: Sendable {
        case whole, sold
    }

    @Test("An unrelated credit under what an unproven sale pays in holds a swipe that sells, across relaunches", arguments: [JeffyRow.whole, .sold])
    func unrelatedCredit_sellsNothing(jeffy: JeffyRow) async throws {
        let rig = WithdrawRig(funds: [Self.oneAndNine])
        rig.transport.unprovenChecks = .max
        await rig.submit(try WithdrawFunds.plan(Self.oneAndNine, 5_000_000))
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.transport.sells.map(\.quarks) == [try WithdrawFunds.sale(WithdrawFunds.jeffy, in: Self.oneAndNine, 5_000_000).tokenQuarks])

        let row: UInt64? = switch jeffy {
        case .whole: Self.oneAndNine.holdings[WithdrawFunds.jeffy]
        case .sold: Self.oneAndNineSold.holdings[WithdrawFunds.jeffy]
        }
        let credited = WithdrawFunds.usd(dollars: 4_950_000, tokens: row.map { [(WithdrawFunds.jeffy, $0)] } ?? [])
        for _ in 0..<2 {
            let next = WithdrawRig(funds: [credited], sharing: rig)
            next.transport.serverStates = rig.transport.serverStates.mapValues { _ in .submitting }
            // A review from before the credit, then one that counts it.
            await next.submit(try WithdrawFunds.plan(Self.oneAndNine, 5_000_000))
            await next.submit(try WithdrawFunds.plan(credited, 5_000_000))
            #expect(next.transport.moneyCalls.isEmpty)
            #expect(next.coordinator.state == .failed(.partiallyConverted))
        }
    }

    @Test("Review Again after a partial failure never sells the converted currency again")
    func partialThenReviewAgain() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.twoSells])
        rig.transport.sellErrors[WithdrawFunds.jeffy] = ErrorSwap.invalidSwap(reasons: [])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.twoSells))

        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.transport.sends.isEmpty)
        #expect(rig.transport.tracked.map(\.successful) == [false])

        rig.transport.funds = [WithdrawFunds.speckDelivered, WithdrawFunds.twoDelivered]
        // The Speck sale delivered $2.97 of its $3.00, so $9.97 is what the first approval left room to sell for.
        await rig.submitReviewedAfterKept(try WithdrawFunds.plan(WithdrawFunds.speckDelivered, 9_970_000))

        #expect(rig.transport.sells.map(\.source) == [WithdrawFunds.speck, WithdrawFunds.jeffy, WithdrawFunds.jeffy])
        #expect(rig.transport.sends.count == 1)
        #expect(rig.succeeded)
    }
}
