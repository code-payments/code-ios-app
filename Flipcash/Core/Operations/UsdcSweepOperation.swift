//
//  UsdcSweepOperation.swift
//  Flipcash
//

import Foundation
import FlipcashCore

private nonisolated let logger = Logger(label: "flipcash.usdc-sweep")

/// Converts the user's USDC ATA balance into USDF via `StatelessSwap`.
/// Re-entrant invocations while a sweep is in flight are skipped.
actor UsdcSweepOperation {

    private let accountFetcher: any AssociatedTokenAccountFetching
    private let swapper: any StatelessSwapping
    private let ownerKeyPair: KeyPair
    private let timer: AddMoneyTimer?
    private let dollarsBalance: @Sendable () async -> UInt64?
    private let onSweepCompleted: @Sendable (Report) async -> Void
    private let cancellation = SweepCancellation()

    private var isRunning = false

    /// What a finished sweep tells its callback.
    struct Report: Sendable, Equatable {
        /// The owner whose USDC was swept.
        let owner: PublicKey
        /// The USDC quarks swept, the sum of every transfer at the ATA when the sweep read it.
        let quarks: UInt64
        /// When the sweep started, before it read the ATA. A wait armed after this moment can't
        /// own the funds the sweep found.
        let startedAt: ContinuousClock.Instant
        /// The owner's Dollars quarks read just before the swap, so a later balance above it
        /// shows the swap's credit.
        let dollarsBefore: UInt64
    }

    /// Creates a sweep for `ownerKeyPair`. `dollarsBalance` reads the owner's Dollars quarks fresh
    /// from the server and runs once per sweep, just before the swap; `nil` means they couldn't be
    /// read, and the sweep then leaves the USDC for the next trigger.
    init(
        accountFetcher: any AssociatedTokenAccountFetching,
        swapper: any StatelessSwapping,
        ownerKeyPair: KeyPair,
        timer: AddMoneyTimer? = nil,
        dollarsBalance: @escaping @Sendable () async -> UInt64?,
        onSweepCompleted: @escaping @Sendable (_ report: Report) async -> Void
    ) {
        self.accountFetcher = accountFetcher
        self.swapper = swapper
        self.ownerKeyPair = ownerKeyPair
        self.timer = timer
        self.dollarsBalance = dollarsBalance
        self.onSweepCompleted = onSweepCompleted
    }

    /// The Dollars quarks `read` finds after `refresh` fetched the balances, for `dollarsBalance`.
    /// A refresh that fails gives `nil`; one that succeeds with no Dollars account gives zero.
    static func dollarsAfterRefresh(
        refresh: () async throws -> Void,
        read: () async -> UInt64?
    ) async -> UInt64? {
        do {
            try await refresh()
        } catch {
            logger.warning("Dollars balance refresh before a USDC sweep failed", metadata: [
                "error": "\(error)",
            ])
            return nil
        }
        return await read() ?? 0
    }

    /// Spawns the sweep task and returns it. No-op when one is already in flight.
    @discardableResult
    nonisolated func start() -> Task<Void, Never> {
        Task { await run() }
    }

    /// Marks the operation as cancelled. Any in-flight sweep runs to
    /// completion (the gRPC stream isn't interrupted), but the completion
    /// callback is skipped so a logged-out session can't be touched. Called
    /// from `SessionAuthenticator.logout()` before tearing down the container.
    nonisolated func cancel() {
        cancellation.cancel()
    }

    private func run() async {
        guard !isRunning else {
            logger.info("Skipping USDC sweep — already in flight")
            return
        }
        isRunning = true
        defer { isRunning = false }

        let startedAt = ContinuousClock.now
        do {
            guard let account = try await accountFetcher.fetchAssociatedTokenAccount(
                owner: ownerKeyPair,
                mint: .usdc
            ) else {
                logger.info("No USDC ATA found — nothing to sweep")
                return
            }

            guard !cancellation.isCancelled else {
                logger.info("USDC sweep cancelled before swap")
                return
            }

            guard account.quarks > 0 else {
                logger.info("USDC ATA balance is zero — nothing to sweep")
                return
            }

            timer?.mark(.usdcSeen)

            logger.info("Sweeping USDC balance", metadata: [
                "quarks": "\(account.quarks)",
                "owner": "\(ownerKeyPair.publicKey.base58)",
            ])

            // Read before the swap: any later balance refresh would make a balance above this
            // mean the swap credited, and a read after the swap could already include the credit.
            // Without it the credit can't be told apart, so the USDC waits for the next trigger.
            guard let dollarsBefore = await dollarsBalance() else {
                logger.info("Dollars balance unreadable — leaving USDC for the next sweep")
                return
            }

            guard !cancellation.isCancelled else {
                logger.info("USDC sweep cancelled before swap")
                return
            }

            let result = try await swap(quarks: account.quarks)
            timer?.mark(.swapped)

            logger.info("USDC sweep completed", metadata: [
                "signature": "\(result.signature.base58)",
            ])

            guard !cancellation.isCancelled else {
                logger.info("USDC sweep cancelled, skipping completion callback")
                return
            }

            await onSweepCompleted(Report(
                owner: ownerKeyPair.publicKey,
                quarks: account.quarks,
                startedAt: startedAt,
                dollarsBefore: dollarsBefore
            ))
        } catch {
            logger.error("USDC sweep failed", metadata: [
                "error": "\(error)",
            ])
            await ErrorReporting.captureError(error, reason: "USDC sweep failed")
        }
    }

    /// Retrying, caller-driven sweep: polls the USDC ATA until a balance
    /// lands, converts it, and returns `true`; returns `false` when the
    /// attempts are exhausted. Does not fire `onSweepCompleted` — the caller
    /// owns the post-transaction refresh.
    ///
    /// - Parameters:
    ///   - expectedAtLeast: Minimum USDC that must be present before sweeping.
    ///     Defaults to any positive balance.
    ///   - maxAttempts: Number of fetch attempts before giving up (clamped to ≥1).
    ///   - backoff: Delay between attempts.
    func sweepUntilConverted(
        expectedAtLeast: TokenAmount? = nil,
        maxAttempts: Int,
        backoff: Duration
    ) async -> Bool {
        let attempts = max(1, maxAttempts)
        let required = max(expectedAtLeast?.quarks ?? 1, 1)
        var lastError: (any Error)?

        for attempt in 1...attempts {
            if Task.isCancelled || cancellation.isCancelled {
                logger.info("Retrying USDC sweep cancelled", metadata: [
                    "attempt": "\(attempt)",
                ])
                return false
            }

            do {
                let account = try await accountFetcher.fetchAssociatedTokenAccount(
                    owner: ownerKeyPair,
                    mint: .usdc
                )
                let available = account?.quarks ?? 0

                if available >= required {
                    timer?.mark(.usdcSeen)
                    logger.info("Retrying USDC sweep found balance, converting", metadata: [
                        "attempt": "\(attempt)",
                        "quarks": "\(available)",
                        "owner": "\(ownerKeyPair.publicKey.base58)",
                    ])

                    let result = try await swap(quarks: available)
                    timer?.mark(.swapped)

                    logger.info("Retrying USDC sweep completed", metadata: [
                        "signature": "\(result.signature.base58)",
                        "attempt": "\(attempt)",
                    ])
                    return true
                }
            } catch {
                lastError = error
                logger.error("Retrying USDC sweep attempt failed", metadata: [
                    "attempt": "\(attempt)",
                    "error": "\(error)",
                ])
            }

            if attempt < attempts {
                try? await Task.sleep(for: backoff)
            }
        }

        logger.warning("Retrying USDC sweep exhausted attempts without converting", metadata: [
            "attempts": "\(attempts)",
            "requiredQuarks": "\(required)",
        ])
        // One capture for the whole retry loop — per-attempt captures flood
        // Bugsnag when the RPC is down.
        if let lastError {
            await ErrorReporting.captureError(lastError, reason: "Retrying USDC sweep attempts failed")
        }
        return false
    }

    /// Swaps `quarks` of USDC to USDF for the owner and returns the result.
    private func swap(quarks: UInt64) async throws -> StatelessSwapResult {
        try await swapper.statelessSwap(
            fromMint: .usdc,
            toMint: .usdf,
            amount: TokenAmount(quarks: quarks, mint: .usdc),
            owner: ownerKeyPair
        )
    }
}

/// Thread-safe cancellation flag shared between the actor's async `run()` and
/// the synchronous `nonisolated cancel()` (called from `logout()`).
private nonisolated final class SweepCancellation: @unchecked Sendable {
    private let lock = NSLock()
    private var cancelled = false

    var isCancelled: Bool {
        lock.lock()
        defer { lock.unlock() }
        return cancelled
    }

    func cancel() {
        lock.lock()
        cancelled = true
        lock.unlock()
    }
}
