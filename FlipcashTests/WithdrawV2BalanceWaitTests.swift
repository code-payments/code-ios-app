//
//  WithdrawV2BalanceWaitTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// A sale read back finalized under its exact terms can still be ahead of the balances that show its
/// Dollars. The test names are the cases of `test-vectors/withdraw-v2-balance-wait.json`.
@MainActor
@Suite("Withdraw v2 balance wait")
struct WithdrawV2BalanceWaitTests {

    private static let interval = Duration.milliseconds(7)

    /// Where the sale the wait follows was made.
    enum Path: CaseIterable, CustomTestStringConvertible {
        /// By this swipe, then proven by step 5.
        case fresh
        /// By an earlier swipe the account kept, then proven by the next one.
        case kept

        var testDescription: String {
            switch self {
            case .fresh: "this swipe's sale"
            case .kept: "a kept sale"
            }
        }
    }

    /// A rig one `submit(plan)` from reading the balances after a finalized sale of Jeffy.
    @MainActor
    struct Setup {
        let rig: WithdrawRig
        let plan: WithdrawPricedPlan
        /// The same withdrawal reviewed again once the sale's Dollars show.
        let laterPlan: WithdrawPricedPlan
        /// The debit shows, the Dollars the sale pays do not.
        let short: WithdrawEntryFunds
        /// The same withdrawal reviewed over ``short``: the Jeffy left would be sold again.
        let reviewedShort: WithdrawPricedPlan
        /// The Dollars show too: exactly what the withdrawal needs.
        let covered: WithdrawEntryFunds
        /// Reads the coordinator makes before the proven one.
        let readsBefore: Int
        /// Sells this rig's own transport sees.
        let sells: Int
        private let first: [WithdrawEntryFunds]

        init(rig: WithdrawRig, plan: WithdrawPricedPlan, laterPlan: WithdrawPricedPlan, short: WithdrawEntryFunds, reviewedShort: WithdrawPricedPlan, covered: WithdrawEntryFunds, first: [WithdrawEntryFunds], sells: Int) {
            self.rig = rig
            self.plan = plan
            self.laterPlan = laterPlan
            self.short = short
            self.reviewedShort = reviewedShort
            self.covered = covered
            self.first = first
            readsBefore = first.count
            self.sells = sells
        }

        /// Answers the balance reads after the sale is proven with `reads`, the last one for good.
        func answer(_ reads: [WithdrawEntryFunds]) {
            rig.transport.funds = first + reads
        }
    }

