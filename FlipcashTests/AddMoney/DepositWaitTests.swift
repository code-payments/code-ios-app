//
//  DepositWaitTests.swift
//  FlipcashTests
//

import Foundation
import Testing
@testable import Flipcash
import FlipcashCore

@MainActor
@Suite("Deposit wait")
struct DepositWaitTests {

    private static let owner = PublicKey.generate()!
    private static let otherOwner = PublicKey.generate()!

    /// A sweep by `owner` that started `startedAt` and swept `quarks`, over a Dollars balance of
    /// `before`.
    private static func report(
        _ quarks: UInt64,
        before: UInt64 = 0,
        owner: PublicKey = DepositWaitTests.owner,
        startedAt: ContinuousClock.Instant = .now
    ) -> UsdcSweepOperation.Report {
        UsdcSweepOperation.Report(owner: owner, quarks: quarks, startedAt: startedAt, dollarsBefore: before)
    }

    /// Arms the wait for `owner`.
    private static func arm(
        _ wait: DepositWait,
        _ currency: CurrencyCode,
        rate: Double,
        owner: PublicKey = DepositWaitTests.owner,
        at now: ContinuousClock.Instant = .now
    ) {
        wait.arm(currency: currency, usdRate: rate, owner: owner, at: now)
    }

    /// A sweep that lands and is credited: the Dollars rise above `before`.
    private static func land(_ wait: DepositWait, quarks: UInt64, before: UInt64 = 0, credited: UInt64? = nil) {
        wait.sweepLanded(report(quarks, before: before))
        wait.balanceObserved(owner: owner, dollarsQuarks: credited ?? before + quarks)
    }

    @Test("A landed deposit is restated in the armed currency (Q9: 6.99 USDC at 1.4325 CAD is $10.01)")
    func landedDepositShowsBillInRequestCurrency() throws {
        let wait = DepositWait()
        Self.arm(wait, .cad, rate: 1.4325)

        Self.land(wait, quarks: 6_990_000)

        let receipt = try #require(wait.receipt)
        #expect(receipt.amount.currency == .cad)
        #expect(receipt.amount.value == Decimal(string: "10.01"))
        #expect(wait.armed == nil)
        #expect(wait.pendingCredit == nil)
    }

    @Test("A sweep with no wait armed shows no bill")
    func unarmedSweepShowsNothing() {
        let wait = DepositWait()

        Self.land(wait, quarks: 10_000_000)

        #expect(wait.receipt == nil)
        #expect(wait.pendingCredit == nil)
    }

    @Test("The bill shows once: a second sweep after it adds no bill")
    func billShowsOnce() throws {
        let wait = DepositWait()
        Self.arm(wait, .usd, rate: 1)
        Self.land(wait, quarks: 10_000_000)
        let first = try #require(wait.receipt)
        #expect(first.amount.value == 10)

        wait.putInWallet()
        Self.land(wait, quarks: 5_000_000, before: 10_000_000)

        #expect(wait.receipt == nil)
    }

    @Test("Copying again re-arms the wait with the newer currency")
    func rearmReplacesCurrency() {
        let wait = DepositWait()
        Self.arm(wait, .usd, rate: 1)
        Self.arm(wait, .cad, rate: 1.4325)

        #expect(wait.armed?.currency == .cad)
    }

    // MARK: - The credit gates the bill -

    @Test("A swept deposit shows no bill until the balance rises above what it was before the sweep")
    func billWaitsForTheCredit() throws {
        let wait = DepositWait()
        Self.arm(wait, .usd, rate: 1)

        wait.sweepLanded(Self.report(10_000_000, before: 4_000_000))

        #expect(wait.receipt == nil)
        #expect(wait.pendingCredit?.usdcMicros == 10_000_000)
        #expect(wait.armed == nil)

        // The refresh still shows the old balance.
        wait.balanceObserved(owner: Self.owner, dollarsQuarks: 4_000_000)
        #expect(wait.receipt == nil)
        #expect(wait.pendingCredit != nil)

        wait.balanceObserved(owner: Self.owner, dollarsQuarks: 14_000_000)
        let receipt = try #require(wait.receipt)
        #expect(receipt.amount.value == 10)
        #expect(wait.pendingCredit == nil)
    }

    @Test("Two sweeps ahead of one credit show one bill for their sum")
    func sweepsAheadOfTheCreditSum() throws {
        let wait = DepositWait()
        Self.arm(wait, .usd, rate: 1)

        wait.sweepLanded(Self.report(6_000_000, before: 1_000_000))
        wait.sweepLanded(Self.report(4_000_000, before: 1_000_000))
        wait.balanceObserved(owner: Self.owner, dollarsQuarks: 11_000_000)

        let receipt = try #require(wait.receipt)
        #expect(receipt.amount.value == 10)
        #expect(wait.pendingCredit == nil)
    }

