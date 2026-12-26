//
//  WithdrawV2CreditLagHoldTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// The credit-lag hold through the coordinator and the store: which sales are kept, when a swipe is
/// held on them, and what a send leaves of them. The rule itself is `WithdrawCreditLagHoldTests`'s.
@MainActor
@Suite("Withdraw v2 credit-lag hold wiring")
struct WithdrawV2CreditLagHoldTests {

    typealias Sale = WithdrawCreditLagHold.Sale

    /// The wall clock in whole milliseconds, moved by `seconds`.
    private static func ms(_ rig: WithdrawRig, _ seconds: Int64 = 0) throws -> Int64 {
        try #require(WithdrawSubmissionStore.milliseconds(rig.wall.start)) + seconds * 1_000
    }

    /// A sale kept `secondsAgo` before the swipe: priced to deliver `expected`, from `before` Dollars.
    private static func sale(_ rig: WithdrawRig, id: String = "a", secondsAgo: Int64, before: UInt64?, expected: UInt64) throws -> Sale {
        Sale(id: id, finalizedAtMs: try ms(rig, -secondsAgo), dollarsBefore: before, expectedDelivered: expected)
    }

    private static func key(_ rig: WithdrawRig) -> String { "withdrawV2.sales.\(rig.userID.uuidString)" }

    // MARK: A swipe that sells

