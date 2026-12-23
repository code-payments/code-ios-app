//
//  SessionWithdrawTransport.swift
//  Flipcash
//

import Foundation
import FlipcashCore

/// Withdraw v2's calls on the live session: sells priced the way Convert prices them, at a fresh
/// pin for the source mint, and the USDC send through `Session.withdrawAsUSDC` under the kept ids.
@MainActor
final class SessionWithdrawTransport: WithdrawTransport {

    /// Polls at the inline swap cadence 120 times per sell: 30 seconds of sleeps plus one
    /// `GetSwap` call each, as collection funding does.
    static let sellPollAttempts = 120
    /// The send adds a USDF→USDC swap and a transfer out, so it gets twice the sell's budget.
    static let sendPollAttempts = 240

    private let session: Session
    private let ratesController: RatesController
    /// Swaps this transport started as sends, so the wait uses the send's longer budget.
    private var sendSwapIDs: Set<SwapId> = []

    init(session: Session, ratesController: RatesController) {
        self.session = session
        self.ratesController = ratesController
    }

    /// The coordinator for this session, with the account's kept attempt.
    static func coordinator(session: Session, ratesController: RatesController, defaults: UserDefaults = .standard) -> WithdrawSubmissionCoordinator {
        WithdrawSubmissionCoordinator(
            transport: SessionWithdrawTransport(session: session, ratesController: ratesController),
            store: WithdrawSubmissionStore(userID: session.userID, defaults: defaults)
        )
    }

    func refreshedFunds() async throws -> WithdrawEntryFunds {
        try await session.fetchBalance()
        guard let funds = WithdrawEntryFunds.current(session: session, ratesController: ratesController) else {
            throw WithdrawTransportError.rateUnavailable
        }
        return funds
    }

    func sell(source: PublicKey, micros: Int64, currency: CurrencyCode, swapID: SwapId, fundingIntentID: PublicKey) async throws {
        let fiat = FiatAmount(value: Decimal(micros) / 1_000_000, currency: currency)
        guard let pin = await ratesController.currentPinnedState(for: currency, mint: source),
              let amount = session.price(fiat, mint: source, at: pin) else {
            throw WithdrawTransportError.rateUnavailable
        }
        _ = try await session.sell(amount: amount, verifiedState: pin, in: source, swapId: swapID, fundingIntentID: fundingIntentID)
    }

    func send(amountMicros: Int64, feeMicros: Int64, currency: CurrencyCode, destination: PublicKey, swapID: SwapId, fundingIntentID: PublicKey) async throws {
        guard let pin = await ratesController.currentPinnedState(for: currency, mint: .usdf),
              let dollars = session.balance(for: .usdf),
              let funds = WithdrawEntryFunds.current(session: session, ratesController: ratesController) else {
            throw WithdrawTransportError.rateUnavailable
        }
        // The same check the coordinator ran before any money moved, repeated against the fee
        // that is about to be signed, so neither can have changed in between.
        guard funds.currency == currency,
              funds.feeMicros == feeMicros,
              funds.dollarsMicros >= amountMicros else {
            throw WithdrawTransportError.quoteChanged
        }
        // Clamped to the Dollars held, so display rounding can never ask more quarks than exist.
        // The check above leaves only rounding for the clamp to remove.
        guard let amount = ExchangedFiat.compute(
            fromEntered: FiatAmount(value: Decimal(amountMicros) / 1_000_000, currency: currency),
            rate: pin.rate,
            mint: .usdf,
            supplyQuarks: 0,
            balance: dollars.usdf,
            tokenBalanceQuarks: dollars.quarks
        ) else {
            throw WithdrawTransportError.rateUnavailable
        }
        let fee = session.userFlags?.withdrawalFeeAmount ?? .zero(mint: .usdf)
        sendSwapIDs.insert(swapID)
        try await session.withdrawAsUSDC(
            amount: amount,
            verifiedState: pin,
            destinationOwner: destination,
            fee: fee,
            swapId: swapID,
            fundingIntentID: fundingIntentID
        )
        session.updatePostTransaction()
    }

    func pendingSwaps() async throws -> [PendingCollectionSwap] {
        try await session.pendingSwaps().map { metadata in
            let parameters = metadata.verifiedMetadata.clientParameters
            let fundingIntentID: PublicKey?
            if case .submitIntent(let id) = parameters.fundingSource {
                fundingIntentID = id
            } else {
                fundingIntentID = nil
            }
            return PendingCollectionSwap(
                swapID: metadata.swapId,
                fundingIntentID: fundingIntentID,
                fromMint: metadata.fromMint,
                toMint: metadata.toMint,
                fundingQuarks: parameters.amount.quarks + parameters.feeAmount.quarks
            )
        }
    }

    func fund(_ pending: PendingCollectionSwap, fundingIntentID: PublicKey, currency: CurrencyCode) async throws {
        guard let pin = await ratesController.currentPinnedState(for: currency, mint: pending.fromMint) else {
            throw WithdrawTransportError.rateUnavailable
        }
        try await session.fundCreatedSwap(
            swapId: pending.swapID,
            fundingIntentID: fundingIntentID,
            quarks: pending.fundingQuarks,
            from: pending.fromMint,
            to: pending.toMint,
            verifiedState: pin
        )
    }

    func state(of swapID: SwapId) async throws -> SwapState? {
        try await session.swapState(swapId: swapID)
    }

    func waitForTerminalState(of swapID: SwapId) async throws -> SwapState {
        do {
            return try await session.pollSwapState(
                swapId: swapID,
                maxAttempts: sendSwapIDs.contains(swapID) ? Self.sendPollAttempts : Self.sellPollAttempts,
                interval: InlineCompletion.pollInterval
            ).state
        } catch ClientError.swapDenied, ClientError.swapRejected {
            return .failed
        }
    }

    func reportFailure(_ error: Error, metadata: [String: String]) {
        ErrorReporting.captureError(error, reason: "Failed to withdraw", metadata: metadata, userFacing: true)
    }

    func trackWithdrawal(amountMicros: Int64, currency: CurrencyCode?, successful: Bool, error: Error?) {
        let rate = currency.flatMap { ratesController.rate(for: $0) } ?? ratesController.rateForBalanceCurrency()
        let exchanged = ExchangedFiat(
            nativeAmount: FiatAmount(value: Decimal(amountMicros) / 1_000_000, currency: rate.currency),
            rate: rate
        )
        Analytics.withdrawal(exchangedFiat: exchanged, successful: successful, error: error)
    }
}
