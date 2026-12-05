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

    /// A sweep that lands and is credited: the Dollars rise above `before`.
    private static func land(_ wait: DepositWait, quarks: UInt64, before: UInt64 = 0, credited: UInt64? = nil) {
        wait.sweepLanded(usdcQuarks: quarks, dollarsBefore: before)
        wait.balanceObserved(dollarsQuarks: credited ?? before + quarks)
    }

    @Test("A landed deposit is restated in the armed currency (Q9: 6.99 USDC at 1.4325 CAD is $10.01)")
    func landedDepositShowsBillInRequestCurrency() throws {
        let wait = DepositWait()
        wait.arm(currency: .cad, usdRate: 1.4325)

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
        wait.arm(currency: .usd, usdRate: 1)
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
        wait.arm(currency: .usd, usdRate: 1)
        wait.arm(currency: .cad, usdRate: 1.4325)

        #expect(wait.armed?.currency == .cad)
    }

    // MARK: - The credit gates the bill -

    @Test("A swept deposit shows no bill until the balance rises above what it was before the sweep")
    func billWaitsForTheCredit() throws {
        let wait = DepositWait()
        wait.arm(currency: .usd, usdRate: 1)

        wait.sweepLanded(usdcQuarks: 10_000_000, dollarsBefore: 4_000_000)

        #expect(wait.receipt == nil)
        #expect(wait.pendingCredit?.usdcMicros == 10_000_000)
        #expect(wait.armed == nil)

        // The refresh still shows the old balance.
        wait.balanceObserved(dollarsQuarks: 4_000_000)
        #expect(wait.receipt == nil)
        #expect(wait.pendingCredit != nil)

        wait.balanceObserved(dollarsQuarks: 14_000_000)
        let receipt = try #require(wait.receipt)
        #expect(receipt.amount.value == 10)
        #expect(wait.pendingCredit == nil)
    }

    @Test("Two sweeps ahead of one credit show one bill for their sum")
    func sweepsAheadOfTheCreditSum() throws {
        let wait = DepositWait()
        wait.arm(currency: .usd, usdRate: 1)

        wait.sweepLanded(usdcQuarks: 6_000_000, dollarsBefore: 1_000_000)
        wait.sweepLanded(usdcQuarks: 4_000_000, dollarsBefore: 1_000_000)
        wait.balanceObserved(dollarsQuarks: 11_000_000)

        let receipt = try #require(wait.receipt)
        #expect(receipt.amount.value == 10)
        #expect(wait.pendingCredit == nil)
    }

    @Test("A balance observed with nothing pending shows no bill")
    func observationWithoutSweepShowsNothing() {
        let wait = DepositWait()
        wait.arm(currency: .usd, usdRate: 1)

        wait.balanceObserved(dollarsQuarks: 50_000_000)

        #expect(wait.receipt == nil)
        #expect(wait.armed != nil)
    }

    // MARK: - A deposit the bill can't restate -

    @Test("A landed deposit that overflows the restatement keeps its amount and shows no bill")
    func overflowKeepsTheDeposit() {
        let wait = DepositWait()
        wait.arm(currency: .cad, usdRate: 1e300)

        Self.land(wait, quarks: 6_990_000)

        #expect(wait.receipt == nil)
        #expect(wait.armed == nil)
        #expect(wait.unrestated == DepositWait.Unrestated(usdcMicros: 6_990_000, currency: .cad))
    }

    @Test("Retrying with a rate that restates shows the bill and clears the row")
    func retrySucceeds() throws {
        let wait = DepositWait()
        wait.arm(currency: .cad, usdRate: 1e300)
        Self.land(wait, quarks: 6_990_000)

        wait.retryRestatement(usdRate: 1.4325)

        let receipt = try #require(wait.receipt)
        #expect(receipt.amount.value == Decimal(string: "10.01"))
        #expect(wait.unrestated == nil)
    }

    @Test("Retrying with a rate that still overflows keeps the row")
    func retryFailsAgain() {
        let wait = DepositWait()
        wait.arm(currency: .cad, usdRate: 1e300)
        Self.land(wait, quarks: 6_990_000)

        wait.retryRestatement(usdRate: 1e300)

        #expect(wait.receipt == nil)
        #expect(wait.unrestated?.usdcMicros == 6_990_000)
    }

    @Test("A retry with nothing unrestated shows no bill")
    func retryWithoutDeposit() {
        let wait = DepositWait()

        wait.retryRestatement(usdRate: 1)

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
