//
//  SessionWithdrawTransport.swift
//  Flipcash
//

import Foundation
import FlipcashCore
import FlipcashStore

private let logger = Logger(label: "flipcash.withdraw-transport")

/// The session calls a withdrawal makes over the network. Balances, fees and pins are always read
/// from the live session, so a stand-in replaces only what the server answers.
@MainActor
protocol WithdrawSessionCalls: AnyObject {
    /// Whether the server these calls reach is known to credit a sale's Dollars before it calls the
    /// sale finalized.
    var withdrawConversions: WithdrawConversions { get }
    func fetchHoldings() async throws -> [PublicKey: UInt64]
    func fetchEveryPrimaryAccount() async throws -> [AccountInfo]
    @discardableResult
    func storeHoldings(_ accounts: [AccountInfo], at now: Date) async throws -> [PublicKey: UInt64]
    func refreshMintMetadata(mint: PublicKey) async throws -> StoredMintMetadata
    func refreshUserFlags() async throws -> UserFlags
    @discardableResult
    func sell(amount: ExchangedFiat, verifiedState: VerifiedState, in mint: PublicKey, swapId: SwapId, fundingIntentID: PublicKey, capsToBalance: Bool) async throws -> SwapId
    @discardableResult
    func withdrawAsUSDC(amount: ExchangedFiat, verifiedState: VerifiedState, destinationOwner: PublicKey, fee: TokenAmount, swapId: SwapId, fundingIntentID: PublicKey) async throws -> SwapId
    func pendingSwaps() async throws -> [SwapMetadata]
    func fundCreatedSwap(swapId: SwapId, fundingIntentID: PublicKey, quarks: UInt64, from fromMint: PublicKey, to toMint: PublicKey, verifiedState: VerifiedState) async throws
    func swapMetadata(swapId: SwapId) async throws -> SwapMetadata?
    func pollSwapState(swapId: SwapId, maxAttempts: Int, interval: Duration) async throws -> SwapMetadata
    func updatePostTransaction()
}

