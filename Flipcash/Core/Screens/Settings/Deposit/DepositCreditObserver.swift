//
//  DepositCreditObserver.swift
//  Flipcash
//

import Foundation
import FlipcashCore

private let logger = Logger(label: "flipcash.deposit-credit")

/// Refreshes the balance until a swept deposit's credit shows, then lets the wait show its bill.
/// The container owns it, so it keeps checking after the deposit screen is gone.
@MainActor
final class DepositCreditObserver {

    /// How often the balance is refreshed while a credit is pending.
    nonisolated static let interval: Duration = .seconds(3)

    /// How many refreshes one run makes before it stops and waits for the next poll.
    nonisolated static let maxAttempts = 20

    private let wait: DepositWait
    private let owner: PublicKey
    private let refresh: @MainActor () async throws -> Void
    private let dollarsBalance: @MainActor () -> UInt64?
    private let interval: Duration
    private let maxAttempts: Int
    private var task: Task<Void, Never>?

    /// Creates an observer for `owner`'s part of `wait`. `refresh` fetches the owner's balances and
    /// `dollarsBalance` reads the Dollars quarks they left in the wallet.
    init(
        wait: DepositWait,
        owner: PublicKey,
        refresh: @escaping @MainActor () async throws -> Void,
        dollarsBalance: @escaping @MainActor () -> UInt64?,
        interval: Duration = DepositCreditObserver.interval,
        maxAttempts: Int = DepositCreditObserver.maxAttempts
    ) {
        self.wait = wait
        self.owner = owner
        self.refresh = refresh
        self.dollarsBalance = dollarsBalance
        self.interval = interval
        self.maxAttempts = max(1, maxAttempts)
    }

    /// Starts refreshing while a swept deposit waits for its credit; a run already in flight is
    /// returned instead of started again, and nothing runs when no credit is pending.
    @discardableResult
    func start() -> Task<Void, Never>? {
        if let task { return task }
        guard wait.pendingCredit != nil else { return nil }
        let task = Task { [weak self] in
            await self?.run()
            self?.task = nil
        }
        self.task = task
        return task
    }

    private func run() async {
        var lastError: (any Error)?
        for attempt in 1...maxAttempts {
            guard wait.pendingCredit != nil else { return }
            do {
                try await refresh()
                lastError = nil
            } catch {
                lastError = error
                logger.warning("Balance refresh for a swept deposit failed", metadata: [
                    "attempt": "\(attempt)",
                    "error": "\(error)",
                ])
            }
            wait.balanceObserved(owner: owner, dollarsQuarks: dollarsBalance() ?? 0)
            guard wait.pendingCredit != nil else { return }
            if attempt < maxAttempts {
                try? await Task.sleep(for: interval)
            }
        }
        logger.warning("Swept deposit not credited yet", metadata: [
            "attempts": "\(maxAttempts)",
        ])
        // One capture per run, so a refresh that keeps failing doesn't flood the reporter.
        if let lastError {
            await ErrorReporting.captureError(lastError, reason: "Balance refresh for a swept deposit failed")
        }
    }
}
