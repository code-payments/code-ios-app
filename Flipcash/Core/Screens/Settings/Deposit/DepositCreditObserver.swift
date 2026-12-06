//
//  DepositCreditObserver.swift
//  Flipcash
//

import Foundation
import FlipcashCore

private let logger = Logger(label: "flipcash.deposit-credit")

/// Refreshes the balance until a swept deposit's credit shows, then lets the wait show its bill.
/// It has no attempt limit: a run ends when the credit lands, or when ``stop()`` or ``pause()``
/// cancels it. The container owns it, so it keeps checking after the deposit screen is gone, and
/// the bill shows over whatever screen is in front.
@MainActor
final class DepositCreditObserver {

    /// How often the balance is refreshed during the first ``fastAttempts`` refreshes of a run.
    nonisolated static let interval: Duration = .seconds(3)

    /// How often the balance is refreshed once ``fastAttempts`` refreshes haven't shown the credit.
    nonisolated static let slowInterval: Duration = .seconds(15)

    /// How many refreshes one run makes at ``interval`` before it slows to ``slowInterval``.
    nonisolated static let fastAttempts = 20

    /// How many refreshes in a row must fail before one is reported; a streak reports once.
    nonisolated static let reportedFailureStreak = 5

    /// The pause after refresh number `attempt` of a run: `interval` until ``fastAttempts`` is
    /// spent, `slowInterval` after.
    nonisolated static func delay(afterAttempt attempt: Int, interval: Duration, slowInterval: Duration) -> Duration {
        attempt <= fastAttempts ? interval : slowInterval
    }

    private let wait: DepositWait
    private let owner: PublicKey
    private let refresh: @MainActor () async throws -> Void
    private let dollarsBalance: @MainActor () -> UInt64?
    private let interval: Duration
    private let slowInterval: Duration
    private var task: Task<Void, Never>?
    /// Tells a finished run whether it is still the current one, so a run that was stopped and
    /// replaced doesn't clear its replacement.
    private var generation = 0
    /// Whether the app is in the background. Nothing refreshes while it is: ``start()`` does
    /// nothing, and ``resume()`` clears it and starts the run.
    private(set) var isPaused: Bool

    /// Whether a run is refreshing the balance now.
    var isRunning: Bool { task != nil }

    /// Creates an observer for `owner`'s part of `wait`. `refresh` fetches the owner's balances and
    /// `dollarsBalance` reads the Dollars quarks they left in the wallet. Pass `paused` when the app
    /// is in the background as the observer is made, so nothing runs until ``resume()``.
    init(
        wait: DepositWait,
        owner: PublicKey,
        refresh: @escaping @MainActor () async throws -> Void,
        dollarsBalance: @escaping @MainActor () -> UInt64?,
        paused: Bool = false,
        interval: Duration = DepositCreditObserver.interval,
        slowInterval: Duration = DepositCreditObserver.slowInterval
    ) {
        self.wait = wait
        self.owner = owner
        self.refresh = refresh
        self.dollarsBalance = dollarsBalance
        self.isPaused = paused
        self.interval = interval
        self.slowInterval = slowInterval
    }

    /// Starts refreshing while a swept deposit waits for its credit; a run already in flight is
    /// returned instead of started again, and nothing runs when no credit is pending or the app is
    /// in the background. A sweep that lands in the background calls this too; its credit is then
    /// picked up by ``resume()``.
    @discardableResult
    func start() -> Task<Void, Never>? {
        if let task { return task }
        guard !isPaused, wait.pendingCredit != nil else { return nil }
        generation += 1
        let current = generation
        let task = Task { [weak self] in
            await self?.run()
            guard let self, generation == current else { return }
            self.task = nil
        }
        self.task = task
        return task
    }

    /// Ends the run because the user signed out. Leaving the deposit screen doesn't stop it.
    func stop() {
        cancelRun()
    }

    /// Ends the run because the app went to the background, where it can't refresh, and keeps any
    /// later ``start()`` from running until ``resume()``. The pending credit is kept.
    func pause() {
        isPaused = true
        cancelRun()
    }

    /// Starts a run as the app comes to the foreground while a swept deposit still waits for its
    /// credit, or returns nil when none does.
    @discardableResult
    func resume() -> Task<Void, Never>? {
        isPaused = false
        return start()
    }

    private func cancelRun() {
        task?.cancel()
        task = nil
    }

    private func run() async {
        var attempt = 0
        var failures = 0
        while !Task.isCancelled, wait.pendingCredit != nil {
            attempt += 1
            do {
                try await refresh()
                failures = 0
            } catch {
                // A cancelled run's refresh fails because it was cancelled, not because it broke.
                guard !Task.isCancelled else { return }
                failures += 1
                logger.warning("Balance refresh for a swept deposit failed", metadata: [
                    "attempt": "\(attempt)",
                    "error": "\(error)",
                ])
                // A streak reports once, so a refresh that keeps failing doesn't flood the reporter.
                if failures == Self.reportedFailureStreak {
                    await ErrorReporting.captureError(error, reason: "Balance refresh for a swept deposit failed")
                }
            }
            guard !Task.isCancelled else { return }
            if let dollars = dollarsBalance() {
                wait.balanceObserved(owner: owner, dollarsQuarks: dollars)
            }
            guard wait.pendingCredit != nil else { return }
            do {
                try await Task.sleep(for: Self.delay(afterAttempt: attempt, interval: interval, slowInterval: slowInterval))
            } catch {
                return
            }
        }
    }
}