    @Test("A swipe that sells is held while the Dollars show less than a sale 30 s ago was priced to deliver, with no attempt kept")
    func hold_withNoKeptAttempt_showsTheTray() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        // $4.00 held then, $6.00 expected: the Dollars should now read $10.00, and still read $4.00.
        try #require(rig.store.saveSales([try Self.sale(rig, secondsAgo: 30, before: 4_000_000, expected: 6_000_000)]))
        try #require(rig.store.attempt == nil)

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.transport.sells.isEmpty)
        #expect(rig.store.attempt == nil)
    }

    @Test("The same swipe goes ahead when the Dollars show the credit, and the sale is then proven")
    func hold_creditShown_sells() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        // $0.00 held then, $4.00 expected: the Dollars read $4.00, which is what it was priced to deliver.
        try #require(rig.store.saveSales([try Self.sale(rig, secondsAgo: 30, before: 0, expected: 4_000_000)]))

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.succeeded)
        #expect(rig.transport.sells.count == 1)
    }

    @Test("A sale older than two minutes is deleted by the swipe that reads it, and doesn't hold it")
    func hold_oldSale_isDeleted() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        try #require(rig.store.saveSales([try Self.sale(rig, secondsAgo: 200, before: 4_000_000, expected: 6_000_000)]))

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.succeeded)
        #expect(!rig.store.sales().contains { $0.id == "a" })
    }

    @Test("A swipe that sells nothing is never held, whatever the sales say")
    func hold_swipeThatSellsNothing_isNotEvaluated() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        try #require(rig.store.saveSales([try Self.sale(rig, secondsAgo: 30, before: 20_000_000, expected: 6_000_000)]))

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.succeeded)
        #expect(rig.transport.sells.isEmpty)
    }

    @Test("A hold leaves the sales as the evaluation left them: the proven stay and the expired go")
    func hold_persistsTheEvaluation() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        try #require(rig.store.saveSales([
            try Self.sale(rig, id: "old", secondsAgo: 200, before: 4_000_000, expected: 1),
            try Self.sale(rig, id: "held", secondsAgo: 30, before: 4_000_000, expected: 6_000_000),
        ]))

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        try #require(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.store.sales().map(\.id) == ["held"])
    }

    @Test("An account whose sales can't be read signs, sells and sends nothing")
    func unreadableSales_areUnknown() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        rig.defaults.set(Data("not json".utf8), forKey: Self.key(rig))
        try #require(rig.store.isSalesUnreadable)

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.transport.events.isEmpty)
        #expect(rig.store.attempt == nil)
    }

    // MARK: Records

    @Test("A sale is kept when it reads back finalized, with the Dollars before it and what it was priced to deliver, and is proven by the send")
    func record_atFinalize_andProvenBySend() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        let leg = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: WithdrawFunds.mixed)

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        try #require(rig.succeeded)
        let swap = try #require(rig.transport.sells.first?.swapID)
        // Kept as it finalized, not read back from the attempt.
        try #require(rig.defaults.object(forKey: Self.key(rig)) != nil)
        let sales = rig.store.sales()
        #expect(sales == [Sale(
            id: swap.value.base64EncodedString(),
            finalizedAtMs: try Self.ms(rig),
            dollarsBefore: 4_000_000,
            expectedDelivered: leg.deliveredQuarks,
            isVoid: false,
            isProven: true
        )])
    }

    @Test("The sales outlive the attempt that made them")
    func record_survivesTheAttempt() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))
        try #require(rig.succeeded)
        try #require(rig.defaults.object(forKey: Self.key(rig)) != nil)
        let before = rig.store.sales()
        try #require(before.count == 1)

        if let attempt = rig.store.attempt { rig.store.remove(id: attempt.id) }

        #expect(rig.store.attempt == nil)
        #expect(rig.store.sales() == before)
    }

    /// A rig whose kept withdrawal made a sale that the server now reports finalized, over a ledger that
    /// already exists, so a record in it can only come from the swipe: the attempt seeds nothing.
    private static func keptFinalized(sales ledger: [Sale] = []) throws -> (rig: WithdrawRig, swapID: SwapId, deliveredQuarks: UInt64) {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixedDelivered])
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        let swapID = try #require(ids.swap)
        let leg = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: WithdrawFunds.mixed)
        var kept = try WithdrawFunds.kept(WithdrawFunds.mixed, startedAt: rig.wall.date)
        kept.sells = [.init(source: leg.source, quarks: leg.tokenQuarks, netQuarks: leg.deliveredQuarks, ids: ids, mayLand: true)]
        kept.keepReviewedFees()
        try #require(rig.store.saveSales(ledger))
        try #require(rig.defaults.object(forKey: key(rig)) != nil)
        try #require(rig.store.begin(kept, replacing: nil))
        rig.transport.serverStates[swapID] = .finalized
        rig.transport.pending = [PendingWithdrawSwap(
            swapID: swapID, state: .finalized, fundingIntentID: ids.fundingIntent,
            fromMint: try PublicKey(base58: WithdrawFunds.jeffy), toMint: .usdf,
            destinationOwner: nil, amountQuarks: leg.tokenQuarks, feeQuarks: 0
        )]
        return (rig, swapID, leg.deliveredQuarks)
    }

    @Test("A sale this device learns finalized on a later swipe is kept then, under its swap, with no Dollars before it")
    func record_whenASwipeFindsItFinalized() async throws {
        let (rig, swapID, delivered) = try Self.keptFinalized()

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixedDelivered))

        let sale = try #require(rig.store.sales().first { $0.id == swapID.value.base64EncodedString() })
        #expect(sale.finalizedAtMs == (try Self.ms(rig)))
        #expect(sale.dollarsBefore == nil)
        #expect(sale.expectedDelivered == delivered)
    }

    @Test("Two sales of one swipe run back to back: no hold is decided between them")
    func twoSales_oneSwipe_noHoldBetween() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.twoSells])
        rig.transport.funds = [WithdrawFunds.twoSells, WithdrawFunds.speckDelivered, WithdrawFunds.speckDelivered, WithdrawFunds.twoDelivered]

        await rig.submit(terms: try #require(WithdrawFunds.twoSells.reviewedTerms(plan: try WithdrawFunds.plan(WithdrawFunds.twoSells))))

        #expect(rig.transport.sells.count == 2)
        try #require(rig.defaults.object(forKey: Self.key(rig)) != nil)
        let sales = rig.store.sales()
        #expect(sales.count == 2)
        // Both name the Dollars the swipe read once, before its first sale.
        #expect(sales.map(\.dollarsBefore) == [0, 0])
    }

    // MARK: Records kept by the build before this one

    @Test("An account that never kept sales reads them from its attempt's finished sells, and keeps them when the attempt goes")
    func migration_seedsFromTheAttempt() throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        let finished = rig.wall.start.addingTimeInterval(-30)
        var kept = try WithdrawFunds.kept(WithdrawFunds.mixed, startedAt: rig.wall.date)
        kept.sells = [
            .init(source: WithdrawFunds.jeffy, quarks: 6, netQuarks: 5_000_000, ids: ids, mayLand: true, finalizedAt: finished, dollarsBefore: 4_000_000, heldBefore: 9),
            // A sell that never finalized isn't a sale.
            .init(source: WithdrawFunds.speck, quarks: 1, netQuarks: 1, ids: .generate(), mayLand: true),
        ]
        try #require(rig.store.begin(kept, replacing: nil))
        let expected = [Sale(id: ids.swapID.base64EncodedString(), finalizedAtMs: try Self.ms(rig, -30), dollarsBefore: 4_000_000, expectedDelivered: 5_000_000)]
        try #require(rig.defaults.object(forKey: Self.key(rig)) == nil)

        #expect(rig.store.sales() == expected)

        rig.store.remove(id: kept.id)
        #expect(rig.store.attempt == nil)
        #expect(rig.store.sales() == expected)
        #expect(rig.defaults.object(forKey: Self.key(rig)) != nil)
    }

    @Test("A sale the installed build kept, with no token balance from before it, is held like any other")
    func installedRecord_withoutHeldBefore_holds() throws {
        // `hold_ios_kept_sale_without_held_before`: the sale finalized 9 s ago with Dollars 4,000,000 before
        // it and 5,000,000 priced, and Dollars still read 4,000,000, so 9,000,000 are expected and not shown.
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        let finalized = rig.wall.start.addingTimeInterval(-9).timeIntervalSinceReferenceDate
        let stored = """
        {"source":"speck","quarks":6000000,"netQuarks":5000000,\
        "ids":{"swapID":"AQID","fundingIntentID":"BAUG"},\
        "mayLand":true,"finalizedAt":\(finalized),"dollarsBefore":4000000}
        """
        var kept = try WithdrawFunds.kept(WithdrawFunds.mixed, startedAt: rig.wall.date)
        kept.sells = [try JSONDecoder().decode(WithdrawSubmissionStore.KeptSell.self, from: Data(stored.utf8))]
        try #require(rig.store.begin(kept, replacing: nil))

        let evaluation = WithdrawCreditLagHold.evaluate(rig.store.sales(), nowMs: try Self.ms(rig, 0), dollars: 4_000_000, swipeSells: true)

        #expect(evaluation.outcome == .hold)
        #expect(evaluation.expectedDollars == 9_000_000)
        #expect(evaluation.ages.values.map { $0 } == [9_000])
    }

    @Test("A finalized time is floored to whole milliseconds")
    func milliseconds_floorsTheTime() {
        #expect(WithdrawSubmissionStore.milliseconds(Date(timeIntervalSince1970: 1_800_000_000.9996)) == 1_800_000_000_999)
        #expect(WithdrawSubmissionStore.milliseconds(Date(timeIntervalSince1970: .infinity)) == nil)
    }
}