    @Test("A balance observed with nothing pending shows no bill")
    func observationWithoutSweepShowsNothing() {
        let wait = DepositWait()
        Self.arm(wait, .usd, rate: 1)

        wait.balanceObserved(owner: Self.owner, dollarsQuarks: 50_000_000)

        #expect(wait.receipt == nil)
        #expect(wait.armed != nil)
    }

    // MARK: - Which sweep a wait owns -

    @Test("A sweep that started before the wait was armed is not its deposit")
    func sweepBeforeArmIsIgnored() {
        let wait = DepositWait()
        let clock = ContinuousClock()
        let earlier = clock.now
        let armedAt = earlier.advanced(by: .seconds(5))
        Self.arm(wait, .usd, rate: 1, at: armedAt)

        wait.sweepLanded(Self.report(10_000_000, startedAt: earlier))

        #expect(wait.pendingCredit == nil)
        #expect(wait.receipt == nil)
        #expect(wait.armed?.since == armedAt)
    }

    @Test("A sweep from another owner is not this wait's deposit")
    func sweepFromAnotherOwnerIsIgnored() {
        let wait = DepositWait()
        Self.arm(wait, .usd, rate: 1)

        wait.sweepLanded(Self.report(10_000_000, owner: Self.otherOwner))

        #expect(wait.pendingCredit == nil)
        #expect(wait.armed != nil)
    }

    @Test("A balance from another owner doesn't credit the pending deposit")
    func balanceFromAnotherOwnerIsIgnored() {
        let wait = DepositWait()
        Self.arm(wait, .usd, rate: 1)
        wait.sweepLanded(Self.report(10_000_000))

        wait.balanceObserved(owner: Self.otherOwner, dollarsQuarks: 50_000_000)

        #expect(wait.receipt == nil)
        #expect(wait.pendingCredit != nil)
    }

    @Test("Copying again keeps the first arm time, so a sweep begun between the copies counts")
    func rearmKeepsTheFirstArmTime() {
        let wait = DepositWait()
        let first = ContinuousClock.now
        Self.arm(wait, .usd, rate: 1, at: first)
        Self.arm(wait, .cad, rate: 1.4325, at: first.advanced(by: .seconds(10)))

        #expect(wait.armed?.since == first)

        wait.sweepLanded(Self.report(10_000_000, startedAt: first.advanced(by: .seconds(5))))

        #expect(wait.pendingCredit?.currency == .cad)
    }

    @Test("A wait armed by a different owner starts a new episode")
    func differentOwnerRearmStartsANewEpisode() {
        let wait = DepositWait()
        let first = ContinuousClock.now
        Self.arm(wait, .usd, rate: 1, at: first)

        let later = first.advanced(by: .seconds(10))
        Self.arm(wait, .usd, rate: 1, owner: Self.otherOwner, at: later)

        #expect(wait.armed?.since == later)
        #expect(wait.armed?.owner == Self.otherOwner)
    }

    @Test("After the bill, a new copy starts a new episode that older sweeps can't consume")
    func newArmAfterTheBillIgnoresOlderSweeps() throws {
        let wait = DepositWait()
        let first = ContinuousClock.now
        Self.arm(wait, .usd, rate: 1, at: first)
        wait.sweepLanded(Self.report(10_000_000, startedAt: first.advanced(by: .seconds(1))))
        wait.balanceObserved(owner: Self.owner, dollarsQuarks: 10_000_000)
        #expect(wait.receipt != nil)
        wait.putInWallet()

        let second = first.advanced(by: .seconds(60))
        Self.arm(wait, .usd, rate: 1, at: second)
        #expect(wait.armed?.since == second)

        // A sweep that began before the second copy carried the first deposit.
        wait.sweepLanded(Self.report(5_000_000, before: 10_000_000, startedAt: first.advanced(by: .seconds(30))))

        #expect(wait.pendingCredit == nil)
        #expect(wait.receipt == nil)
    }

    @Test("A later sweep from the same owner joins the pending credit")
    func laterSweepJoinsThePendingCredit() throws {
        let wait = DepositWait()
        let first = ContinuousClock.now
        Self.arm(wait, .usd, rate: 1, at: first)
        wait.sweepLanded(Self.report(6_000_000, before: 1_000_000, startedAt: first.advanced(by: .seconds(1))))

        // Another owner's sweep doesn't join; this owner's later one does.
        wait.sweepLanded(Self.report(9_000_000, owner: Self.otherOwner, startedAt: first.advanced(by: .seconds(2))))
        wait.sweepLanded(Self.report(4_000_000, before: 7_000_000, startedAt: first.advanced(by: .seconds(3))))

        #expect(wait.pendingCredit?.usdcMicros == 10_000_000)
        #expect(wait.pendingCredit?.dollarsBefore == 1_000_000)

        wait.balanceObserved(owner: Self.owner, dollarsQuarks: 11_000_000)

        let receipt = try #require(wait.receipt)
        #expect(receipt.amount.value == 10)
    }

