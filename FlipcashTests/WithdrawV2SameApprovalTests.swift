//
//  WithdrawV2SameApprovalTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// A kept withdrawal sells no more than its first approval left (B10). These run the cap through the
/// coordinator, so a refusal is checked by what reached the transport and not only by the route.
@MainActor
@Suite("Withdraw v2 same approval")
struct WithdrawV2SameApprovalTests {

    /// $1.00 of Dollars and $9.00 of Jeffy: a $5.00 withdrawal sells $4.00 of Jeffy.
    private static let oneAndNine = WithdrawFunds.usd(dollars: 1_000_000, others: [(WithdrawFunds.jeffy, 9_000_000)])

    /// A rig whose first $5.00 swipe sold Jeffy for $4.00 and kept the withdrawal, the sale proven on the server.
    private static func keptAfterFirstSale() async throws -> WithdrawRig {
        let rig = WithdrawRig(funds: [oneAndNine])
        await rig.submit(try WithdrawFunds.plan(oneAndNine, 5_000_000))
        try #require(rig.transport.sells.count == 1)
        try #require(rig.store.attempt != nil)
        // The hold on a credit that may lag has run out, so only the cap is under test.
        rig.wall.date += 61
        return rig
    }

    /// A rig that reads `funds` and shares the kept withdrawal and the server's state with `rig`.
    private static func relaunched(_ rig: WithdrawRig, reading funds: WithdrawEntryFunds) -> WithdrawRig {
        let next = WithdrawRig(funds: [funds], sharing: rig)
        next.transport.serverStates = rig.transport.serverStates
        return next
    }

    /// The Jeffy a `$5.00` withdrawal over `dollars` of Dollars would need to sell is `5.00 - dollars`.
    private static func funds(dollars: Int64) -> WithdrawEntryFunds {
        WithdrawFunds.usd(dollars: dollars, others: [(WithdrawFunds.jeffy, 5_000_000)])
    }

    @Test("The same amount is not swiped again when the Dollars it counted on are gone and it would sell more")
    func sameAmount_wouldSellMore_sellsNothing() async throws {
        let rig = try await Self.keptAfterFirstSale()
        let reduced = Self.funds(dollars: 3_000_000)
        let next = Self.relaunched(rig, reading: reduced)

        await next.submit(try WithdrawFunds.plan(reduced, 5_000_000))

        #expect(next.transport.sells.isEmpty)
        #expect(next.transport.moneyCalls.isEmpty, "events: \(next.transport.events)")
        #expect(!next.transport.events.contains("pending"))
        #expect(next.coordinator.state == .failed(.partiallyConverted))
    }

    @Test("A sale that fits in what the first approval left is made; one cent over it is not", arguments: [
        // What the approval left is $1.00; the plan sells $1.00, $1.01 and $2.00.
        (4_000_000, true),
        (3_990_000, false),
        (3_000_000, false),
    ] as [(Int64, Bool)])
    func leftOfTheApproval(dollars: Int64, sells: Bool) async throws {
        let rig = try await Self.keptAfterFirstSale()
        var kept = try #require(rig.store.attempt)
        // The first approval was for $5.00 of Jeffy, so $1.00 of it is left after the $4.00 sale.
        kept.approvedConversionQuarks = 5_000_000
        #expect(rig.store.save(kept))
        let funds = Self.funds(dollars: dollars)
        let next = Self.relaunched(rig, reading: funds)

        await next.submit(try WithdrawFunds.plan(funds, 5_000_000))

        #expect(next.transport.sells.count == (sells ? 1 : 0))
        if !sells {
            #expect(next.transport.moneyCalls.isEmpty, "events: \(next.transport.events)")
            #expect(!next.transport.events.contains("pending"))
        }
    }

    @Test("A swipe on a review made after the last sale, with nothing else changed, may sell what it plans")
    func newReview_sellsWhatItPlans() async throws {
        let rig = try await Self.keptAfterFirstSale()
        let reduced = Self.funds(dollars: 3_000_000)
        let next = Self.relaunched(rig, reading: reduced)
        var terms = try #require(reduced.reviewedTerms(plan: try WithdrawFunds.plan(reduced, 5_000_000)))
        terms.noted = try #require(next.store.attempt).interruptedNote

        await next.submit(terms: terms)

        #expect(next.transport.sells.count == 1)
    }

    @Test("A swipe on a review made before the last sale gets no new approval")
    func staleReview_isNotNew() async throws {
        let rig = try await Self.keptAfterFirstSale()
        let reduced = Self.funds(dollars: 3_000_000)
        let next = Self.relaunched(rig, reading: reduced)
        var terms = try #require(reduced.reviewedTerms(plan: try WithdrawFunds.plan(reduced, 5_000_000)))
        // The review noted a record with no sale, and the kept one now has one.
        terms.noted = .init(attemptID: try #require(next.store.attempt).id.uuidString, sales: [])

        await next.submit(terms: terms)

        #expect(next.transport.sells.isEmpty)
        #expect(next.transport.moneyCalls.isEmpty, "events: \(next.transport.events)")
        #expect(!next.transport.events.contains("pending"))
        #expect(next.coordinator.state == .failed(.partiallyConverted))
    }
}
