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

        let kept = try #require(rig.store.attempt)
        let a = try #require(kept.earlier?.sells.first)
        let b = try #require(kept.sells.first)
        try #require(a.dollarsBefore == dollars0 && b.dollarsBefore == dollars0)
        try #require(a.attemptID != b.attemptID)
        return TwoAttempts(rig: rig, aHeldAfter: (a.heldBefore ?? 0) - a.quarks, netA: a.netQuarks, netB: b.netQuarks, bHeldBefore: bHeld, bQuarks: b.quarks)
    }

    /// Swipe 3, 9 s after B finalized, for `amountMicros` over `funds`.
    private static func thirdSwipe(_ two: TwoAttempts, over funds: WithdrawEntryFunds, _ amountMicros: Int64 = 10_000_000) async throws {
        two.rig.wall.date = two.rig.wall.start.addingTimeInterval(70)
        two.rig.transport.funds = [funds]
        await two.rig.submit(try WithdrawFunds.plan(funds, amountMicros))
    }

    @Test("A third swipe doesn't sell again when A's credit shows and B's doesn't (A's net above B's)", arguments: BToken.allCases)
    func cross_attempt_net_a_above_net_b_no_third_sale(token: BToken) async throws {
        let two = try await Self.twoSwipes(amountB: 8_000_000)
        try #require(two.netA > two.netB)

        try await Self.thirdSwipe(two, over: two.funds(token))

        #expect(two.rig.transport.sells.count == 2)
    }

    @Test("A third swipe doesn't sell again when A's credit shows and B's doesn't (nets equal)", arguments: BToken.allCases)
    func cross_attempt_equal_nets_no_third_sale(token: BToken) async throws {
        let two = try await Self.twoSwipes(amountB: 10_000_000)
        try #require(two.netA == two.netB)

        try await Self.thirdSwipe(two, over: two.funds(token))

        #expect(two.rig.transport.sells.count == 2)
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

    // MARK: Kept state the real swipes can't reach

    /// An account that kept A under an earlier attempt and B under the last, with nets of the test's
    /// choosing, both started from the same Dollars.
    private static func seeded(netA: UInt64, netB: UInt64) throws -> TwoAttempts {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed], balanceChecks: 2)
        let fundsB = WithdrawFunds.mixed
        let saleB = try WithdrawFunds.sale(jeffy, in: fundsB)
        let bHeld = fundsB.holdings[jeffy] ?? 0
        let idsA = WithdrawSubmissionStore.KeptIDs.generate()
        let idsB = WithdrawSubmissionStore.KeptIDs.generate()

        var kept = try WithdrawFunds.kept(fundsB, startedAt: rig.wall.date)
        kept.sells = [KeptSell(
            source: jeffy, quarks: saleB.tokenQuarks, netQuarks: netB, ids: idsB, mayLand: true,
            finalizedAt: rig.wall.start.addingTimeInterval(61), dollarsBefore: dollars0, heldBefore: bHeld, attemptID: kept.id
        )]
        kept.authorization.keepSignedFees([jeffy: saleB.soldQuarks - saleB.deliveredQuarks])
        kept.earlier = .init(
            approved: .init(currency: CurrencyCode.usd.rawValue, amountMicros: 10_000_000, amountQuarks: 10_000_000),
            sells: [KeptSell(
                source: speck, quarks: 6_000_000, netQuarks: netA, ids: idsA, mayLand: true,
                finalizedAt: rig.wall.start, dollarsBefore: dollars0, heldBefore: 20_000_000, attemptID: UUID()
            )]
        )
        try #require(rig.store.begin(kept, replacing: nil))
        rig.transport.serverStates[idsA.swap!] = .finalized
        rig.transport.serverStates[idsB.swap!] = .finalized
        return TwoAttempts(rig: rig, aHeldAfter: 14_000_000, netA: netA, netB: netB, bHeldBefore: bHeld, bQuarks: saleB.tokenQuarks)
    }

    struct Nets: CustomTestStringConvertible, Sendable {
        let a: UInt64
        let b: UInt64
        let token: BToken
        var testDescription: String { "net A \(a), net B \(b), B \(token.rawValue)" }
    }

    @Test("A third swipe sells nothing over any mix of nets, with A credited and B not", arguments: [
        Nets(a: 8_000_000, b: 6_000_000, token: .stale),
        Nets(a: 8_000_000, b: 6_000_000, token: .debited),
        Nets(a: 6_000_000, b: 6_000_000, token: .stale),
        Nets(a: 6_000_000, b: 6_000_000, token: .debited),
        Nets(a: 3_000_000, b: 6_000_000, token: .stale),
        Nets(a: 3_000_000, b: 6_000_000, token: .debited),
        Nets(a: 5_000_000, b: 3_000_000, token: .stale),
        Nets(a: 5_000_000, b: 3_000_000, token: .debited),
    ])
    func cross_attempt_seeded_nets_no_third_sale(nets: Nets) async throws {
        let two = try Self.seeded(netA: nets.a, netB: nets.b)

        try await Self.thirdSwipe(two, over: two.funds(nets.token))

        #expect(two.rig.transport.sells.isEmpty)
    }

    @Test("A's token reading missing doesn't release what the last swipe's own readings hold", arguments: BToken.allCases)
    func cross_attempt_missing_a_token_keeps_the_last_swipes_refusal(token: BToken) async throws {
        let two = try Self.seeded(netA: 3_000_000, netB: 6_000_000)

        try await Self.thirdSwipe(two, over: two.funds(token, aToken: false))

        #expect(two.rig.transport.sells.isEmpty)
    }

    // MARK: Unknown readings

    @Test("A balance read that fails refuses the swipe and sells nothing")
    func cross_attempt_unreadable_balances_sell_nothing() async throws {
        let two = try Self.seeded(netA: 3_000_000, netB: 6_000_000)
        two.rig.transport.refreshError = WithdrawTransportError.saleUnproven

        try await Self.thirdSwipe(two, over: two.funds(.stale))

        #expect(two.rig.transport.sells.isEmpty)
        #expect(two.rig.transport.sends.isEmpty)
        #expect(two.rig.coordinator.state == .failed(.partiallyConverted))
    }
}
