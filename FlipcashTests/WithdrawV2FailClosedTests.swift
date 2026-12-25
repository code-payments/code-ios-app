//
//  WithdrawV2FailClosedTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// A kept record that reads as neither kind of terms replaces nothing and moves no money, a new review
/// included (B9, B10). Each case runs through the coordinator, so what reached the transport is checked.
@MainActor
@Suite("Withdraw v2 fail closed")
struct WithdrawV2FailClosedTests {

    /// $1.00 of Dollars and $9.00 of Jeffy: a $5.00 withdrawal sells $4.00 of Jeffy.
    private static let oneAndNine = WithdrawFunds.usd(dollars: 1_000_000, others: [(WithdrawFunds.jeffy, 9_000_000)])
    /// What a $5.00 withdrawal reads after the Dollars it counted on are gone.
    private static let reduced = WithdrawFunds.usd(dollars: 3_000_000, others: [(WithdrawFunds.jeffy, 5_000_000)])

    /// A rig whose first $5.00 swipe sold Jeffy for $4.00 and kept the withdrawal, then `damage` to it.
    private static func kept(damagedBy damage: (inout WithdrawSubmissionStore.Attempt) -> Void) async throws -> WithdrawRig {
        let rig = WithdrawRig(funds: [oneAndNine])
        await rig.submit(try WithdrawFunds.plan(oneAndNine, 5_000_000))
        try #require(rig.transport.sells.count == 1)
        var attempt = try #require(rig.store.attempt)
        damage(&attempt)
        try #require(rig.store.save(attempt))
        rig.wall.date += 61
        return rig
    }

    /// A review made after the kept sale, swiped on a relaunched rig.
    private static func swipeNewReview(on rig: WithdrawRig) async throws -> WithdrawRig {
        let next = WithdrawRig(funds: [reduced], sharing: rig)
        next.transport.serverStates = rig.transport.serverStates
        var terms = try #require(reduced.reviewedTerms(plan: try WithdrawFunds.plan(reduced, 5_000_000)))
        terms.noted = try #require(next.store.attempt).interruptedNote
        await next.submit(terms: terms)
        return next
    }

    private static func expectNothingMoved(_ next: WithdrawRig) {
        #expect(next.transport.sells.isEmpty)
        #expect(next.transport.moneyCalls.isEmpty, "events: \(next.transport.events)")
        #expect(next.transport.sends.isEmpty)
        #expect(next.coordinator.state == .stillProcessing)
    }

    @Test("A record with a tag nothing reads is not replaced by a new review")
    func unknownTag_newReview() async throws {
        let rig = try await Self.kept { $0.authorization.terms = "v3" }
        Self.expectNothingMoved(try await Self.swipeNewReview(on: rig))
    }

    @Test("A tagged record without the conversion it approved is not replaced by a new review")
    func taggedWithoutApprovedConversion_newReview() async throws {
        let rig = try await Self.kept { $0.approvedConversionQuarks = nil }
        Self.expectNothingMoved(try await Self.swipeNewReview(on: rig))
    }

    @Test("A tagged record whose sale lost the figure it sold for is not replaced by a new review")
    func taggedWithoutSoldFigure_newReview() async throws {
        let rig = try await Self.kept { attempt in
            for index in attempt.sells.indices { attempt.sells[index].soldQuarks = nil }
        }
        Self.expectNothingMoved(try await Self.swipeNewReview(on: rig))
    }

    @Test("An untagged record that carries a B10 figure is not replaced by a new review")
    func untaggedWithFigures_newReview() async throws {
        let rig = try await Self.kept { attempt in
            attempt.authorization.terms = nil
            attempt.authorization.enteredQuarks = nil
        }
        Self.expectNothingMoved(try await Self.swipeNewReview(on: rig))
    }

    @Test("A record whose send is under its fee fails closed instead of trapping")
    func sendUnderFee_failsClosed() async throws {
        let rig = try await Self.kept { attempt in
            // `amountQuarks` is stored, so a corrupt record is made as the defaults would hold it.
            let object = try? JSONSerialization.jsonObject(with: JSONEncoder().encode(attempt)) as? [String: Any]
            var corrupt = object ?? [:]
            var authorization = corrupt["authorization"] as? [String: Any] ?? [:]
            authorization["amountQuarks"] = attempt.authorization.feeQuarks - 1
            corrupt["authorization"] = authorization
            if let data = try? JSONSerialization.data(withJSONObject: corrupt),
               let decoded = try? JSONDecoder().decode(WithdrawSubmissionStore.Attempt.self, from: data) {
                attempt = decoded
            }
        }
        #expect(try #require(rig.store.attempt).authorization.amountQuarks < (try #require(rig.store.attempt).authorization.feeQuarks))
        Self.expectNothingMoved(try await Self.swipeNewReview(on: rig))
    }

    @Test("A kept send created on the server is not funded when its record reads as no terms")
    func createdSend_unknownTag_isNotFunded() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        var kept = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, startedAt: rig.wall.date)
        kept.send = .init(ids: ids, mayLand: true)
        kept.authorization.terms = "v3"
        #expect(rig.store.begin(kept, replacing: nil))
        let swapID = try #require(ids.swap)
        rig.transport.serverStates[swapID] = .created
        rig.transport.pending = [PendingWithdrawSwap(
            swapID: swapID,
            state: .created,
            fundingIntentID: ids.fundingIntent,
            fromMint: .usdf,
            toMint: .usdc,
            destinationOwner: WithdrawFunds.destination,
            amountQuarks: 9_750_000,
            feeQuarks: 250_000
        )]

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.moneyCalls.isEmpty, "events: \(rig.transport.events)")
        #expect(rig.coordinator.state == .stillProcessing)
    }
}
