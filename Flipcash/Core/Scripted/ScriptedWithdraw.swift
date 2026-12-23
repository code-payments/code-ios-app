//
//  ScriptedWithdraw.swift
//  Flipcash
//

#if DEBUG
import FlipcashCore
import FlipcashStore
import SwiftUI

/// Opens the production Withdraw v2 flow for a scripted UI test. Only a strict withdrawal scenario
/// served in this process can present it; every other launch leaves the URL doing nothing.
@MainActor
@Observable
final class ScriptedWithdraw {

    static let shared = ScriptedWithdraw()

    /// The URL a scripted UI test opens once signed in.
    nonisolated static let triggerURL = URL(string: "flipcash://e2e-scripted-withdraw")!

    /// The scenarios the harness serves from start to finish. The restart ones are left out: the
    /// throwaway key lives in process memory, so no relaunch can sign in to the same account.
    nonisolated static let scenarioIDs: Set = [
        "withdraw-dollars",
        "withdraw-mixed",
        "withdraw-two-sales",
        "withdraw-pending",
        "withdraw-changed-terms",
        "withdraw-pool-fee-changed",
        "withdraw-flat-fee-changed",
        "withdraw-flat-fee-unavailable",
    ]

    private(set) var isPresented = false

    /// Whether this launch may open the flow, and may treat sales as settled by the server.
    static func isAllowed(
        scenarioID: String? = ScriptedMode.strictScenarioID,
        isArmed: Bool = ScriptedMode.isArmed
    ) -> Bool {
        guard isArmed, let scenarioID else { return false }
        return scenarioIDs.contains(scenarioID)
    }

    /// Opens the flow when the launch allows it and an account is signed in.
    func present(isSignedIn: Bool, isAllowed: Bool = ScriptedWithdraw.isAllowed()) {
        guard isSignedIn, isAllowed else { return }
        isPresented = true
    }

    /// Closes the flow.
    func dismiss() {
        isPresented = false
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

    var withdrawConversions: WithdrawConversions { .available }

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

    func sell(amount: ExchangedFiat, verifiedState: VerifiedState, in mint: PublicKey, swapId: SwapId, fundingIntentID: PublicKey, capsToBalance: Bool, maxProofAge: TimeInterval?) async throws -> SwapId {
        try await session.sell(
            amount: amount,
            verifiedState: verifiedState,
            in: mint,
            swapId: swapId,
            fundingIntentID: fundingIntentID,
            capsToBalance: capsToBalance,
            maxProofAge: maxProofAge
        )
    }

    func withdrawAsUSDC(amount: ExchangedFiat, verifiedState: VerifiedState, destinationOwner: PublicKey, fee: TokenAmount, swapId: SwapId, fundingIntentID: PublicKey) async throws -> SwapId {
        try await session.withdrawAsUSDC(
            amount: amount,
            verifiedState: verifiedState,
            destinationOwner: destinationOwner,
            fee: fee,
            swapId: swapId,
            fundingIntentID: fundingIntentID
        )
    }

    func pendingSwaps() async throws -> [SwapMetadata] {
        try await session.pendingSwaps()
    }

    func fundCreatedWithdrawal(swapId: SwapId, fundingIntentID: PublicKey, amount: ExchangedFiat, to toMint: PublicKey, verifiedState: VerifiedState) async throws {
        try await session.fundCreatedWithdrawal(
            swapId: swapId,
            fundingIntentID: fundingIntentID,
            amount: amount,
            to: toMint,
            verifiedState: verifiedState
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

/// Covers the signed-in app with Withdraw v2 while a scripted test has it open.
struct ScriptedWithdrawCover: ViewModifier {

    let session: Session

    func body(content: Content) -> some View {
        content.fullScreenCover(isPresented: .constant(ScriptedWithdraw.shared.isPresented)) {
            if let calls = ScriptedWithdrawCalls(session: session) {
                WithdrawV2Screen(onExit: ScriptedWithdraw.shared.dismiss, calls: calls)
            }
        }
    }
}
#endif
