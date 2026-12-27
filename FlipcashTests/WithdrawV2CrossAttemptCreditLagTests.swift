//
//  WithdrawV2CrossAttemptCreditLagTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// The credit-lag hold counts every sale in its window, whichever attempt made it. These run a swipe that sells token B
/// while an earlier attempt's sale of token A was still uncredited, then a third swipe over balances
/// that show A's credit and not B's, through the coordinator, and count the sells that reach the
/// transport.
@MainActor
@Suite("Withdraw v2 credit lag across attempts")
struct WithdrawV2CrossAttemptCreditLagTests {

    typealias KeptSell = WithdrawSubmissionStore.KeptSell

    private static let speck = WithdrawFunds.speck
    private static let jeffy = WithdrawFunds.jeffy
    private static let dollars0: UInt64 = 4_000_000

    /// Where token B's balance stands on the third swipe.
    enum BToken: String, CaseIterable, Sendable {
        /// The debit hasn't shown: B still reads what it did before its sale.
        case stale
        /// B is debited by exactly what was sold.
        case debited
    }

    /// An account that kept A (an earlier attempt's finalized sale) and B (the last attempt's), both
    /// started from the same Dollars, ready for a third swipe.
    @MainActor private struct TwoAttempts {
        let rig: WithdrawRig
        /// What A's token holds once its sale is debited.
        let aHeldAfter: UInt64
        let netA: UInt64
        let netB: UInt64
        let bHeldBefore: UInt64
        let bQuarks: UInt64

        /// The balances a third swipe reads once A's credit shows and B's doesn't.
        func funds(_ token: BToken, aToken: Bool = true) -> WithdrawEntryFunds {
            let held = switch token {
            case .stale: bHeldBefore
            case .debited: bHeldBefore - bQuarks
            }
            return WithdrawFunds.usd(dollars: WithdrawV2CrossAttemptCreditLagTests.dollars0 + netA, tokens: [(WithdrawV2CrossAttemptCreditLagTests.jeffy, held)] + (aToken ? [(WithdrawV2CrossAttemptCreditLagTests.speck, aHeldAfter)] : []))
        }
    }

    // MARK: Two real swipes

    /// Swipe 1 sells Speck (A) for $10 and its credit never shows in time. Swipe 2, 61 s later, sells
    /// Jeffy (B) for `amountB` from the same Dollars, and B's credit doesn't show in time either.
    private static func twoSwipes(amountB: Int64) async throws -> TwoAttempts {
        let fundsA = WithdrawFunds.usd(dollars: Int64(dollars0), others: [(speck, 20_000_000)])
        let saleA = try WithdrawFunds.sale(speck, in: fundsA)
        let speckLeft = (fundsA.holdings[speck] ?? 0) - saleA.tokenQuarks
        let shortA = WithdrawFunds.usd(dollars: dollars0, tokens: [(speck, speckLeft)])
        let rig = WithdrawRig(funds: [fundsA, shortA], balanceChecks: 2)
        await rig.submit(try WithdrawFunds.plan(fundsA))
        try #require(rig.coordinator.state == .failed(.partiallyConverted))
        try #require(rig.transport.sells.map(\.source) == [speck])

        // 61 s on, A's credit still isn't shown, and the refusal is over.
        let fundsB = WithdrawFunds.usd(dollars: Int64(dollars0), others: [(jeffy, 20_000_000)])
        let saleB = try WithdrawFunds.sale(jeffy, in: fundsB, amountB)
        let bHeld = fundsB.holdings[jeffy] ?? 0
        let shortB = WithdrawFunds.usd(dollars: dollars0, tokens: [(jeffy, bHeld - saleB.tokenQuarks)])
        rig.wall.date = rig.wall.start.addingTimeInterval(61)
        rig.transport.funds = [fundsB, shortB]
        // A review made after A's sale: the swipe may sell what it plans, B's own approval.
        await rig.submitReviewedAfterKept(try WithdrawFunds.plan(fundsB, amountB))
        try #require(rig.coordinator.state == .failed(.partiallyConverted))
        try #require(rig.transport.sells.map(\.source) == [speck, jeffy])

        try #require(rig.store.sales().map(\.dollarsBefore) == [dollars0, dollars0])
        return TwoAttempts(rig: rig, aHeldAfter: speckLeft, netA: saleA.deliveredQuarks, netB: saleB.deliveredQuarks, bHeldBefore: bHeld, bQuarks: saleB.tokenQuarks)
    }

    /// Swipe 3, 9 s after B finalized, for `amountMicros` over `funds`.
    private static func thirdSwipe(_ two: TwoAttempts, over funds: WithdrawEntryFunds, _ amountMicros: Int64 = 10_000_000) async throws {
        two.rig.wall.date = two.rig.wall.start.addingTimeInterval(70)
        two.rig.transport.funds = [funds]
        await two.rig.submit(try WithdrawFunds.plan(funds, amountMicros))
    }

    // The two sales finalize 61 s apart, so on a swipe 9 s after the second both are counted and the
    // second is inside the 60 s window. A's net is 5,940,000 (a $10.00 sale from $4.00 of Dollars) and
    // B's 3,960,000: expected Dollars 4,000,000 + 5,940,000 + 3,960,000 = 13,900,000.

    @Test("Dollars that show A's credit and not B's hold a swipe that would sell the $0.06 they leave short, whatever B's balance shows", arguments: BToken.allCases)
    func cross_attempt_a_credit_alone_holds_a_swipe_that_sells(token: BToken) async throws {
        let two = try await Self.twoSwipes(amountB: 8_000_000)
        // 4,000,000 + 5,940,000 = 9,940,000 is under the 10,000,000 entered, so the plan sells the rest.
        try #require(two.netA == 5_940_000 && two.netB == 3_960_000)

        try await Self.thirdSwipe(two, over: two.funds(token))

        #expect(two.rig.transport.sells.count == 2)
        #expect(two.rig.transport.sends.isEmpty)
        #expect(two.rig.coordinator.state == .failed(.partiallyConverted))
    }

    @Test("Dollars that show both credits cover the amount, so the swipe sells nothing and sends it", arguments: BToken.allCases)
    func cross_attempt_both_credits_cover_the_amount(token: BToken) async throws {
        let two = try await Self.twoSwipes(amountB: 8_000_000)
        let bHeld = token == .stale ? two.bHeldBefore : two.bHeldBefore - two.bQuarks
        let funds = WithdrawFunds.usd(
            dollars: Self.dollars0 + two.netA + two.netB,
            tokens: [(Self.jeffy, bHeld), (Self.speck, two.aHeldAfter)]
        )

        try await Self.thirdSwipe(two, over: funds)

        #expect(two.rig.transport.sells.count == 2)
        #expect(two.rig.transport.sends.count == 1)
        #expect(two.rig.succeeded, "\(two.rig.coordinator.state)")
    }

    @Test("A third swipe for more than the first review approved sells nothing, whatever B's balance shows", arguments: BToken.allCases)
    func cross_attempt_larger_amount_is_refused(token: BToken) async throws {
        let two = try await Self.twoSwipes(amountB: 8_000_000)

        try await Self.thirdSwipe(two, over: two.funds(token), 12_000_000)

        #expect(two.rig.transport.sells.count == 2)
        #expect(two.rig.transport.sends.isEmpty)
        #expect(two.rig.coordinator.state == .failed(.partiallyConverted))
    }
}