    static func setup(
        _ path: Path,
        balanceChecks: Int = 4,
        balanceInterval: Duration = interval,
        parks: Bool = false
    ) async throws -> Setup {
        switch path {
        case .fresh:
            let funds = WithdrawFunds.mixed
            let rig = WithdrawRig(funds: [funds], balanceChecks: balanceChecks, balanceInterval: balanceInterval, parksBalanceSleeps: parks)
            // The sale's debit shows and its Dollars don't: what is left of the Jeffy is still held.
            let sold = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: funds).tokenQuarks
            let left = (funds.holdings[WithdrawFunds.jeffy] ?? 0) - sold
            let debited = WithdrawFunds.usd(dollars: 4_000_000, tokens: [(WithdrawFunds.jeffy, left)])
            return Setup(
                rig: rig,
                plan: try WithdrawFunds.plan(funds),
                // A $10.00 review sells Jeffy for the $6.00 the Dollars were short, which delivers $5.94: a later swipe
                // over what then shows is sized to the $9.94 it holds, and sells nothing.
                laterPlan: try WithdrawFunds.plan(WithdrawFunds.mixedDelivered, WithdrawFunds.mixedDeliveredAmount),
                short: debited,
                reviewedShort: try WithdrawFunds.plan(debited),
                covered: WithdrawFunds.mixedDelivered,
                first: [funds],
                sells: 1
            )
        case .kept:
            let funds = WithdrawFunds.usd(dollars: 1_000_000, others: [(WithdrawFunds.jeffy, 9_000_000)])
            let sold = WithdrawFunds.settled(funds, 5_000_000)
            // A first swipe sells Jeffy, and the sale is never proven in time.
            let first = WithdrawRig(funds: [funds])
            first.transport.unprovenChecks = .max
            await first.submit(try WithdrawFunds.plan(funds, 5_000_000))
            try #require(first.coordinator.state == .failed(.partiallyConverted))
            try #require(first.transport.sells.count == 1)

            let rig = WithdrawRig(
                funds: [sold],
                sharing: first,
                balanceChecks: balanceChecks,
                balanceInterval: balanceInterval,
                parksBalanceSleeps: parks
            )
            rig.transport.serverStates = first.transport.serverStates
            let jeffy = sold.holdings[WithdrawFunds.jeffy] ?? 0
            let debited = WithdrawFunds.usd(dollars: 1_000_000, tokens: [(WithdrawFunds.jeffy, jeffy)])
            return Setup(
                rig: rig,
                plan: try WithdrawFunds.plan(sold, 5_000_000),
                laterPlan: try WithdrawFunds.plan(sold, 5_000_000),
                short: debited,
                reviewedShort: try WithdrawFunds.plan(debited, 5_000_000),
                covered: sold,
                first: [],
                sells: 0
            )
        }
    }

    /// `funds` with only the quote different, which no wait can fix.
    private static func requoted(_ funds: WithdrawEntryFunds, currency: CurrencyCode = .usd, fx: Decimal = 1, feeQuarks: UInt64 = 250_000) -> WithdrawEntryFunds {
        WithdrawEntryFunds(
            currency: currency,
            rate: Rate(fx: fx, currency: currency),
            dollarsQuarks: funds.holdings[WithdrawEntryFunds.dollarsID] ?? 0,
            sources: [],
            feeMicros: Int64(feeQuarks),
            fee: TokenAmount(quarks: feeQuarks, mint: .usdf),
            holdings: funds.holdings
        )
    }

    private func sale(of rig: WithdrawRig) throws -> [WithdrawSale] {
        let sold = try #require(rig.transport.sells.first)
        return [WithdrawSale(
            swapID: sold.swapID,
            fundingIntentID: sold.fundingIntentID,
            source: try PublicKey(base58: sold.source),
            quarks: sold.quarks
        )]
    }

    // MARK: Defaults

    @Test("The delivery and balance reads default to 20 checks, a second apart")
    func balance_wait_defaults() {
        let timing = WithdrawSubmissionCoordinator.Timing()
        #expect(timing.deliveryChecks == 20)
        #expect(timing.deliveryInterval == .seconds(1))
        #expect(timing.balanceChecks == 20)
        #expect(timing.balanceInterval == .seconds(1))
    }

    // MARK: Waiting

    @Test("Dollars that are short once the sale is proven are read again, and one send follows when they show", arguments: Path.allCases)
    func balance_wait_short_then_covered_one_send(path: Path) async throws {
        let s = try await Self.setup(path)
        s.answer([s.short, s.short, s.covered])

        await s.rig.submit(s.plan)

        #expect(s.rig.succeeded)
        #expect(s.rig.transport.sends.count == 1)
        #expect(s.rig.transport.sells.count == s.sells)
        #expect(s.rig.transport.moneyCalls == (s.sells == 1 ? ["sell jeffy", "send"] : ["send"]))
        #expect(s.rig.balanceSleeps.all == [Self.interval, Self.interval])
        // Every read repeats the proof of the sale, and none stands in for it.
        let proofs = s.rig.transport.proofs
        #expect(proofs.count == s.readsBefore + 3)
        let proven = proofs.dropFirst(s.readsBefore).map(\.sales)
        #expect(proven.allSatisfy { !$0.isEmpty && $0 == proven.first })
        if path == .fresh { #expect(proven.first == (try sale(of: s.rig))) }
        let sent = try #require(s.rig.transport.sends.first)
        #expect(!s.rig.transport.sells.contains { $0.swapID == sent.swapID || $0.fundingIntentID == sent.fundingIntentID })
        #expect(s.rig.transport.idsKeptBeforeCalls)
    }

    @Test("Dollars that stay short end as they do today after the checks, with nothing sent or sold again", arguments: Path.allCases)
    func balance_wait_short_throughout_existing_outcome_no_send(path: Path) async throws {
        let s = try await Self.setup(path, balanceChecks: 4)
        s.answer([s.short])

        await s.rig.submit(s.plan)

        #expect(s.rig.coordinator.state == .failed(.partiallyConverted))
        #expect(s.rig.transport.sends.isEmpty)
        #expect(s.rig.transport.sells.count == s.sells)
        #expect(s.rig.transport.proofs.count == s.readsBefore + 1 + 4)
        #expect(s.rig.balanceSleeps.all == Array(repeating: Self.interval, count: 4))

        // The account keeps the sale, so another swipe doesn't sell again.
        s.rig.transport.funds = [s.covered]
        await s.rig.submit(s.laterPlan)
        #expect(s.rig.transport.sells.count == s.sells)
        #expect(s.rig.transport.sends.count == 1)
        #expect(s.rig.succeeded)
    }

    @Test("Two sales are proven together, and the wait ends once both show")
    func balance_wait_two_sales() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.twoSells], balanceInterval: Self.interval)
        rig.transport.funds = [WithdrawFunds.twoSells, WithdrawFunds.speckDelivered, WithdrawFunds.speckDelivered, WithdrawFunds.twoDelivered]

        await rig.submit(terms: try #require(WithdrawFunds.twoSells.reviewedTerms(plan: try WithdrawFunds.plan(WithdrawFunds.twoSells))))

        #expect(rig.succeeded)
        #expect(rig.transport.moneyCalls == ["sell speck", "sell jeffy", "send"])
        #expect(rig.transport.sends.count == 1)
        #expect(rig.balanceSleeps.all == [Self.interval, Self.interval])
        let proofs = rig.transport.proofs
        #expect(proofs.count == 4)
        #expect(proofs.dropFirst().allSatisfy { $0.sales.count == 2 })
        #expect(rig.transport.idsKeptBeforeCalls)
    }

    // MARK: Stopping

    @Test("Signing out during the wait ends it at once with nothing sent", arguments: Path.allCases)
    func balance_wait_logout_stops(path: Path) async throws {
        let s = try await Self.setup(path, parks: true)
        s.answer([s.short])
        let running = Task { await s.rig.submit(s.plan) }
        try await WithdrawRig.until { !s.rig.balanceSleeps.all.isEmpty }
        let reads = s.rig.transport.proofs.count
        let state = s.rig.coordinator.state
        let kept = s.rig.store.attempt
        var drawn: [WithdrawSubmissionState] = []
        s.rig.coordinator.onStateChange = { drawn.append($0) }

        // The session behind the transport is signed out, whatever the coordinator hears.
        s.rig.transport.accountsError = WithdrawTransportError.signedOut
        s.rig.balanceSleeps.release()
        await running.value

        #expect(s.rig.transport.proofs.count == reads + 1)
        #expect(s.rig.transport.sends.isEmpty)
        #expect(s.rig.balanceSleeps.all.count == 1)
        // The session is gone: nothing is drawn, kept as failed or reported.
        #expect(drawn.isEmpty)
        #expect(s.rig.coordinator.state == state)
        // Equal to what the wait found, so not marked failed here either.
        #expect(s.rig.store.attempt == kept)
        #expect(s.rig.store.attempt?.failed == kept?.failed)
        #expect(s.rig.transport.reports.isEmpty)
        #expect(s.rig.transport.tracked.isEmpty)
    }

    @Test("Stopping the coordinator while a balance read is in flight ends the wait without another sleep")
    func balance_wait_stop_mid_read_no_more_sleeps() async throws {
        let s = try await Self.setup(.fresh, parks: true)
        s.answer([s.short, s.short, s.covered])
        let running = Task { await s.rig.submit(s.plan) }
        try await WithdrawRig.until { !s.rig.balanceSleeps.all.isEmpty }
        // The next read is in flight when the account switches.
        s.rig.transport.holdRefresh = true
        s.rig.balanceSleeps.release()
        try await WithdrawRig.until { s.rig.transport.heldRefresh != nil }
        let reads = s.rig.transport.proofs.count

        s.rig.coordinator.stop()
        s.rig.transport.heldRefresh?.resume()
        await running.value

        #expect(s.rig.transport.proofs.count == reads)
        #expect(s.rig.balanceSleeps.all.count == 1, "A read that ended in cancellation is not retried after a sleep")
        #expect(s.rig.transport.sends.isEmpty)
    }

    @Test("Short reads and failed proofs spend one budget: the wait reads at most balance_checks + 1 times")
    func balance_wait_shared_budget() async throws {
        let s = try await Self.setup(.fresh, balanceChecks: 4)
        s.answer([s.short])
        // After the first read, proofs fail at every other read.
        let first = s.readsBefore
        s.rig.transport.failProofsAt = [first + 1, first + 3]

        await s.rig.submit(s.plan)

        #expect(s.rig.coordinator.state == .failed(.partiallyConverted))
        #expect(s.rig.transport.sends.isEmpty)
        #expect(s.rig.transport.proofs.count - first == 5)
        #expect(s.rig.transport.sells.count == 1)
    }

    @Test("Stopping the coordinator during the wait reads and sends nothing more, and the next session sends once")
    func balance_wait_account_switch_stops() async throws {
        let s = try await Self.setup(.fresh, parks: true)
        s.answer([s.short, s.covered])
        let running = Task { await s.rig.submit(s.plan) }
        try await WithdrawRig.until { !s.rig.balanceSleeps.all.isEmpty }
        let events = s.rig.transport.events
        let reads = s.rig.transport.proofs.count
        var drawn = 0
        s.rig.coordinator.onStateChange = { _ in drawn += 1 }

        s.rig.coordinator.stop()
        await running.value
        s.rig.balanceSleeps.release()
        await s.rig.coordinator.checkStatus()
        await s.rig.coordinator.resume()
        await s.rig.coordinator.reconcile()

        #expect(s.rig.transport.proofs.count == reads)
        #expect(s.rig.transport.events == events)
        #expect(s.rig.transport.sends.isEmpty)
        #expect(drawn == 0)

        // A same-account sign-in finds the kept sale, and sells nothing.
        let next = WithdrawRig(funds: [s.covered], sharing: s.rig)
        next.transport.serverStates = s.rig.transport.serverStates
        await next.submit(s.laterPlan)
        #expect(next.transport.moneyCalls == ["send"])
        #expect(next.succeeded)
    }

    // MARK: Resuming

    @Test("Reading the withdrawal back during the wait draws nothing, and the run sells nothing more and sends once")
    func balance_wait_resume_no_resell_no_double_submit() async throws {
        let s = try await Self.setup(.fresh, parks: true)
        s.answer([s.short, s.covered])
        let running = Task { await s.rig.submit(s.plan) }
        try await WithdrawRig.until { !s.rig.balanceSleeps.all.isEmpty }
        let state = s.rig.coordinator.state
        let money = s.rig.transport.moneyCalls
        #expect(s.rig.store.attempt?.send == nil, "No send ids are kept until the wait ends")
        var drawn: [WithdrawSubmissionState] = []
        s.rig.coordinator.onStateChange = { drawn.append($0) }

        await s.rig.coordinator.checkStatus()
        await s.rig.coordinator.resume()
        await s.rig.coordinator.reconcile()

        #expect(s.rig.coordinator.state == state)
        #expect(drawn.isEmpty, "No failure screen is drawn while the run still waits")
        #expect(s.rig.transport.moneyCalls == money)
        #expect(s.rig.transport.sends.isEmpty)

        s.rig.balanceSleeps.release()
        await running.value

        #expect(s.rig.succeeded)
        #expect(s.rig.transport.moneyCalls == ["sell jeffy", "send"])
        #expect(s.rig.transport.sells.count == 1)
        #expect(s.rig.transport.sends.count == 1)
        // Another swipe on the settled withdrawal sells nothing.
        await s.rig.submit(s.laterPlan)
        #expect(s.rig.transport.sells.count == 1)
    }

    // MARK: Proof

    @Test("A balance that rises without the sale proven never funds a send", arguments: Path.allCases)
    func balance_wait_rise_without_proof_never_funds(path: Path) async throws {
        let s = try await Self.setup(path, parks: true)
        s.answer([s.short, s.covered])
        let running = Task { await s.rig.submit(s.plan) }
        try await WithdrawRig.until { !s.rig.balanceSleeps.all.isEmpty }

        // From here the server no longer shows the sale finalized, and the balance has risen.
        s.rig.transport.unprovenChecks = .max
        s.rig.balanceSleeps.release()
        await running.value

        #expect(s.rig.transport.sends.isEmpty)
        #expect(s.rig.coordinator.state == .failed(.partiallyConverted))
        #expect(s.rig.transport.sells.count == s.sells)
    }

    @Test("A balance that was never proven to follow the sale funds nothing, however high it reads")
    func balance_wait_rise_without_proof_never_funds_unproven() async throws {
        let s = try await Self.setup(.fresh)
        s.rig.transport.unprovenChecks = .max
        s.answer([s.covered])

        await s.rig.submit(s.plan)

        #expect(s.rig.transport.sends.isEmpty)
        #expect(s.rig.coordinator.state == .failed(.partiallyConverted))
        #expect(s.rig.balanceSleeps.all.isEmpty, "Nothing was proven, so no balance wait began")
    }

    // MARK: Shortages a wait can't fix

    @Test("A shortage from a new fee, rate or currency ends at once, without the wait", arguments: [
        Quote.fee, .fx, .currency,
    ], Path.allCases)
    func balance_wait_unfixable_shortage_no_wait(quote: Quote, path: Path) async throws {
        let s = try await Self.setup(path)
        let changed = switch quote {
        case .fee: Self.requoted(s.short, feeQuarks: 300_000)
        case .fx: Self.requoted(s.short, fx: 1.1)
        case .currency: Self.requoted(s.short, currency: .cad)
        }
        s.answer([changed, s.covered])

        await s.rig.submit(s.plan)

        #expect(s.rig.coordinator.state == .failed(.partiallyConverted))
        #expect(s.rig.transport.proofs.count == s.readsBefore + 1)
        #expect(s.rig.balanceSleeps.all.isEmpty)
        #expect(s.rig.transport.sends.isEmpty)
    }

    enum Quote: CaseIterable, CustomTestStringConvertible {
        case fee, fx, currency

        var testDescription: String {
            switch self {
            case .fee: "fee"
            case .fx: "rate"
            case .currency: "currency"
            }
        }
    }

    @Test("Dollars that already cover the send are never waited on", arguments: Path.allCases)
    func balance_wait_covered_no_wait(path: Path) async throws {
        let s = try await Self.setup(path)
        s.answer([s.covered])

        await s.rig.submit(s.plan)

        #expect(s.rig.succeeded)
        #expect(s.rig.balanceSleeps.all.isEmpty)
        #expect(s.rig.transport.proofs.count == s.readsBefore + 1)
    }

    @Test("A swipe that sells more after a kept sale never waits on the Dollars, which it spends on the next sale")
    func balance_wait_sells_more_no_wait() async throws {
        let rig = try Self.keptSpeckRig()
        // The Speck sale's Dollars show, and still fall short of the send: the next sale makes up the rest, and the read after it holds that sale's credit.
        rig.transport.funds = [WithdrawFunds.speckDelivered, WithdrawFunds.settled(WithdrawFunds.speckDelivered)]
        // The Speck sale of $3.00 delivered $2.97, so a $10.00 review sells $7.03 of Jeffy, three cents over the
        // $7.00 the first approval left. The review was made after the kept sale (it noted the record), so the
        // cap on a review that predates it (B10) does not apply to it.
        let plan = try WithdrawFunds.plan(WithdrawFunds.speckDelivered, 10_000_000)
        try #require(plan.legs.filter(\.conversion).map(\.source) == [WithdrawFunds.jeffy])

        await rig.submitReviewedAfterKept(plan)

        // Only the Jeffy is sold, and the kept Speck sale is proven by one read without a wait.
        #expect(rig.transport.sells.map(\.source) == [WithdrawFunds.jeffy])
        #expect(rig.balanceSleeps.all.isEmpty)
        #expect(rig.transport.proofs.count == 2)
        #expect(rig.transport.proofs.first?.sales.count == 1)
        #expect(rig.succeeded)
        #expect(rig.transport.sends.count == 1)
    }

    /// A rig whose account keeps a finalized Speck sale, one `submit` from reviewing the Jeffy next.
    private static func keptSpeckRig() throws -> WithdrawRig {
        let rig = WithdrawRig(funds: [WithdrawFunds.twoSells], balanceInterval: interval)
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        let sale = try WithdrawFunds.sale(WithdrawFunds.speck, in: WithdrawFunds.twoSells)
        var kept = try WithdrawFunds.kept(WithdrawFunds.twoSells, startedAt: rig.wall.date)
        kept.earlier = .init(
            approved: .init(currency: CurrencyCode.usd.rawValue, amountMicros: 10_000_000, amountQuarks: 10_000_000),
            sells: [.init(source: sale.source, quarks: sale.tokenQuarks, netQuarks: sale.deliveredQuarks, ids: ids, mayLand: true, finalizedAt: rig.wall.date, dollarsBefore: 0)]
        )
        // The first approval covered $3.00 of Speck and $7.00 of Jeffy: $7.00 is left after the Speck sale.
        kept.keepApprovedFigures(of: try WithdrawFunds.plan(WithdrawFunds.twoSells))
        #expect(rig.store.begin(kept, replacing: nil))
        rig.transport.serverStates[ids.swap!] = .finalized
        return rig
    }

    // MARK: A credit that lags a sale already made

    /// `short` with a bigger Jeffy balance: something other than the sale moved the holdings.
    private static func moved(_ funds: WithdrawEntryFunds) -> WithdrawEntryFunds {
        let jeffy = funds.holdings[WithdrawFunds.jeffy] ?? 0
        return WithdrawFunds.usd(dollars: funds.holdings[WithdrawEntryFunds.dollarsID] ?? 0, tokens: [(WithdrawFunds.jeffy, jeffy + jeffy / 4)])
    }

    /// What the account holds after the swipe sells the Jeffy left and the proven read covers the send.
    private static func covered(over funds: WithdrawEntryFunds) -> WithdrawEntryFunds {
        WithdrawFunds.usd(dollars: 14_000_000, tokens: [(WithdrawFunds.jeffy, 1)])
    }

    @Test("A review over the balances a finalized sale hasn't credited yet sells nothing again, and finishes the kept send once the credit shows", arguments: Path.allCases)
    func balance_wait_lagging_credit_after_short_throughout_no_second_sale(path: Path) async throws {
        let s = try await Self.setup(path, balanceChecks: 4)
        s.answer([s.short])
        await s.rig.submit(s.plan)
        try #require(s.rig.coordinator.state == .failed(.partiallyConverted))
        try #require(s.rig.transport.sells.count == s.sells)
        let approved = try #require(s.rig.store.attempt?.authorization.amountQuarks)

        // The Jeffy debit shows, the Dollars still don't, and the review plans to sell the Jeffy left.
        let sellsAgain = s.reviewedShort.legs.contains { $0.conversion }
        try #require(sellsAgain)
        s.rig.transport.funds = [s.short, Self.covered(over: s.short)]
        await s.rig.submit(s.reviewedShort)

        // The same withdrawal with every sale finished is finished, not planned again (finish cases of
        // `interrupted_cases`): the first read is short so the swipe waits, the second covers the send
        // approved before the sale, and that is what goes out. Dollars held 14,000,000 >= approved send.
        #expect(s.rig.transport.sells.count == s.sells)
        #expect(s.rig.transport.sends.count == 1)
        #expect(s.rig.transport.sentApprovedQuarks == [approved])
        #expect(s.rig.transport.sentQuarks == [approved])
        #expect(s.rig.succeeded)
    }

    @Test("The swipe that finishes the kept approval proves the sale in the sales it keeps, once the Dollars show its credit")
    func balance_wait_finish_proves_the_sale() async throws {
        let s = try await Self.setup(.fresh, balanceChecks: 4)
        s.answer([s.short])
        await s.rig.submit(s.plan)
        try #require(s.rig.coordinator.state == .failed(.partiallyConverted))
        let before = s.rig.store.sales()
        try #require(before.count == 1)
        try #require(before.allSatisfy { !$0.isProven })

        s.rig.transport.funds = [s.short, Self.covered(over: s.short)]
        await s.rig.submit(s.reviewedShort)

        try #require(s.rig.transport.sends.count == 1)
        // The Dollars the send was funded from, 14,000,000, are at least what the sale was priced to
        // leave (its Dollars before plus what it delivered), so the send proves it.
        #expect(s.rig.store.sales().map(\.id) == before.map(\.id))
        #expect(s.rig.store.sales().allSatisfy { $0.isProven })
    }

    @Test("A review over balances that don't show a finalized sale's credit sells nothing again after the next sale failed")
    func balance_wait_lagging_credit_after_second_sale_failed_no_resell() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.twoSells])
        rig.transport.sellErrors[WithdrawFunds.jeffy] = ErrorSwap.invalidSwap(reasons: [])
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.twoSells))
        try #require(rig.coordinator.state == .failed(.partiallyConverted))
        try #require(rig.transport.sells.map(\.source) == [WithdrawFunds.speck, WithdrawFunds.jeffy])

        // Speck is debited and its Dollars don't show; the Jeffy was never sold.
        let jeffy = WithdrawFunds.twoSells.holdings[WithdrawFunds.jeffy] ?? 0
        let speckLeft = (WithdrawFunds.twoSells.holdings[WithdrawFunds.speck] ?? 0)
            - (try WithdrawFunds.sale(WithdrawFunds.speck, in: WithdrawFunds.twoSells).tokenQuarks)
        let lagging = WithdrawFunds.usd(dollars: 0, tokens: [(WithdrawFunds.speck, speckLeft), (WithdrawFunds.jeffy, jeffy)])
        rig.transport.funds = [lagging, WithdrawFunds.twoDelivered]
        await rig.submit(try WithdrawFunds.plan(lagging))

        #expect(rig.transport.sells.map(\.source) == [WithdrawFunds.speck, WithdrawFunds.jeffy])
        #expect(rig.transport.sends.isEmpty)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
    }

    @Test("A review over balances that don't show a finalized sale's credit sells nothing again after a relaunch mid-wait, and finishes the kept send")
    func balance_wait_lagging_credit_after_relaunch_no_second_sale() async throws {
        let s = try await Self.setup(.fresh, parks: true)
        s.answer([s.short])
        let running = Task { await s.rig.submit(s.plan) }
        try await WithdrawRig.until { !s.rig.balanceSleeps.all.isEmpty }

        // The app is killed while the wait sleeps.
        s.rig.coordinator.stop()
        s.rig.balanceSleeps.release()
        await running.value
        try #require(s.rig.transport.sells.count == 1)
        let approved = try #require(s.rig.store.attempt?.authorization.amountQuarks)

        let next = WithdrawRig(funds: [s.short, Self.covered(over: s.short)], sharing: s.rig)
        next.transport.serverStates = s.rig.transport.serverStates
        await next.submit(s.reviewedShort)

        // The same withdrawal with its sale finished is finished (finish cases of `interrupted_cases`):
        // the first read is short so it waits, the second holds 14,000,000 >= the approved send.
        #expect(next.transport.sells.isEmpty)
        #expect(next.transport.sentApprovedQuarks == [approved])
        #expect(next.transport.sentQuarks == [approved])
        #expect(next.succeeded)
    }

    // The credit-lag hold reads the Dollars balance alone: token balances are not inputs to it, so a
    // change in what else the account holds neither ends the hold nor starts one.

    @Test("Other holdings that moved don't end the hold: the sale's credit still hasn't shown in the Dollars")
    func balance_wait_lagging_credit_holds_when_holdings_change() async throws {
        let s = try await Self.setup(.fresh, balanceChecks: 4)
        s.answer([s.short])
        await s.rig.submit(s.plan)
        try #require(s.rig.coordinator.state == .failed(.partiallyConverted))

        // The account bought more Jeffy meanwhile, so the balances aren't what the sale left.
        let moved = Self.moved(s.short)
        s.rig.transport.funds = [moved, Self.covered(over: moved)]
        let before = s.rig.transport.events.count
        await s.rig.submitReviewedAfterKept(try WithdrawFunds.plan(moved))

        #expect(s.rig.transport.sells.count == 1)
        #expect(s.rig.transport.sends.isEmpty)
        #expect(s.rig.coordinator.state == .failed(.partiallyConverted))
        // The kept swipe's own read, and nothing after it: the hold is decided before it is signed.
        #expect(Array(s.rig.transport.events[before...]) == ["refresh"])
    }

    @Test("Dollars below where the sale started don't end the hold, only a credit that shows does (credit-dollars-below-where-they-started)")
    func balance_wait_lagging_credit_holds_when_dollars_fall() async throws {
        let s = try await Self.setup(.fresh, balanceChecks: 4)
        s.answer([s.short])
        await s.rig.submit(s.plan)
        try #require(s.rig.coordinator.state == .failed(.partiallyConverted))

        // Something else spent Dollars meanwhile, so the balances aren't what the sale left.
        let jeffy = s.short.holdings[WithdrawFunds.jeffy] ?? 0
        let spent = WithdrawFunds.usd(dollars: 1_000_000, tokens: [(WithdrawFunds.jeffy, jeffy)])
        s.rig.transport.funds = [spent, Self.covered(over: spent)]
        await s.rig.submitReviewedAfterKept(try WithdrawFunds.plan(spent))

        #expect(s.rig.transport.sells.count == 1)
        #expect(s.rig.transport.sends.isEmpty)
        #expect(s.rig.coordinator.state == .failed(.partiallyConverted))
    }

    struct Elapsed: CustomTestStringConvertible, Sendable {
        let seconds: TimeInterval
        let refused: Bool
        var testDescription: String { "\(seconds) s later, \(refused ? "refused" : "sells again")" }
    }

    @Test("The refusal ends 60 seconds after the last sale finalized", arguments: [
        Elapsed(seconds: 0, refused: true),
        Elapsed(seconds: 59.9, refused: true),
        Elapsed(seconds: 60, refused: false),
        Elapsed(seconds: 3600, refused: false),
    ])
    func balance_wait_lagging_credit_ends_after_the_window(elapsed: Elapsed) async throws {
        let s = try await Self.setup(.fresh, balanceChecks: 4)
        s.answer([s.short])
        await s.rig.submit(s.plan)
        try #require(s.rig.coordinator.state == .failed(.partiallyConverted))

        s.rig.wall.date = s.rig.wall.start.addingTimeInterval(elapsed.seconds)
        s.rig.transport.funds = [s.short, Self.covered(over: s.short)]
        await s.rig.submitReviewedAfterKept(s.reviewedShort)

        #expect(s.rig.transport.sells.count == (elapsed.refused ? 1 : 2))
        #expect(s.rig.transport.sends.count == (elapsed.refused ? 0 : 1))
    }

    @Test("A kept sale that only finalizes while the next swipe settles it is never sold again by that swipe")
    func balance_wait_kept_sale_finalized_while_settling_refuses_sells_more() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        var kept = try WithdrawFunds.kept(WithdrawFunds.mixed, startedAt: rig.wall.date)
        let sale = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: WithdrawFunds.mixed)
        kept.sells = [.init(source: sale.source, quarks: sale.tokenQuarks, netQuarks: sale.deliveredQuarks, ids: ids, mayLand: true)]
        kept.authorization.keepSignedFees([sale.source: sale.soldQuarks - sale.deliveredQuarks])
        kept.keepApprovedFigures(of: try WithdrawFunds.plan(WithdrawFunds.mixed))
        #expect(rig.store.begin(kept, replacing: nil))
        // The server has it finalized, which this device only learns now; the review predates it.
        rig.transport.serverStates[ids.swap!] = .finalized

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.transport.sells.isEmpty)
        #expect(rig.transport.sends.isEmpty)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.store.attempt?.sells.map(\.completed) == [true])
    }
}
