//
//  SessionWithdrawTransport.swift
//  Flipcash
//

import Foundation
import FlipcashCore
import FlipcashStore

/// The session calls a withdrawal makes over the network. Balances, fees and pins are always read
/// from the live session, so a stand-in replaces only what the server answers.
@MainActor
protocol WithdrawSessionCalls: AnyObject {
    func fetchHoldings() async throws -> [PublicKey: UInt64]
    func fetchMintMetadata(mint: PublicKey) async throws -> StoredMintMetadata
    @discardableResult
    func sell(amount: ExchangedFiat, verifiedState: VerifiedState, in mint: PublicKey, swapId: SwapId, fundingIntentID: PublicKey, capsToBalance: Bool) async throws -> SwapId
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
        let fetched = try await calls.fetchHoldings()
        guard var funds = WithdrawEntryFunds.current(session: session, ratesController: ratesController) else {
            throw WithdrawTransportError.rateUnavailable
        }
        let answered = Dictionary(uniqueKeysWithValues: fetched.map { ($0.key.base58, $0.value) })
        // A row that wasn't stored, or that another fetch wrote, would mix two moments' balances.
        guard answered.allSatisfy({ mint, quarks in funds.holdings[mint] ?? 0 == quarks }) else {
            throw WithdrawTransportError.quoteChanged
        }
        for (mint, quarks) in funds.holdings where answered[mint] == nil {
            guard quarks == 0 else { throw WithdrawTransportError.quoteChanged }
            // Without the server's own answer, a cached zero is no evidence that a sale debited it.
            funds.holdings[mint] = nil
        }
        return funds
    }

    func prepare(_ terms: WithdrawReviewedTerms, funds: WithdrawEntryFunds) async throws -> WithdrawAuthorization {
        var pins: [String: VerifiedState] = [:]
        for mint in [PublicKey.usdf] + terms.plan.legs.filter(\.conversion).compactMap({ try? PublicKey(base58: $0.source) }) {
            pins[mint.base58] = await ratesController.currentPinnedState(for: terms.currency, mint: mint)
        }
        let authorization = try WithdrawAuthorization.price(terms: terms, funds: funds, pins: pins)
        for sell in authorization.sells { try await checkMetadata(for: sell) }
        pricedPins = pins
        return authorization
    }

    /// Throws unless the source can be sold at the reviewed fee: its VM and launchpad metadata are
    /// known, and its pool charges what the review showed.
    private func checkMetadata(for sell: WithdrawAuthorization.Sell) async throws {
        let stored: StoredMintMetadata
        do {
            stored = try await calls.fetchMintMetadata(mint: try PublicKey(base58: sell.source))
        } catch Session.Error.mintNotFound {
            throw WithdrawTransportError.quoteChanged
        }
        guard stored.metadata.vmMetadata != nil,
              let launchpad = stored.metadata.launchpadMetadata,
              Int64(LaunchpadFee.poolSellFeeBps(launchpad.sellFeeBps)) == sell.sellFeeBps else {
            throw WithdrawTransportError.quoteChanged
        }
    }

    func sell(_ sell: WithdrawAuthorization.Sell, under authorization: WithdrawAuthorization, swapID: SwapId, fundingIntentID: PublicKey) async throws {
        let (amount, pin) = try await signedSale(sell, under: authorization)
        try await calls.sell(
            amount: amount,
            verifiedState: pin,
            in: amount.onChainAmount.mint,
            swapId: swapID,
            fundingIntentID: fundingIntentID,
            capsToBalance: false
        )
    }

    func send(_ authorization: WithdrawAuthorization, destination: PublicKey, swapID: SwapId, fundingIntentID: PublicKey) async throws {
        let (amount, pin) = try await signedSend(under: authorization)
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

    private func signedSale(_ sell: WithdrawAuthorization.Sell, under authorization: WithdrawAuthorization) async throws -> (ExchangedFiat, VerifiedState) {
        let source = try PublicKey(base58: sell.source)
        try await checkMetadata(for: sell)
        let pin = try await signingPin(for: source, under: authorization)
        return (try authorization.signedSale(sell, pin: pin, holdings: session.balance(for: source)?.quarks ?? 0), pin)
    }

    private func signedSend(under authorization: WithdrawAuthorization) async throws -> (ExchangedFiat, VerifiedState) {
        let pin = try await signingPin(for: .usdf, under: authorization)
        let amount = try authorization.signedSend(
            pin: pin,
            fee: session.userFlags?.withdrawalFeeAmount,
            holdings: session.balance(for: .usdf)?.quarks ?? 0
        )
        return (amount, pin)
    }

    private func signingPin(for mint: PublicKey, under authorization: WithdrawAuthorization) async throws -> VerifiedState {
        let currency = try CurrencyCode(currencyCode: authorization.currency)
        let latest = await ratesController.currentPinnedState(for: currency, mint: mint)
        return try authorization.signingPin(latest: latest, priced: pricedPins[mint.base58])
    }

    func pendingSwaps() async throws -> [PendingWithdrawSwap] {
        try await calls.pendingSwaps().map(PendingWithdrawSwap.init)
    }

    func fund(_ pending: PendingWithdrawSwap, sell: WithdrawAuthorization.Sell?, under authorization: WithdrawAuthorization, fundingIntentID: PublicKey) async throws {
        let (amount, pin) = if let sell {
            try await signedSale(sell, under: authorization)
        } else {
            try await signedSend(under: authorization)
        }
        guard amount.onChainAmount == TokenAmount(quarks: pending.fundingQuarks, mint: pending.fromMint) else {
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
