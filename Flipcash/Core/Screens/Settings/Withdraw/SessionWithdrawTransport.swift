//
//  SessionWithdrawTransport.swift
//  Flipcash
//

import Foundation
import FlipcashCore

/// The session calls a withdrawal makes over the network. Balances, fees and pins are always read
/// from the live session, so a stand-in replaces only what the server answers.
@MainActor
protocol WithdrawSessionCalls: AnyObject {
    func fetchBalance() async throws
    @discardableResult
    func sell(amount: ExchangedFiat, verifiedState: VerifiedState, in mint: PublicKey, swapId: SwapId, fundingIntentID: PublicKey) async throws -> SwapId
    @discardableResult
    func withdrawAsUSDC(amount: ExchangedFiat, verifiedState: VerifiedState, destinationOwner: PublicKey, fee: TokenAmount, swapId: SwapId, fundingIntentID: PublicKey) async throws -> SwapId
    func pendingSwaps() async throws -> [SwapMetadata]
    func fundCreatedSwap(swapId: SwapId, fundingIntentID: PublicKey, quarks: UInt64, from fromMint: PublicKey, to toMint: PublicKey, verifiedState: VerifiedState) async throws
    func swapState(swapId: SwapId) async throws -> SwapState?
    func pollSwapState(swapId: SwapId, maxAttempts: Int, interval: Duration) async throws -> SwapMetadata
    func updatePostTransaction()
}

extension Session: WithdrawSessionCalls {}

/// Withdraw v2's calls on the live session: every sale priced before the first one starts, each
/// signed at its authorized quarks, and the USDC send through `Session.withdrawAsUSDC` under the
/// kept ids.
@MainActor
final class SessionWithdrawTransport: WithdrawTransport {

    /// Polls at the inline swap cadence 120 times per sell: 30 seconds of sleeps plus one
    /// `GetSwap` call each, as collection funding does.
    static let sellPollAttempts = 120
    /// The send adds a USDF→USDC swap and a transfer out, so it gets twice the sell's budget.
    static let sendPollAttempts = 240

    private let session: Session
    private let ratesController: RatesController
    private let calls: any WithdrawSessionCalls
    /// The pins the last authorization was priced with, by mint in base58, for signing when a
    /// newer pin carries another rate.
    private var pricedPins: [String: VerifiedState] = [:]

    /// - Parameter calls: Where network calls go, or nil for `session` itself.
    init(session: Session, ratesController: RatesController, calls: (any WithdrawSessionCalls)? = nil) {
        self.session = session
        self.ratesController = ratesController
        self.calls = calls ?? session
    }

    /// The coordinator for this session, with the account's kept attempt.
    static func coordinator(session: Session, ratesController: RatesController, defaults: UserDefaults = .standard) -> WithdrawSubmissionCoordinator {
        WithdrawSubmissionCoordinator(
            transport: SessionWithdrawTransport(session: session, ratesController: ratesController),
            store: WithdrawSubmissionStore(userID: session.userID, defaults: defaults)
        )
    }

    func refreshedFunds() async throws -> WithdrawEntryFunds {
        try await calls.fetchBalance()
        guard let funds = WithdrawEntryFunds.current(session: session, ratesController: ratesController) else {
            throw WithdrawTransportError.rateUnavailable
        }
        return funds
    }

    func prepare(_ terms: WithdrawReviewedTerms, funds: WithdrawEntryFunds) async throws -> WithdrawAuthorization {
        var pins: [String: VerifiedState] = [:]
        for mint in [PublicKey.usdf] + terms.plan.legs.filter(\.conversion).compactMap({ try? PublicKey(base58: $0.source) }) {
            pins[mint.base58] = await ratesController.currentPinnedState(for: terms.currency, mint: mint)
        }
        let authorization = try WithdrawAuthorization.price(terms: terms, funds: funds, pins: pins)
        pricedPins = pins
        return authorization
    }

    func sell(_ sell: WithdrawAuthorization.Sell, under authorization: WithdrawAuthorization, swapID: SwapId, fundingIntentID: PublicKey) async throws {
        let source = try PublicKey(base58: sell.source)
        let pin = try await signingPin(for: source, under: authorization)
        let amount = try authorization.signedSale(sell, pin: pin, holdings: session.balance(for: source)?.quarks ?? 0)
        try await calls.sell(amount: amount, verifiedState: pin, in: source, swapId: swapID, fundingIntentID: fundingIntentID)
    }