    // MARK: - Two sweeps, one bill (ASK 1) -

    @Test("Two pending sweeps of 10 show no bill when the balance rises by 10, and one bill for 20 once it rises by 20")
    func twoPendingSweepsBillOnceTheirTotalCredits() throws {
        let wait = DepositWait()
        Self.arm(wait, .usd, rate: 1)
        wait.sweepLanded(Self.report(10_000_000, before: 0))
        wait.sweepLanded(Self.report(10_000_000, before: 0))

        wait.balanceObserved(owner: Self.owner, dollarsQuarks: 10_000_000)

        #expect(wait.receipt == nil)
        #expect(wait.pendingCredit?.usdcMicros == 20_000_000)

        wait.balanceObserved(owner: Self.owner, dollarsQuarks: 20_000_000)

        let receipt = try #require(wait.receipt)
        #expect(receipt.amount.value == 20)
        #expect(wait.pendingCredit == nil)
    }

    @Test("Pending sweeps of 10 and 1 show one bill for 11 once the balance rises by 11")
    func unevenPendingSweepsBillTheirTotal() throws {
        let wait = DepositWait()
        Self.arm(wait, .usd, rate: 1)
        wait.sweepLanded(Self.report(10_000_000, before: 0))
        wait.sweepLanded(Self.report(1_000_000, before: 0))

        wait.balanceObserved(owner: Self.owner, dollarsQuarks: 10_000_000)
        #expect(wait.receipt == nil)

        wait.balanceObserved(owner: Self.owner, dollarsQuarks: 11_000_000)

        let receipt = try #require(wait.receipt)
        #expect(receipt.amount.value == 11)
    }

    @Test("A rise larger than the sweep bills the swept amount; the extra stays in Dollars")
    func largerRiseBillsTheSweptAmount() throws {
        let wait = DepositWait()
        Self.arm(wait, .usd, rate: 1)
        wait.sweepLanded(Self.report(10_000_000, before: 0))

        wait.balanceObserved(owner: Self.owner, dollarsQuarks: 15_000_000)

        let receipt = try #require(wait.receipt)
        #expect(receipt.amount.value == 10)
    }

    // MARK: - Copying again while the credit is pending -

    @Test("Copying again while the credit is pending restates the bill at the newly copied currency and rate")
    func copyWhilePendingTakesTheNewRate() throws {
        let wait = DepositWait()
        Self.arm(wait, .usd, rate: 1)
        wait.sweepLanded(Self.report(6_990_000, before: 0))

        Self.arm(wait, .cad, rate: 1.4325)
        wait.balanceObserved(owner: Self.owner, dollarsQuarks: 6_990_000)

        let receipt = try #require(wait.receipt)
        #expect(receipt.amount.currency == .cad)
        #expect(receipt.amount.value == Decimal(string: "10.01"))
    }

    @Test("A copy while the credit is pending leaves no wait behind the bill, so a sweep after it shows no second bill")
    func copyWhilePendingLeavesNoWaitBehind() {
        let wait = DepositWait()
        Self.arm(wait, .usd, rate: 1)
        wait.sweepLanded(Self.report(10_000_000, before: 0))
        Self.arm(wait, .cad, rate: 1.4325)
        wait.balanceObserved(owner: Self.owner, dollarsQuarks: 10_000_000)
        wait.putInWallet()

        #expect(wait.armed == nil)

        Self.land(wait, quarks: 5_000_000, before: 10_000_000)

        #expect(wait.pendingCredit == nil)
        #expect(wait.receipt == nil)
    }

    @Test("A Money copy arms the wait at the rate it reads")
    func moneyCopyArmsAtTheReadRate() async {
        let wait = DepositWait()

        await wait.arm(owner: Self.owner, readRate: { (.cad, 1.4325) })

        #expect(wait.armed?.currency == .cad)
        #expect(wait.armed?.usdRate == 1.4325)
    }

    @Test("A Money copy whose wait settles during the rate read leaves it settled")
    func moneyCopyDoesNotReArmASettledWait() async throws {
        let wait = DepositWait()
        Self.arm(wait, .usd, rate: 1)
        wait.sweepLanded(Self.report(10_000_000, before: 0))

        await wait.arm(owner: Self.owner, readRate: {
            wait.balanceObserved(owner: Self.owner, dollarsQuarks: 10_000_000)
            return (.cad, 1.4325)
        })

        _ = try #require(wait.receipt)
        #expect(wait.armed == nil)
        #expect(wait.pendingCredit == nil)
    }

