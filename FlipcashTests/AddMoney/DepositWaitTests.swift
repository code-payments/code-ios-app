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

    @Test("A landed deposit is restated in the armed currency (Q9: 6.99 USDC at 1.4325 CAD is $10.01)")
    func landedDepositShowsBillInRequestCurrency() throws {
        let wait = DepositWait()
        wait.arm(currency: .cad, usdRate: try #require(Decimal(string: "1.4325")))

        wait.sweepLanded(usdcQuarks: 6_990_000)

        let receipt = try #require(wait.receipt)
        #expect(receipt.amount.currency == .cad)
        #expect(receipt.amount.value == Decimal(string: "10.01"))
        #expect(wait.armed == nil)
    }

    @Test("A sweep with no wait armed shows no bill")
    func unarmedSweepShowsNothing() {
        let wait = DepositWait()

        wait.sweepLanded(usdcQuarks: 10_000_000)

        #expect(wait.receipt == nil)
    }

    @Test("The bill shows once: a second sweep after it adds no bill")
    func billShowsOnce() throws {
        let wait = DepositWait()
        wait.arm(currency: .usd, usdRate: 1)
        wait.sweepLanded(usdcQuarks: 10_000_000)
        let first = try #require(wait.receipt)
        #expect(first.amount.value == 10)

        wait.putInWallet()
        wait.sweepLanded(usdcQuarks: 5_000_000)

        #expect(wait.receipt == nil)
    }

    @Test("Copying again re-arms the wait with the newer currency")
    func rearmReplacesCurrency() throws {
        let wait = DepositWait()
        wait.arm(currency: .usd, usdRate: 1)
        wait.arm(currency: .cad, usdRate: try #require(Decimal(string: "1.4325")))

        #expect(wait.armed?.currency == .cad)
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
