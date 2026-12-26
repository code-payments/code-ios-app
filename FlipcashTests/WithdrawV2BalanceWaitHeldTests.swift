//
//  WithdrawV2BalanceWaitHeldTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// What the wait after the sales sends: the Dollars held once every sale finished, up to the send the
/// review approved. Cases of `test-vectors/withdraw-v2-balance-wait.json`, over the figures this
/// suite's fake market prices.
@MainActor
@Suite("Withdraw v2 balance wait: what is held")
struct WithdrawV2BalanceWaitHeldTests {

    private static let interval = Duration.milliseconds(7)

    /// A rig one `submit(plan)` from reading the balances after a finalized sale of Jeffy.
    @MainActor
    struct Held {
        let rig: WithdrawRig
        let plan: WithdrawPricedPlan
        /// The send the review approved, in USDF quarks.
        let send: UInt64
        /// What the one sale was priced to deliver.
        let delivered: UInt64
        private let jeffyLeft: UInt64
        private let first: [WithdrawEntryFunds]

        init(rig: WithdrawRig, plan: WithdrawPricedPlan, approved: WithdrawPricedPlan, jeffyLeft: UInt64, first: [WithdrawEntryFunds]) throws {
            self.rig = rig
            self.plan = plan
            self.jeffyLeft = jeffyLeft
            self.first = first
            send = approved.sendQuarks
            delivered = try #require(approved.legs.first { $0.conversion }).deliveredQuarks
        }

        /// The balances once the sale's debit shows and `dollars` USDF quarks of Dollars do.
        func read(dollars: UInt64) -> WithdrawEntryFunds {
            WithdrawFunds.usd(dollars: dollars, tokens: [(WithdrawFunds.jeffy, jeffyLeft)])
        }

        /// Answers the balance reads after the sale is proven with `dollars`, the last one for good.
        func answer(_ dollars: [UInt64]) {
            rig.transport.funds = first + dollars.map(read(dollars:))
        }

        var readsBefore: Int { first.count }
    }

