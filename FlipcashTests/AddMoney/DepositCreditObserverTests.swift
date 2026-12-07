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
        /// Runs after each refresh with the refresh count, so a test can act while a run is in flight.
        var onRefresh: ((Int) -> Void)?

        init(start: UInt64?, upcoming: [UInt64?]) {
            dollars = start
            self.upcoming = upcoming
        }

        func refresh() async throws {
            refreshes += 1
            defer { onRefresh?(refreshes) }
            guard !upcoming.isEmpty else { return }
            guard let next = upcoming.removeFirst() else { throw RefreshFailed() }
            dollars = next
        }
    }

    private static let owner = PublicKey.generate()!

    private static func arm(_ wait: DepositWait) {
        wait.arm(currency: .usd, usdRate: 1, owner: owner)
    }

    private static func sweep(_ wait: DepositWait, quarks: UInt64, before: UInt64) {
        wait.sweepLanded(UsdcSweepOperation.Report(owner: owner, quarks: quarks, startedAt: .now, dollarsBefore: before))
    }

    private static func observer(_ wait: DepositWait, _ balance: FakeBalance) -> DepositCreditObserver {
        DepositCreditObserver(
            wait: wait,
            owner: owner,
            refresh: { try await balance.refresh() },
            dollarsBalance: { balance.dollars },
            interval: .zero,
            slowInterval: .zero
        )
    }

    @Test("No bill shows until a refresh shows the credit")
    func billFollowsTheCredit() async throws {
        let wait = DepositWait()
        Self.arm(wait)
        // The balance read before the swap was 2 USDF; two refreshes still show 2 before 12 lands.
        let balance = FakeBalance(start: 2_000_000, upcoming: [2_000_000, 2_000_000, 12_000_000])
        let observer = Self.observer(wait, balance)

        Self.sweep(wait, quarks: 10_000_000, before: 2_000_000)
        #expect(wait.receipt == nil)

        await observer.start()?.value

        #expect(balance.refreshes == 3)
        let receipt = try #require(wait.receipt)
        #expect(receipt.amount.value == 10)
    }

    @Test("A failed refresh keeps the pending deposit and the next one finds the credit")
    func failedRefreshKeepsThePendingDeposit() async throws {
        let wait = DepositWait()
        Self.arm(wait)
        let balance = FakeBalance(start: 0, upcoming: [nil, 10_000_000])
        let observer = Self.observer(wait, balance)

        Self.sweep(wait, quarks: 10_000_000, before: 0)
        await observer.start()?.value

        #expect(balance.refreshes == 2)
        #expect(wait.receipt != nil)
    }

    @Test("A credit that shows late is still found, past the old attempt limit")
    func keepsWaitingForALateCredit() async throws {
        let wait = DepositWait()
        Self.arm(wait)
        let late = DepositCreditObserver.fastAttempts * 3
        let balance = FakeBalance(
            start: 5_000_000,
            upcoming: Array(repeating: 5_000_000, count: late) + [15_000_000]
        )
        let observer = Self.observer(wait, balance)

        Self.sweep(wait, quarks: 10_000_000, before: 5_000_000)
        await observer.start()?.value

        #expect(balance.refreshes == late + 1)
        #expect(wait.receipt != nil)
        #expect(wait.pendingCredit == nil)
    }

    @Test("Failing refreshes never end the wait")
    func failingRefreshesKeepTheWaitOpen() async throws {
        let wait = DepositWait()
        Self.arm(wait)
        let failures = DepositCreditObserver.fastAttempts + 5
        let balance = FakeBalance(
            start: 0,
            upcoming: Array(repeating: nil, count: failures) + [10_000_000]
        )
        let observer = Self.observer(wait, balance)

        Self.sweep(wait, quarks: 10_000_000, before: 0)
        await observer.start()?.value

        #expect(balance.refreshes == failures + 1)
        #expect(wait.receipt != nil)
    }

    @Test("The foreground starts a run for a pending credit even when no run was paused")
    func resumeStartsAnyPendingCredit() async throws {
        let wait = DepositWait()
        Self.arm(wait)
        let balance = FakeBalance(start: 5_000_000, upcoming: [15_000_000])
        let observer = Self.observer(wait, balance)
        Self.sweep(wait, quarks: 10_000_000, before: 5_000_000)

        // The app went to the background and came back with no run live.
        observer.pause()
        await observer.resume()?.value

        #expect(wait.receipt != nil)
        #expect(wait.pendingCredit == nil)
    }

    @Test("Leaving the deposit screen keeps the run, and the bill goes to the screen in front")
    func leavingTheScreenKeepsTheRun() async throws {
        let wait = DepositWait()
        let (root, request, deposit) = (UUID(), UUID(), UUID())
        [root, request, deposit].forEach(wait.addHost)
        Self.arm(wait)
        let balance = FakeBalance(start: 5_000_000, upcoming: [5_000_000, 15_000_000])
        let observer = Self.observer(wait, balance)
        // Back to Request after the first refresh: the deposit screen's host goes away.
        balance.onRefresh = { count in
            if count == 1 { wait.removeHost(deposit) }
        }

        Self.sweep(wait, quarks: 10_000_000, before: 5_000_000)
        await observer.start()?.value

        #expect(balance.refreshes == 2)
        #expect(wait.receipt != nil)
        #expect(wait.isFrontHost(request))
    }

    @Test("Signing out stops the run and keeps the deposit pending")
    func stopEndsTheRun() async throws {
        let wait = DepositWait()
        Self.arm(wait)
        let balance = FakeBalance(start: 5_000_000, upcoming: Array(repeating: 5_000_000, count: 50))
        let observer = Self.observer(wait, balance)
        balance.onRefresh = { count in
            if count == 3 { observer.stop() }
        }

        Self.sweep(wait, quarks: 10_000_000, before: 5_000_000)
        await observer.start()?.value

        #expect(balance.refreshes == 3)
        #expect(wait.pendingCredit != nil)
        #expect(wait.receipt == nil)
        #expect(!observer.isRunning)
    }

    @Test("Pausing for the background stops the run and the foreground continues it")
    func pauseThenResume() async throws {
        let wait = DepositWait()
        Self.arm(wait)
        // Two queued refreshes; after that a refresh leaves the balance as the test sets it.
        let balance = FakeBalance(start: 5_000_000, upcoming: [5_000_000, 5_000_000])
        let observer = Self.observer(wait, balance)
        balance.onRefresh = { count in
            if count == 2 { observer.pause() }
        }

        Self.sweep(wait, quarks: 10_000_000, before: 5_000_000)
        await observer.start()?.value
        #expect(balance.refreshes == 2)
        #expect(!observer.isRunning)

        balance.onRefresh = nil
        balance.dollars = 15_000_000
        await observer.resume()?.value

        #expect(wait.receipt != nil)
        #expect(wait.pendingCredit == nil)
    }

    @Test("A credit that becomes pending in the background is not polled until the foreground")
    func startWhilePausedWaitsForTheForeground() async throws {
        let wait = DepositWait()
        Self.arm(wait)
        let balance = FakeBalance(start: 5_000_000, upcoming: [15_000_000])
        let observer = Self.observer(wait, balance)

        // The app goes to the background, then a sweep that was in flight lands and asks for a run,
        // as onSweepCompleted and the deposit screen's poll do.
        observer.pause()
        Self.sweep(wait, quarks: 10_000_000, before: 5_000_000)
        #expect(observer.start() == nil)
        #expect(!observer.isRunning)
        #expect(balance.refreshes == 0)

        // Back in the foreground the run starts and the bill lands.
        await observer.resume()?.value
        #expect(balance.refreshes == 1)
        #expect(wait.receipt != nil)
        #expect(wait.pendingCredit == nil)
    }

    @Test("An observer made while the app is in the background waits for the foreground")
    func createdPausedWaitsForTheForeground() async throws {
        let wait = DepositWait()
        Self.arm(wait)
        let balance = FakeBalance(start: 5_000_000, upcoming: [15_000_000])
        let observer = DepositCreditObserver(
            wait: wait,
            owner: Self.owner,
            refresh: { try await balance.refresh() },
            dollarsBalance: { balance.dollars },
            paused: true,
            interval: .zero,
            slowInterval: .zero
        )

        Self.sweep(wait, quarks: 10_000_000, before: 5_000_000)
        #expect(observer.start() == nil)
        #expect(balance.refreshes == 0)

        await observer.resume()?.value
        #expect(wait.receipt != nil)
    }

    @Test("The foreground starts nothing when no credit is pending")
    func resumeWithoutPause() {
        let wait = DepositWait()
        let balance = FakeBalance(start: 0, upcoming: [])
        let observer = Self.observer(wait, balance)

        #expect(observer.resume() == nil)
        #expect(balance.refreshes == 0)
    }

    @Test("The pause between refreshes slows after the fast attempts")
    func backoff() {
        let fast = Duration.seconds(3)
        let slow = Duration.seconds(15)
        #expect(DepositCreditObserver.delay(afterAttempt: 1, interval: fast, slowInterval: slow) == fast)
        #expect(DepositCreditObserver.delay(afterAttempt: DepositCreditObserver.fastAttempts, interval: fast, slowInterval: slow) == fast)
        #expect(DepositCreditObserver.delay(afterAttempt: DepositCreditObserver.fastAttempts + 1, interval: fast, slowInterval: slow) == slow)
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