extension Session: WithdrawSessionCalls {
    /// Always paused. The server's source credits Dollars before it finalizes a sale, but a client
    /// can't tell which version, or which database, the live server runs.
    var withdrawConversions: WithdrawConversions { .paused }
}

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

    var conversions: WithdrawConversions { calls.withdrawConversions }

    func refreshedFunds() async throws -> WithdrawEntryFunds {
        try await WithdrawEntryFunds.refreshed(session: session, ratesController: ratesController, calls: calls)
    }

    func trackedFunds(of sources: Set<String>, after sales: [WithdrawSale]) async throws -> WithdrawEntryFunds {
        for sale in sales {
            guard let swap = try await calls.swapMetadata(swapId: sale.swapID),
                  swap.state == .finalized,
                  sale.matches(PendingWithdrawSwap(swap)) else {
                throw WithdrawTransportError.saleUnproven
            }
        }
        // The accounts are only asked for from here on. An answer to an earlier request can predate
        // the credit, whenever it arrives.
        return try await WithdrawEntryFunds.refreshed(session: session, ratesController: ratesController, calls: calls) { [calls] in
            let startedAt = Date.now
            let accounts = try await calls.fetchEveryPrimaryAccount()
            try self.trackedAccounts(of: sources).check(accounts)
            return try await calls.storeHoldings(accounts, at: startedAt)
        }
    }

    /// The accounts this session signs for: Dollars, and the vault of each of `sources`.
    private func trackedAccounts(of sources: Set<String>) throws -> WithdrawTrackedAccounts {
        var vaults = [PublicKey.usdf: session.owner.vaultPublicKey]
        for source in sources {
            let mint = try PublicKey(base58: source)
            guard let authority = session.balance(for: mint)?.vmAuthority else {
                throw WithdrawTransportError.accountsUntracked
            }
            vaults[mint] = session.owner.use(mint: mint, timeAuthority: authority).vaultPublicKey
        }
        return WithdrawTrackedAccounts(owner: session.ownerKeyPair.publicKey, vaults: vaults)
    }

    /// Throws unless sales, and sends of what they paid for, may run.
    private func checkConversions() throws {
        switch conversions {
        case .available: break
        case .paused: throw WithdrawTransportError.conversionsPaused
        }
    }

    func prepare(_ terms: WithdrawReviewedTerms, funds: WithdrawEntryFunds) async throws -> WithdrawAuthorization {
        var pins: [String: VerifiedState] = [:]
        for mint in [PublicKey.usdf] + terms.plan.legs.filter(\.conversion).compactMap({ try? PublicKey(base58: $0.source) }) {
            pins[mint.base58] = await ratesController.currentPinnedState(for: terms.currency, mint: mint)
        }
        let authorization = try WithdrawAuthorization.price(terms: terms, funds: funds, pins: pins)
        for sell in authorization.sells { try await checkPool(for: sell) }
        return authorization
    }

    /// How long the reads before a signature may take together. Short of the coordinator's call
    /// budget, so a slow read ends as a refusal and not as a call that may have landed.
    private static let termsBudget: Duration = .seconds(15)

    /// `read`'s answer, or ``WithdrawTransportError/rateUnavailable`` when it fails. Nothing is
    /// signed yet, so a failed read must not count as a call that may have landed.
    private func readTerms<T: Sendable>(_ read: @MainActor () async throws -> T) async throws -> T {
        do {
            return try await RPCDeadline.$current.withValue(.now + Self.termsBudget) { try await read() }
        } catch let error as WithdrawTransportError {
            throw error
        } catch {
            logger.warning("Couldn't read the withdrawal's terms", metadata: ["error": "\(error)"])
            throw WithdrawTransportError.rateUnavailable
        }
    }

    /// Throws unless the server charges the flat fee the review showed.
    private func checkFlatFee(under authorization: WithdrawAuthorization) async throws -> TokenAmount {
        let fee = try await readTerms { [calls] in try await calls.refreshUserFlags() }.withdrawalFeeAmount
        guard fee.quarks == authorization.feeQuarks else { throw WithdrawTransportError.quoteChanged }
        return fee
    }

    /// Throws unless the source can be sold at the reviewed fee: its VM and launchpad metadata are
    /// known, and its pool charges what the review showed. Read from the server, never the cache.
    private func checkPool(for sell: WithdrawAuthorization.Sell) async throws {
        let mint = try PublicKey(base58: sell.source)
        let stored = try await readTerms { [calls] in
            do {
                return try await calls.refreshMintMetadata(mint: mint)
            } catch Session.Error.mintNotFound {
                throw WithdrawTransportError.quoteChanged
            }
        }
        guard stored.metadata.vmMetadata != nil,
              let launchpad = stored.metadata.launchpadMetadata,
              Int64(LaunchpadFee.poolSellFeeBps(launchpad.sellFeeBps)) == sell.sellFeeBps else {
            throw WithdrawTransportError.quoteChanged
        }
    }

    func sell(_ sell: WithdrawAuthorization.Sell, under authorization: WithdrawAuthorization, swapID: SwapId, fundingIntentID: PublicKey) async throws {
        try checkConversions()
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
        if !authorization.sells.isEmpty { try checkConversions() }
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
        _ = try await checkFlatFee(under: authorization)
        try await checkPool(for: sell)
        let pin = try await signingPin(for: source, under: authorization)
        return (try authorization.signedSale(sell, pin: pin, holdings: session.balance(for: source)?.quarks ?? 0), pin)
    }

    private func signedSend(under authorization: WithdrawAuthorization) async throws -> (ExchangedFiat, VerifiedState) {
        let fee = try await checkFlatFee(under: authorization)
        let pin = try await signingPin(for: .usdf, under: authorization)
        let amount = try authorization.signedSend(
            pin: pin,
            fee: fee,
            holdings: session.balance(for: .usdf)?.quarks ?? 0
        )
        return (amount, pin)
    }

    /// The newest state held for `mint`, never the one priced with, so a rate or reserve that moved
    /// since is refused instead of signed. Throws when there is none the server would still accept.
    private func signingPin(for mint: PublicKey, under authorization: WithdrawAuthorization) async throws -> VerifiedState {
        let currency = try CurrencyCode(currencyCode: authorization.currency)
        guard let latest = await ratesController.currentPinnedState(for: currency, mint: mint) else {
            throw WithdrawTransportError.rateUnavailable
        }
        return latest
    }

    func pendingSwaps() async throws -> [PendingWithdrawSwap] {
        try await calls.pendingSwaps().map(PendingWithdrawSwap.init)
    }

    func fund(_ pending: PendingWithdrawSwap, sell: WithdrawAuthorization.Sell?, under authorization: WithdrawAuthorization, fundingIntentID: PublicKey) async throws {
        if !authorization.sells.isEmpty { try checkConversions() }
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

    func state(of swapID: SwapId, sale: WithdrawSale?) async throws -> SwapState? {
        try await calls.swapMetadata(swapId: swapID).map { Self.state(of: $0, sale: sale) }
    }

    /// The state `swap` reports, or `.unknown` when it says how `sale` ended under other terms.
    private static func state(of swap: SwapMetadata, sale: WithdrawSale?) -> SwapState {
        guard let sale else { return swap.state }
        switch swap.state {
        case .finalized, .failed, .cancelled:
            guard sale.matches(PendingWithdrawSwap(swap)) else {
                logger.error("A finished sale doesn't match its kept terms", metadata: ["swapId": "\(sale.swapID)"])
                return .unknown
            }
            return swap.state
        case .unknown, .created, .funding, .funded, .submitting, .cancelling:
            return swap.state
        }
    }

    func waitForTerminalState(of swapID: SwapId, sale: WithdrawSale?) async throws -> SwapState {
        do {
            let swap = try await calls.pollSwapState(
                swapId: swapID,
                maxAttempts: sale == nil ? Self.sendPollAttempts : Self.sellPollAttempts,
                interval: InlineCompletion.pollInterval
            )
            return Self.state(of: swap, sale: sale)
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
