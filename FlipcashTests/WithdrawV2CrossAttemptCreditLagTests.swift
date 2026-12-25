//
//  WithdrawV2CrossAttemptCreditLagTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// The credit-lag refusal reads only the last attempt's sells. These run a swipe that sells token B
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

    @Test("Dollars that show A's credit cover the largest amount a conversion may grow to, so no third sale is planned", arguments: BToken.allCases)
    func cross_attempt_a_credit_covers_the_approved_amount(token: BToken) async throws {
        let two = try await Self.twoSwipes(amountB: 8_000_000)

        try await Self.thirdSwipe(two, over: two.funds(token))

        // The Dollars A paid already cover what the first review approved, so the swipe sends them.
        #expect(two.rig.transport.sells.count == 2)
        #expect(two.rig.transport.sends.count == 1)
        #expect(two.rig.succeeded)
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

    private static func sell(
        dollarsBefore: UInt64?,
        heldBefore: UInt64?,
        net: UInt64 = 5_000_000,
        quarks: UInt64 = 6_000_000
    ) -> WithdrawSubmissionStore.Converted {
        let sell = KeptSell(
            source: jeffy, quarks: quarks, netQuarks: net, ids: .generate(), mayLand: true,
            finalizedAt: Date(timeIntervalSinceReferenceDate: 1_000_000), dollarsBefore: dollarsBefore, heldBefore: heldBefore, attemptID: UUID()
        )
        return .init(approved: .init(currency: "usd", amountMicros: 1, amountQuarks: 1), sells: [sell])
    }

    private static let soon = Date(timeIntervalSinceReferenceDate: 1_000_001)

    @Test("A sale kept without its Dollars reading releases")
    func unknown_dollars_reading_releases() {
        #expect(!Self.sell(dollarsBefore: nil, heldBefore: 20_000_000).creditMayLag(dollars: 4_000_000, held: { _ in 14_000_000 }, at: Self.soon))
    }

    @Test("A sale kept without its token reading releases")
    func unknown_token_reading_releases() {
        #expect(!Self.sell(dollarsBefore: 4_000_000, heldBefore: nil).creditMayLag(dollars: 4_000_000, held: { _ in 14_000_000 }, at: Self.soon))
    }

    @Test("A Dollars balance that reads as missing (zero) over a nonzero reading releases")
    func missing_dollars_balance_releases() {
        #expect(!Self.sell(dollarsBefore: 4_000_000, heldBefore: 20_000_000).creditMayLag(dollars: 0, held: { _ in 14_000_000 }, at: Self.soon))
    }

    @Test("A token balance that reads as missing (zero) after a partial sale releases")
    func missing_token_balance_releases() {
        #expect(!Self.sell(dollarsBefore: 4_000_000, heldBefore: 20_000_000).creditMayLag(dollars: 4_000_000, held: { _ in 0 }, at: Self.soon))
    }

    // MARK: One token sold in two attempts

    /// Jeffy sold by two attempts that started from the same Dollars: the older for 6M quarks (net
    /// 5M) from 20M held, the latest for 3M (net 4M) from `latestHeldBefore`, 9 s before `soon`.
    private static func jeffyTwice(latestHeldBefore: UInt64) -> WithdrawSubmissionStore.Converted {
        let older = KeptSell(
            source: jeffy, quarks: 6_000_000, netQuarks: 5_000_000, ids: .generate(), mayLand: true,
            finalizedAt: Date(timeIntervalSinceReferenceDate: 999_990), dollarsBefore: dollars0, heldBefore: 20_000_000, attemptID: UUID()
        )
        let latest = KeptSell(
            source: jeffy, quarks: 3_000_000, netQuarks: 4_000_000, ids: .generate(), mayLand: true,
            finalizedAt: Date(timeIntervalSinceReferenceDate: 999_992), dollarsBefore: dollars0, heldBefore: latestHeldBefore, attemptID: UUID()
        )
        return .init(approved: .init(currency: "usd", amountMicros: 1, amountQuarks: 1), sells: [older, latest])
    }

    @Test("A token sold in two attempts is held by its latest sale's reading, though the older sale's no longer matches")
    func token_sold_twice_is_held_by_its_latest_sale() {
        // The latest sale's own credit shows (4M + 4M), the older's (5M) doesn't, and Jeffy stands
        // at what the latest sale left (14M - 3M). The older sale's reading (20M, or 14M) is long past.
        let two = Self.jeffyTwice(latestHeldBefore: 14_000_000)

        #expect(two.creditMayLag(dollars: 8_000_000, held: { _ in 11_000_000 }, at: Self.soon))
    }

    @Test("A token sold in two attempts releases when its latest sale's reading doesn't match, though the older sale's does")
    func token_sold_twice_releases_when_its_latest_sale_no_longer_matches() {
        // Jeffy was topped up between the attempts, so the latest sale started from 25M. It now
        // reads 14M, which the older sale's reading allows (20M - 6M) and the latest's doesn't.
        let two = Self.jeffyTwice(latestHeldBefore: 25_000_000)

        #expect(!two.creditMayLag(dollars: 8_000_000, held: { _ in 14_000_000 }, at: Self.soon))
    }

    // MARK: Sells kept without an attempt id

    /// Speck and Jeffy sold from the same Dollars: Speck (net 5M) first, Jeffy (net 4M) last, both
    /// debited as sold. `attemptIDs` names the attempt of each, or nil for a sell kept before it was
    /// recorded.
    private static func twoSells(attemptIDs: (UUID?, UUID?)) -> WithdrawSubmissionStore.Converted {
        let first = KeptSell(
            source: speck, quarks: 6_000_000, netQuarks: 5_000_000, ids: .generate(), mayLand: true,
            finalizedAt: Date(timeIntervalSinceReferenceDate: 999_990), dollarsBefore: dollars0, heldBefore: 20_000_000, attemptID: attemptIDs.0
        )
        let last = KeptSell(
            source: jeffy, quarks: 3_000_000, netQuarks: 4_000_000, ids: .generate(), mayLand: true,
            finalizedAt: Date(timeIntervalSinceReferenceDate: 999_992), dollarsBefore: dollars0, heldBefore: 14_000_000, attemptID: attemptIDs.1
        )
        return .init(approved: .init(currency: "usd", amountMicros: 1, amountQuarks: 1), sells: [first, last])
    }

    /// Where each token stands once both sells are debited.
    private static let debitedBoth: (String) -> UInt64 = { $0 == speck ? 14_000_000 : 11_000_000 }

    @Test("A sale kept without an attempt id stands alone, so another sale from the same Dollars isn't counted with it")
    func sell_without_an_attempt_id_stands_alone() {
        let two = Self.twoSells(attemptIDs: (nil, nil))

        // The last sale's own credit shows (4M + 4M), the first's (5M) doesn't. Counted together
        // they'd still owe the first's credit; alone the last one has been paid.
        #expect(!two.creditMayLag(dollars: 8_000_000, held: Self.debitedBoth, at: Self.soon))
    }

    @Test("The same readings hold when the sales are kept under two attempts")
    func the_same_sells_with_attempt_ids_are_counted_together() {
        let two = Self.twoSells(attemptIDs: (UUID(), UUID()))

        #expect(two.creditMayLag(dollars: 8_000_000, held: Self.debitedBoth, at: Self.soon))
    }
}