    @Test("One owner's bill leaves another owner's copied wait armed")
    func settlementKeepsAnotherOwnersArm() {
        let wait = DepositWait()
        Self.arm(wait, .usd, rate: 1)
        wait.sweepLanded(Self.report(10_000_000, before: 0))
        Self.arm(wait, .cad, rate: 1.4325, owner: Self.otherOwner)

        wait.balanceObserved(owner: Self.owner, dollarsQuarks: 10_000_000)

        #expect(wait.receipt != nil)
        #expect(wait.armed?.owner == Self.otherOwner)
    }

    // MARK: - A deposit the bill can't restate -

    @Test("A landed deposit that overflows the restatement keeps its amount and shows no bill")
    func overflowKeepsTheDeposit() {
        let wait = DepositWait()
        Self.arm(wait, .cad, rate: 1e300)

        Self.land(wait, quarks: 6_990_000)

        #expect(wait.receipt == nil)
        #expect(wait.armed == nil)
        #expect(wait.unrestated == DepositWait.Unrestated(usdcMicros: 6_990_000, currency: .cad))
    }

    @Test("Retrying with a rate that restates shows the bill and clears the row")
    func retrySucceeds() async throws {
        let wait = DepositWait()
        Self.arm(wait, .cad, rate: 1e300)
        Self.land(wait, quarks: 6_990_000)

        await wait.retryRestatement { 1.4325 }

        let receipt = try #require(wait.receipt)
        #expect(receipt.amount == FiatAmount(value: Decimal(string: "10.01")!, currency: .cad))
        #expect(wait.unrestated == nil)
        #expect(!wait.isRetrying)
    }

    @Test("Retrying with no usable rate restates at USD 1:1", arguments: [nil, 0, Double.nan, Double.infinity, 1e300] as [Double?])
    func retryWithoutUsableRate(_ rate: Double?) async throws {
        let wait = DepositWait()
        Self.arm(wait, .cad, rate: 1e300)
        Self.land(wait, quarks: 6_990_000)

        await wait.retryRestatement { rate }

        let receipt = try #require(wait.receipt)
        #expect(receipt.amount == FiatAmount(value: Decimal(string: "6.99")!, currency: .usd))
        #expect(wait.unrestated == nil)
    }

    @Test("A retry that still can't restate brings the row back for another try")
    func retryFailsAgain() async {
        let wait = DepositWait()
        Self.arm(wait, .usd, rate: 1)
        // Past what a signed 64-bit amount holds, so no rate restates it.
        Self.land(wait, quarks: UInt64.max)
        #expect(wait.unrestated?.usdcMicros == UInt64.max)

        await wait.retryRestatement { 1 }

        #expect(wait.receipt == nil)
        #expect(wait.unrestated?.usdcMicros == UInt64.max)
        #expect(!wait.isRetrying)
    }

    @Test("A tap while a retry is running is ignored")
    func retryInFlightIgnoresTaps() async throws {
        let wait = DepositWait()
        Self.arm(wait, .cad, rate: 1e300)
        Self.land(wait, quarks: 6_990_000)
        let gate = RateGate()

        let first = Task {
            await wait.retryRestatement {
                gate.fetches += 1
                await withCheckedContinuation { gate.release = $0 }
                return 1.4325
            }
        }
        while gate.release == nil { await Task.yield() }
        #expect(wait.isRetrying)

        await wait.retryRestatement { gate.fetches += 1; return 1.4325 }
        #expect(gate.fetches == 1)
        #expect(wait.receipt == nil)

        gate.release?.resume()
        await first.value
        #expect(gate.fetches == 1)
        #expect(wait.receipt?.amount == FiatAmount(value: Decimal(string: "10.01")!, currency: .cad))
        #expect(!wait.isRetrying)
    }

    /// Holds a retry's rate fetch until the test releases it.
    @MainActor
    private final class RateGate {
        var fetches = 0
        var release: CheckedContinuation<Void, Never>?
    }

    @Test("A retry with nothing unrestated fetches no rate and shows no bill")
    func retryWithoutDeposit() async {
        let wait = DepositWait()
        var fetches = 0

        await wait.retryRestatement { fetches += 1; return 1 }

        #expect(fetches == 0)
        #expect(wait.receipt == nil)
    }

    @Test("The newest host presents the bill; removing it hands the bill back")
    func frontHostIsNewest() {
        let wait = DepositWait()
        let root = UUID()
        let request = UUID()
        wait.addHost(root)
        wait.addHost(request)

        #expect(wait.isFrontHost(request))
        #expect(!wait.isFrontHost(root))

        wait.removeHost(request)

        #expect(wait.isFrontHost(root))
    }
}
