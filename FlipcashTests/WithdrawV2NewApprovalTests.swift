//
//  WithdrawV2NewApprovalTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// A new review's swipe starts a new approval, with its own attempt id and no sales against it (B10).
/// These run it through the coordinator, so what the kept record reads as is checked by what a later swipe
/// sells and sends.
@MainActor
@Suite("Withdraw v2 new approval")
struct WithdrawV2NewApprovalTests {

    /// $1.00 of Dollars and $9.00 of Jeffy: a $5.00 withdrawal sells $4.00 of Jeffy.
    private static let oneAndNine = WithdrawFunds.usd(dollars: 1_000_000, others: [(WithdrawFunds.jeffy, 9_000_000)])

    /// A rig whose first $5.00 swipe sold Jeffy for $4.00 and kept the withdrawal, the sale proven on the server.
    private static func keptAfterFirstSale() async throws -> WithdrawRig {
        let rig = WithdrawRig(funds: [oneAndNine])
        await rig.submit(try WithdrawFunds.plan(oneAndNine, 5_000_000))
        try #require(rig.transport.sells.count == 1)
        try #require(rig.store.attempt != nil)
        // The hold on a credit that may lag has run out.
        rig.wall.date += 61
        return rig
    }

    /// A rig that reads `funds` and shares the kept withdrawal and the server's state with `rig`.
    private static func relaunched(_ rig: WithdrawRig, reading funds: WithdrawEntryFunds) -> WithdrawRig {
        let next = WithdrawRig(funds: [funds], sharing: rig)
        next.transport.serverStates = rig.transport.serverStates
        return next
    }

    /// The review of `amountMicros` over `funds`, made over the record it noted.
    private static func review(
        _ funds: WithdrawEntryFunds,
        _ amountMicros: Int64,
        noting noted: WithdrawInterruptedSwipe.Noted?
    ) throws -> WithdrawReviewedTerms {
        var terms = try #require(funds.reviewedTerms(plan: try WithdrawFunds.plan(funds, amountMicros)))
        terms.noted = noted
        return terms
    }

    @Test("A retry of a new review's swipe sells what is left of that review's own approval, not of the first one")
    func retry_isCappedByItsOwnApproval() async throws {
        let first = try await Self.keptAfterFirstSale()
        let firstAttempt = try #require(first.store.attempt)
        let noted = firstAttempt.interruptedNote

        // The new review sells Speck and is refused on Jeffy, so the kept record is the second attempt's.
        let second = Self.relaunched(first, reading: WithdrawFunds.twoSells)
        second.transport.sellErrors[WithdrawFunds.jeffy] = ErrorSwap.invalidSwap(reasons: [])
        await second.submit(terms: try Self.review(WithdrawFunds.twoSells, 10_000_000, noting: noted))
        try #require(second.transport.sells.map(\.source) == [WithdrawFunds.speck, WithdrawFunds.jeffy])
        let kept = try #require(second.store.attempt)
        try #require(kept.id != firstAttempt.id)
        second.wall.date += 61

        // A swipe on that review again, over the balances the Speck sale left. The Speck sale of $3.00 delivered
        // $2.97, so a $9.97 withdrawal sells $7.00 of Jeffy: exactly what the new approval has left. The
        // first approval's $4.00 Jeffy sale is no part of that approval, so the swipe is not over it.
        let third = Self.relaunched(second, reading: WithdrawFunds.speckDelivered)
        await third.submit(terms: try Self.review(WithdrawFunds.speckDelivered, 9_970_000, noting: noted))

        #expect(third.transport.sells.map(\.source) == [WithdrawFunds.jeffy])
    }

    @Test("A source sold under the first approval and again under the new one does not stop the new one finishing")
    func sameSourceTwice_stillFinishes() async throws {
        let first = try await Self.keptAfterFirstSale()
        let noted = try #require(first.store.attempt).interruptedNote

        // The new review sells Jeffy again, and its credit doesn't show.
        let reduced = WithdrawFunds.usd(dollars: 3_000_000, others: [(WithdrawFunds.jeffy, 5_000_000)])
        let second = Self.relaunched(first, reading: reduced)
        await second.submit(terms: try Self.review(reduced, 5_000_000, noting: noted))
        try #require(second.transport.sells.map(\.source) == [WithdrawFunds.jeffy])
        let kept = try #require(second.store.attempt)
        try #require(kept.earlier?.sells.map(\.source) == [WithdrawFunds.jeffy])
        try #require(kept.sells.map(\.source) == [WithdrawFunds.jeffy])

        // What the kept record reads as to the swipe that retries it.
        let record = kept.interruptedRecord
        #expect(record.sales.map(\.source) == [WithdrawFunds.jeffy], "the first approval's sale is no sale against this one")
        let withdrawal = WithdrawInterruptedSwipe.Withdrawal(
            currency: "usd", amountMicros: 5_000_000, amountQuarks: 5_000_000, fx: 1, minorDigits: 2
        )
        #expect(WithdrawInterruptedSwipe.finishing(record: record, noted: noted, withdrawal: withdrawal) != nil)
    }

    @Test("The Dollars held before a new approval's first sale are the ones before the sale of that approval")
    func dollarsBefore_isThatOfTheApprovalsFirstSale() async throws {
        let first = try await Self.keptAfterFirstSale()
        let noted = try #require(first.store.attempt).interruptedNote
        let reduced = WithdrawFunds.usd(dollars: 3_000_000, others: [(WithdrawFunds.jeffy, 5_000_000)])
        let second = Self.relaunched(first, reading: reduced)
        await second.submit(terms: try Self.review(reduced, 5_000_000, noting: noted))
        let kept = try #require(second.store.attempt)

        #expect(kept.interruptedRecord.dollarsBeforeQuarks == 3_000_000)
    }
}
