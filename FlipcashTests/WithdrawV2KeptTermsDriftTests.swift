//
//  WithdrawV2KeptTermsDriftTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// A swipe on the review that wrote a kept withdrawal plans what is left of it over the balances now.
/// What it plans is still held to the terms that were approved: a fee, a pool fee or a price that
/// moved since asks again (4.3d) instead of being applied.
@MainActor
@Suite("Withdraw v2 kept terms drift")
struct WithdrawV2KeptTermsDriftTests {

    private static let interval = Duration.milliseconds(7)

    /// A rig whose account keeps a finalized Speck sale of the first approval ($3.00 Speck, $7.00 Jeffy).
    private static func keptSpeckRig() throws -> WithdrawRig {
        let rig = WithdrawRig(funds: [WithdrawFunds.twoSells], balanceInterval: interval)
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        let sale = try WithdrawFunds.sale(WithdrawFunds.speck, in: WithdrawFunds.twoSells)
        var kept = try WithdrawFunds.kept(WithdrawFunds.twoSells, startedAt: rig.wall.date)
        kept.earlier = .init(
            approved: .init(currency: CurrencyCode.usd.rawValue, amountMicros: 10_000_000, amountQuarks: 10_000_000),
            sells: [.init(source: sale.source, quarks: sale.tokenQuarks, netQuarks: sale.deliveredQuarks, ids: ids, mayLand: true, finalizedAt: rig.wall.date, dollarsBefore: 0)]
        )
        kept.keepApprovedFigures(of: try WithdrawFunds.plan(WithdrawFunds.twoSells))
        #expect(rig.store.begin(kept, replacing: nil))
        rig.transport.serverStates[ids.swap!] = .finalized
        return rig
    }

    /// The balances after the Speck sale credited and the account took a deposit, so `dollars` of
    /// Dollars show, with `feeQuarks`, the pool's `bps` and the Jeffy curve's supply scaled by `supply`.
    private static func now(dollars: UInt64, feeQuarks: UInt64 = 250_000, bps: Int64 = 100, supply: Double = 1) -> WithdrawEntryFunds {
        var held = WithdrawFunds.speckDelivered.holdings
        held[WithdrawEntryFunds.dollarsID] = nil
        return WithdrawEntryFunds(
            currency: .usd,
            rate: .oneToOne,
            dollarsQuarks: dollars,
            sources: held.map {
                WithdrawSource(id: $0.key, tokenQuarks: $0.value, supplyQuarks: UInt64(Double(WithdrawSource.testSupply) * (supply == 1 ? 1 : supply)), sellFeeBps: bps)
            },
            feeMicros: Int64(feeQuarks),
            fee: TokenAmount(quarks: feeQuarks, mint: .usdf),
            names: [WithdrawFunds.jeffy: "Jeffy", WithdrawFunds.speck: "Speck"]
        )
    }

    /// The review the first swipe made, which the retry is on again, noting nothing.
    private static func reviewed() throws -> WithdrawReviewedTerms {
        try #require(WithdrawFunds.twoSells.reviewedTerms(plan: try WithdrawFunds.plan(WithdrawFunds.twoSells)))
    }

    private func expectStopped(_ rig: WithdrawRig, kept: WithdrawSubmissionStore.Attempt?) {
        #expect(rig.transport.sells.isEmpty)
        #expect(rig.transport.sends.isEmpty)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.store.attempt?.id == kept?.id)
    }

    @Test("A retry on the same review proceeds over balances priced as approved")
    func unchanged_proceeds() async throws {
        let rig = try Self.keptSpeckRig()
        let funds = Self.now(dollars: 5_000_000)
        rig.transport.funds = [funds, WithdrawFunds.usd(dollars: 14_000_000, tokens: [(WithdrawFunds.jeffy, 1)])]
        try #require(try WithdrawFunds.plan(funds).legs.filter(\.conversion).map(\.source) == [WithdrawFunds.jeffy])

        await rig.submit(terms: try Self.reviewed())

        #expect(rig.transport.sells.map(\.source) == [WithdrawFunds.jeffy])
        #expect(rig.transport.sends.count == 1)
        #expect(rig.succeeded)
    }

    @Test("A flat fee that rose from $0.25 to $2.00 since the review sends nothing")
    func flatFeeJump_stops() async throws {
        let rig = try Self.keptSpeckRig()
        let kept = rig.store.attempt
        // The Dollars cover the withdrawal alone, so no sale is left to make: the send is what would carry the new fee.
        let funds = Self.now(dollars: 12_000_000, feeQuarks: 2_000_000)
        rig.transport.funds = [funds]

        await rig.submit(terms: try Self.reviewed())

        expectStopped(rig, kept: kept)
    }

    @Test("A pool fee that rose from 1% to 10% since the review sells nothing")
    func sellFeeRise_stops() async throws {
        let rig = try Self.keptSpeckRig()
        let kept = rig.store.attempt
        let funds = Self.now(dollars: 5_000_000, bps: 1_000)
        rig.transport.funds = [funds]
        try #require(try WithdrawFunds.plan(funds).legs.filter(\.conversion).map(\.source) == [WithdrawFunds.jeffy])

        await rig.submit(terms: try Self.reviewed())

        expectStopped(rig, kept: kept)
    }

    @Test("A token that is worth less than it was reviewed at sells nothing")
    func priceCrash_stops() async throws {
        let rig = try Self.keptSpeckRig()
        let kept = rig.store.attempt
        // The Dollars leave the Jeffy the first approval left to sell ($7.00), at a curve that now pays less per token.
        let funds = Self.now(dollars: 3_000_000, supply: 0.05)
        rig.transport.funds = [funds]
        let approved = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: WithdrawFunds.twoSells).tokenQuarks
        let fresh = try #require(try WithdrawFunds.plan(funds).legs.first { $0.source == WithdrawFunds.jeffy })
        try #require(fresh.tokenQuarks > approved)

        await rig.submit(terms: try Self.reviewed())

        expectStopped(rig, kept: kept)
    }
}
