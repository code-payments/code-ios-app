//
//  DepositCreditObserverTests.swift
//  FlipcashTests
//

import Foundation
import Testing
@testable import Flipcash
import FlipcashCore

@MainActor
@Suite("Deposit credit observer")
struct DepositCreditObserverTests {

    private struct RefreshFailed: Error {}

    /// A stand-in for the session: each refresh moves the Dollars balance to the next value in
    /// `balances`, or fails when that entry is `nil`.
    @MainActor
    private final class FakeBalance {
        var dollars: UInt64?
        private var upcoming: [UInt64?]
        private(set) var refreshes = 0

        init(start: UInt64?, upcoming: [UInt64?]) {
            dollars = start
            self.upcoming = upcoming
        }

        func refresh() async throws {
            refreshes += 1
            guard !upcoming.isEmpty else { return }
            guard let next = upcoming.removeFirst() else { throw RefreshFailed() }
            dollars = next
        }
    }

    private static func observer(_ wait: DepositWait, _ balance: FakeBalance, attempts: Int = 5) -> DepositCreditObserver {
        DepositCreditObserver(
            wait: wait,
            refresh: { try await balance.refresh() },
            dollarsBalance: { balance.dollars },
            interval: .zero,
            maxAttempts: attempts
        )
    }

    @Test("No bill shows until a refresh shows the credit")
    func billFollowsTheCredit() async throws {
        let wait = DepositWait()
        wait.arm(currency: .usd, usdRate: 1)
        // The balance read before the swap was 2 USDF; two refreshes still show 2 before 12 lands.
        let balance = FakeBalance(start: 2_000_000, upcoming: [2_000_000, 2_000_000, 12_000_000])
        let observer = Self.observer(wait, balance)

        wait.sweepLanded(usdcQuarks: 10_000_000, dollarsBefore: 2_000_000)
        #expect(wait.receipt == nil)

        await observer.start()?.value

        #expect(balance.refreshes == 3)
        let receipt = try #require(wait.receipt)
        #expect(receipt.amount.value == 10)
    }

    @Test("A failed refresh keeps the pending deposit and the next one finds the credit")
    func failedRefreshKeepsThePendingDeposit() async throws {
        let wait = DepositWait()
        wait.arm(currency: .usd, usdRate: 1)
        let balance = FakeBalance(start: 0, upcoming: [nil, 10_000_000])
        let observer = Self.observer(wait, balance)

        wait.sweepLanded(usdcQuarks: 10_000_000, dollarsBefore: 0)
        await observer.start()?.value

        #expect(balance.refreshes == 2)
        #expect(wait.receipt != nil)
    }

    @Test("A credit that never shows leaves the deposit pending and a later start picks it up")
    func uncreditedDepositStaysPending() async throws {
        let wait = DepositWait()
        wait.arm(currency: .usd, usdRate: 1)
        let balance = FakeBalance(start: 5_000_000, upcoming: [5_000_000, 5_000_000])
        let observer = Self.observer(wait, balance, attempts: 2)

        wait.sweepLanded(usdcQuarks: 10_000_000, dollarsBefore: 5_000_000)
        await observer.start()?.value

        #expect(wait.receipt == nil)
        #expect(wait.pendingCredit != nil)

        // The credit shows on the next refresh, after the first run gave up.
        balance.dollars = 15_000_000
        await observer.start()?.value

        #expect(wait.receipt != nil)
        #expect(wait.pendingCredit == nil)
    }

    @Test("Nothing runs when no credit is pending")
    func idleWithoutPendingCredit() {
        let wait = DepositWait()
        let balance = FakeBalance(start: 0, upcoming: [])
        let observer = Self.observer(wait, balance)

        #expect(observer.start() == nil)
        #expect(balance.refreshes == 0)
    }
}