    @MainActor
    static func setup(
        _ path: WithdrawV2BalanceWaitTests.Path,
        dollars: Int64,
        amountMicros: Int64,
        balanceChecks: Int = 4
    ) async throws -> Held {
        switch path {
        case .fresh:
            let funds = WithdrawFunds.usd(dollars: dollars, others: [(WithdrawFunds.jeffy, 20_000_000)])
            let rig = WithdrawRig(funds: [funds], balanceChecks: balanceChecks, balanceInterval: interval)
            let plan = try WithdrawFunds.plan(funds, amountMicros)
            let sold = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: funds, amountMicros).tokenQuarks
            return try Held(rig: rig, plan: plan, approved: plan, jeffyLeft: (funds.holdings[WithdrawFunds.jeffy] ?? 0) - sold, first: [funds])
        case .kept:
            let funds = WithdrawFunds.usd(dollars: dollars, others: [(WithdrawFunds.jeffy, 9_000_000)])
            let sold = WithdrawFunds.settled(funds, amountMicros)
            // A first swipe sells Jeffy, and the sale is never proven in time.
            let first = WithdrawRig(funds: [funds])
            first.transport.unprovenChecks = .max
            let approved = try WithdrawFunds.plan(funds, amountMicros)
            await first.submit(approved)
            try #require(first.coordinator.state == .failed(.partiallyConverted))
            try #require(first.transport.sells.count == 1)

            let rig = WithdrawRig(funds: [sold], sharing: first, balanceChecks: balanceChecks, balanceInterval: interval)
            rig.transport.serverStates = first.transport.serverStates
            // The send is the first review's, which the kept attempt holds; the later swipe's own plan sells the
            // few quarks the fake market's fee left short.
            return try Held(rig: rig, plan: try WithdrawFunds.plan(sold, amountMicros), approved: approved, jeffyLeft: sold.holdings[WithdrawFunds.jeffy] ?? 0, first: [])
        }
    }

    private static func figures(_ path: WithdrawV2BalanceWaitTests.Path) -> (dollars: Int64, amount: Int64) {
        path == .fresh ? (4_000_000, 10_000_000) : (1_000_000, 5_000_000)
    }

    // MARK: Sending what is held

    @Test("A wait that ends short by under 1% of the estimate sends the Dollars held, and keeps the approved send", arguments: WithdrawV2BalanceWaitTests.Path.allCases)
    func balance_wait_ends_short_within_one_percent_sends_what_is_held(path: WithdrawV2BalanceWaitTests.Path) async throws {
        let f = Self.figures(path)
        let s = try await Self.setup(path, dollars: f.dollars, amountMicros: f.amount)
        let held = s.send - (path == .fresh ? 40_000 : 30_000)
        s.answer([held])

        await s.rig.submit(s.plan)

        #expect(s.rig.succeeded)
        #expect(s.rig.transport.sends.count == 1)
        #expect(s.rig.transport.sentQuarks == [held])
        #expect(s.rig.transport.sells.count == (path == .fresh ? 1 : 0))
        #expect(s.rig.transport.proofs.count == s.readsBefore + 1 + 4)
        #expect(s.rig.balanceSleeps.all == Array(repeating: Self.interval, count: 4))
        // B9: the authorization still holds the send the review approved, and the lower one is kept in
        // its own field before the call that signs it.
        #expect(s.rig.transport.sentApprovedQuarks == [s.send])
        #expect(s.rig.transport.keptSendAtCall == [held])
        #expect(s.rig.transport.idsKeptBeforeCalls)
    }

    /// One first read after the proof: how far under the send it is, and what follows.
    struct Reading: CustomTestStringConvertible, Sendable {
        let under: UInt64
        let reads: [UInt64]
        let sleeps: Int
        let signedUnder: UInt64
        let testDescription: String
    }

    nonisolated static let readings: [Reading] = [
        Reading(under: 0, reads: [0], sleeps: 0, signedUnder: 0, testDescription: "exactly the send"),
        Reading(under: 5_000, reads: [5_000], sleeps: 0, signedUnder: 5_000, testDescription: "exactly the slack under the send: sends what is held"),
        Reading(under: 5_001, reads: [5_001, 0], sleeps: 1, signedUnder: 0, testDescription: "one quark past the slack: reads again"),
    ]

    @Test("The wait is for the send, not the amount entered, and the slack ends it without lifting the send", arguments: readings, WithdrawV2BalanceWaitTests.Path.allCases)
    func balance_wait_need_is_the_send_not_the_amount_entered(reading: Reading, path: WithdrawV2BalanceWaitTests.Path) async throws {
        let f = Self.figures(path)
        let s = try await Self.setup(path, dollars: f.dollars, amountMicros: f.amount)
        s.answer(reading.reads.map { s.send - $0 })

        await s.rig.submit(s.plan)

        #expect(s.rig.succeeded)
        #expect(s.rig.transport.sends.count == 1)
        #expect(s.rig.balanceSleeps.all.count == reading.sleeps)
        #expect(s.rig.transport.sentQuarks == [s.send - reading.signedUnder], "The send signs what is held, never the target")
        #expect(s.rig.transport.sells.count == (path == .fresh ? 1 : 0))
    }

    // MARK: Slack

    // Fresh only: a kept sale that small is proven by a swipe whose review sells nothing more, and this
    // fake market's planner, given the Dollars that sale left, sells the shortfall again. The kept
    // variants are the Core vectors (`WithdrawFinishTests`, `WithdrawInterruptedSwipeTests`).
    @Test("A sale of 10,000 quarks or less leaves no slack: a read one quark under the send keeps the wait going", arguments: [WithdrawV2BalanceWaitTests.Path.fresh])
    func balance_wait_small_sale_has_no_slack(path: WithdrawV2BalanceWaitTests.Path) async throws {
        // Dollars that need only a sliver of Jeffy to cover the amount.
        let f: (dollars: Int64, amount: Int64) = path == .fresh ? (9_990_000, 10_000_000) : (4_990_000, 5_000_000)
        let s = try await Self.setup(path, dollars: f.dollars, amountMicros: f.amount)
        try #require(s.delivered <= 10_000, "this case is a sale priced to deliver at most 10,000 quarks")
        s.answer([s.send - 1, s.send])

        await s.rig.submit(s.plan)

        #expect(s.rig.succeeded)
        #expect(s.rig.balanceSleeps.all.count == 1)
        #expect(s.rig.transport.sentQuarks == [s.send])
    }

    @Test("Inside the slack but past 1% of the net reviewed, the read is short and the wait goes on", arguments: [WithdrawV2BalanceWaitTests.Path.fresh])
    func balance_wait_inside_the_slack_past_one_percent_keeps_reading(path: WithdrawV2BalanceWaitTests.Path) async throws {
        let f: (dollars: Int64, amount: Int64) = path == .fresh ? (100_000, 500_000) : (300_000, 600_000)
        let s = try await Self.setup(path, dollars: f.dollars, amountMicros: f.amount)
        // The net reviewed: the send less the flat fee. The least B7's 1% allows is 99% of it.
        let net = s.send - 250_000
        let least = (net * 99 + 99) / 100
        let second = s.send - (net - least)
        s.answer([s.send - 4_000, second])

        await s.rig.submit(s.plan)

        #expect(s.rig.succeeded)
        #expect(s.rig.balanceSleeps.all.count == 1)
        #expect(s.rig.transport.sentQuarks == [second])
    }

    // MARK: Budget

    @Test("The wait runs at its whole length, 20 sleeps for 21 reads, then ends as it did before", arguments: WithdrawV2BalanceWaitTests.Path.allCases)
    func balance_wait_ends_after_its_checks(path: WithdrawV2BalanceWaitTests.Path) async throws {
        let f = Self.figures(path)
        let s = try await Self.setup(path, dollars: f.dollars, amountMicros: f.amount, balanceChecks: 20)
        // Far under the send: no slack and no 1% reaches it.
        s.answer([s.send / 2])

        await s.rig.submit(s.plan)

        #expect(s.rig.coordinator.state == .failed(.partiallyConverted))
        #expect(s.rig.transport.sends.isEmpty)
        #expect(s.rig.transport.proofs.count == s.readsBefore + 1 + 20)
        #expect(s.rig.balanceSleeps.all.count == 20)
    }
}
