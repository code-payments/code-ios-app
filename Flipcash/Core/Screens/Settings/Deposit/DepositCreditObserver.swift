//
//  DepositCreditObserver.swift
//  Flipcash
//

import Foundation
import FlipcashCore

private let logger = Logger(label: "flipcash.deposit-credit")

/// Refreshes the balance until a swept deposit's credit shows, then lets the wait show its bill.
/// It has no attempt limit: a run ends when the credit lands, or when ``stop()`` or ``pause()``
/// cancels it. The container owns it, so it keeps checking after the deposit screen is gone unless
/// that screen stops it.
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
    /// Set by ``pause()`` when it cut a run short, so ``resume()`` continues only what it paused.
    private var resumesOnForeground = false

    /// Whether a run is refreshing the balance now.
    var isRunning: Bool { task != nil }

    /// Creates an observer for `owner`'s part of `wait`. `refresh` fetches the owner's balances and
    /// `dollarsBalance` reads the Dollars quarks they left in the wallet.
    init(
        wait: DepositWait,
        owner: PublicKey,
        refresh: @escaping @MainActor () async throws -> Void,
        dollarsBalance: @escaping @MainActor () -> UInt64?,
        interval: Duration = DepositCreditObserver.interval,
        slowInterval: Duration = DepositCreditObserver.slowInterval
    ) {
        self.wait = wait
        self.owner = owner
        self.refresh = refresh
        self.dollarsBalance = dollarsBalance
        self.interval = interval
        self.slowInterval = slowInterval
    }

    /// Starts refreshing while a swept deposit waits for its credit; a run already in flight is
    /// returned instead of started again, and nothing runs when no credit is pending.
    @discardableResult
    func start() -> Task<Void, Never>? {
        if let task { return task }
        guard wait.pendingCredit != nil else { return nil }
        resumesOnForeground = false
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

    /// Ends the run because the user left the flow or signed out. The deposit stays pending, so
    /// the next sweep or re-entering the flow starts a new run, and ``resume()`` does nothing.
    func stop() {
        resumesOnForeground = false
        cancelRun()
    }

    /// Ends the run because the app went to the background, where it can't refresh. ``resume()``
    /// continues it, and does so only for a run that was live.
    func pause() {
        guard task != nil else { return }
        resumesOnForeground = true
        cancelRun()
    }

    /// Starts again the run ``pause()`` ended, or returns nil when none was paused.
    @discardableResult
    func resume() -> Task<Void, Never>? {
        guard resumesOnForeground else { return nil }
        resumesOnForeground = false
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
            wait.balanceObserved(owner: owner, dollarsQuarks: dollarsBalance() ?? 0)
            guard wait.pendingCredit != nil else { return }
            do {
                try await Task.sleep(for: Self.delay(afterAttempt: attempt, interval: interval, slowInterval: slowInterval))
            } catch {
                return
            }
        }
    }
}