    func send(_ authorization: WithdrawAuthorization, destination: PublicKey, swapID: SwapId, fundingIntentID: PublicKey) async throws {
        let pin = try await signingPin(for: .usdf, under: authorization)
        let fee = session.userFlags?.withdrawalFeeAmount
        let amount = try authorization.signedSend(pin: pin, fee: fee, holdings: session.balance(for: .usdf)?.quarks ?? 0)
        try await calls.withdrawAsUSDC(
            amount: amount,
            verifiedState: pin,
            destinationOwner: destination,
            fee: TokenAmount(quarks: authorization.feeQuarks, mint: .usdf),
            swapId: swapID,
            fundingIntentID: fundingIntentID
        )
        calls.updatePostTransaction()
    }

    private func signingPin(for mint: PublicKey, under authorization: WithdrawAuthorization) async throws -> VerifiedState {
        let currency = try CurrencyCode(currencyCode: authorization.currency)
        let latest = await ratesController.currentPinnedState(for: currency, mint: mint)
        return try authorization.signingPin(latest: latest, priced: pricedPins[mint.base58])
    }

    func pendingSwaps() async throws -> [PendingWithdrawSwap] {
        try await calls.pendingSwaps().map(PendingWithdrawSwap.init)
    }

    func fund(_ pending: PendingWithdrawSwap, fundingIntentID: PublicKey, currency: CurrencyCode) async throws {
        guard let pin = await ratesController.currentPinnedState(for: currency, mint: pending.fromMint), !pin.isStale else {
            throw WithdrawTransportError.rateUnavailable
        }
        guard (session.balance(for: pending.fromMint)?.quarks ?? 0) >= pending.fundingQuarks else {
            throw WithdrawTransportError.quoteChanged
        }
        try await calls.fundCreatedSwap(
            swapId: pending.swapID,
            fundingIntentID: fundingIntentID,
            quarks: pending.fundingQuarks,
            from: pending.fromMint,
            to: pending.toMint,
            verifiedState: pin
        )
    }

    func state(of swapID: SwapId) async throws -> SwapState? {
        try await calls.swapState(swapId: swapID)
    }

    func waitForTerminalState(of swapID: SwapId, isSend: Bool) async throws -> SwapState {
        do {
            return try await calls.pollSwapState(
                swapId: swapID,
                maxAttempts: isSend ? Self.sendPollAttempts : Self.sellPollAttempts,
                interval: InlineCompletion.pollInterval
            ).state
        } catch ClientError.swapDenied, ClientError.swapRejected {
            // The poll itself was refused, which says nothing about a swap already funded.
            return .unknown
        }
    }

    func reportFailure(_ error: Error, metadata: [String: String]) {
        ErrorReporting.captureError(error, reason: "Failed to withdraw", metadata: metadata, userFacing: true)
    }

    func trackWithdrawal(amountMicros: Int64, currency: CurrencyCode, successful: Bool, error: Error?) {
        let rate = ratesController.rate(for: currency) ?? ratesController.rateForBalanceCurrency()
        let exchanged = ExchangedFiat(
            nativeAmount: FiatAmount(value: Decimal(amountMicros) / 1_000_000, currency: rate.currency),
            rate: rate
        )
        Analytics.withdrawal(exchangedFiat: exchanged, successful: successful, error: error)
    }
}

extension PendingWithdrawSwap {
    /// The terms the server recorded for a swap waiting on its funding.
    init(_ metadata: SwapMetadata) {
        let parameters = metadata.verifiedMetadata.clientParameters
        let fundingIntentID: PublicKey? = switch parameters.fundingSource {
        case .submitIntent(let id): id
        default: nil
        }
        let destinationOwner: PublicKey? = switch parameters.kind {
        case .stablecoin(let owner): owner
        case .reserve: nil
        }
        self.init(
            swapID: metadata.swapId,
            state: metadata.state,
            fundingIntentID: fundingIntentID,
            fromMint: metadata.fromMint,
            toMint: metadata.toMint,
            destinationOwner: destinationOwner,
            amountQuarks: parameters.amount.quarks,
            feeQuarks: parameters.feeAmount.quarks
        )
    }
}
