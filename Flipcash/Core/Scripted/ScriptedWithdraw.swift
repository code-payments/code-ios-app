//
//  ScriptedWithdraw.swift
//  Flipcash
//

#if DEBUG
import FlipcashCore
import FlipcashStore
import Foundation

/// Which launches may run Withdraw v2 against the scripted server.
enum ScriptedWithdraw {

    /// The scenarios the harness serves from start to finish. The restart ones are left out: the
    /// throwaway key lives in process memory, so no relaunch can sign in to the same account.
    nonisolated static let scenarioIDs: Set = [
        "withdraw-dollars",
        "withdraw-mixed",
        "withdraw-full-balance",
        "withdraw-near-minimum",
        "withdraw-two-sales",
        "withdraw-pending",
        "withdraw-changed-terms",
        "withdraw-pool-fee-changed",
        "withdraw-flat-fee-changed",
        "withdraw-flat-fee-unavailable",
    ]

    /// Whether this launch may treat sales as settled by the server.
    @MainActor
    static func isAllowed(
        scenarioID: String? = ScriptedMode.strictScenarioID,
        isArmed: Bool = ScriptedMode.isArmed
    ) -> Bool {
        guard isArmed, let scenarioID else { return false }
        return scenarioIDs.contains(scenarioID)
    }
}

/// The session's withdrawal calls, sent to the in-process server, which credits a sale's Dollars
/// before it calls the sale finalized. That is the only server the app can say so about.
final class ScriptedWithdrawCalls: WithdrawSessionCalls {

    private let session: any WithdrawSessionCalls

    /// Nil unless the launch serves a strict withdrawal scenario.
    init?(session: any WithdrawSessionCalls, isAllowed: Bool = ScriptedWithdraw.isAllowed()) {
        guard isAllowed else { return nil }
        self.session = session
    }

    var withdrawConversions: WithdrawConversions { session.withdrawConversions }

    func fetchHoldings() async throws -> [PublicKey: UInt64] {
        try await session.fetchHoldings()
    }

    func fetchEveryPrimaryAccount() async throws -> [AccountInfo] {
        try await session.fetchEveryPrimaryAccount()
    }

    func storeHoldings(_ accounts: [AccountInfo], at now: Date) async throws -> [PublicKey: UInt64] {
        try await session.storeHoldings(accounts, at: now)
    }

    func refreshMintMetadata(mint: PublicKey) async throws -> StoredMintMetadata {
        try await session.refreshMintMetadata(mint: mint)
    }

    func refreshUserFlags() async throws -> UserFlags {
        try await session.refreshUserFlags()
    }

    func sell(amount: ExchangedFiat, verifiedState: VerifiedState, in mint: PublicKey, swapId: SwapId, fundingIntentID: PublicKey, capsToBalance: Bool, maxProofAge: TimeInterval?, mayFund: (@Sendable () -> Bool)?) async throws -> SwapId {
        try await session.sell(
            amount: amount,
            verifiedState: verifiedState,
            in: mint,
            swapId: swapId,
            fundingIntentID: fundingIntentID,
            capsToBalance: capsToBalance,
            maxProofAge: maxProofAge,
            mayFund: mayFund
        )
    }

    func withdrawAsUSDC(amount: ExchangedFiat, verifiedState: VerifiedState, destinationOwner: PublicKey, fee: TokenAmount, swapId: SwapId, fundingIntentID: PublicKey, mayFund: (@Sendable () -> Bool)?) async throws -> SwapId {
        try await session.withdrawAsUSDC(
            amount: amount,
            verifiedState: verifiedState,
            destinationOwner: destinationOwner,
            fee: fee,
            swapId: swapId,
            fundingIntentID: fundingIntentID,
            mayFund: mayFund
        )
    }

    func everyPendingSwap() async throws -> [SwapMetadata] {
        try await session.everyPendingSwap()
    }

    func fundCreatedWithdrawal(swapId: SwapId, fundingIntentID: PublicKey, amount: ExchangedFiat, to toMint: PublicKey, verifiedState: VerifiedState, mayFund: (@Sendable () -> Bool)?) async throws {
        try await session.fundCreatedWithdrawal(
            swapId: swapId,
            fundingIntentID: fundingIntentID,
            amount: amount,
            to: toMint,
            verifiedState: verifiedState,
            mayFund: mayFund
        )
    }

    func swapMetadata(swapId: SwapId) async throws -> SwapMetadata? {
        try await session.swapMetadata(swapId: swapId)
    }

    func pollSwapState(swapId: SwapId, maxAttempts: Int, interval: Duration) async throws -> SwapMetadata {
        try await session.pollSwapState(swapId: swapId, maxAttempts: maxAttempts, interval: interval)
    }

    func updatePostTransaction() {
        session.updatePostTransaction()
    }
}
#endif
