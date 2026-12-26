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
    func sell(amount: ExchangedFiat, verifiedState: VerifiedState, in mint: PublicKey, swapId: SwapId, fundingIntentID: PublicKey, capsToBalance: Bool, maxProofAge: TimeInterval?, mayFund: (@Sendable () -> Bool)?) async throws -> SwapId
    @discardableResult
    func withdrawAsUSDC(amount: ExchangedFiat, verifiedState: VerifiedState, destinationOwner: PublicKey, fee: TokenAmount, swapId: SwapId, fundingIntentID: PublicKey, mayFund: (@Sendable () -> Bool)?) async throws -> SwapId
    func everyPendingSwap() async throws -> [SwapMetadata]
    func fundCreatedWithdrawal(swapId: SwapId, fundingIntentID: PublicKey, amount: ExchangedFiat, to toMint: PublicKey, verifiedState: VerifiedState, mayFund: (@Sendable () -> Bool)?) async throws
    func swapMetadata(swapId: SwapId) async throws -> SwapMetadata?
    func pollSwapState(swapId: SwapId, maxAttempts: Int, interval: Duration) async throws -> SwapMetadata
    func updatePostTransaction()
}

extension Session: WithdrawSessionCalls {
    /// Conversions are available. A sale's Dollars can show up in the balances after the sale is
    /// finalized, so a withdrawal reads them again until they cover the send, and sends nothing
    /// until the sale is proven.
    var withdrawConversions: WithdrawConversions { .available }

    /// Where a withdrawal's calls go: the session, or the scripted server in a strict UI test.
    var withdrawCalls: any WithdrawSessionCalls {
        #if DEBUG
        if let scripted = ScriptedWithdrawCalls(session: self) { return scripted }
        #endif
        return self
    }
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
    ///
    /// - Parameter calls: Where network calls go, or nil for `session` itself.
    static func coordinator(
        session: Session,
        ratesController: RatesController,
        calls: (any WithdrawSessionCalls)? = nil,
        defaults: UserDefaults = .standard
    ) -> WithdrawSubmissionCoordinator {
        WithdrawSubmissionCoordinator(
            transport: SessionWithdrawTransport(session: session, ratesController: ratesController, calls: calls),
            store: WithdrawSubmissionStore(userID: session.userID, defaults: defaults)
        )
    }

    var conversions: WithdrawConversions { calls.withdrawConversions }

    func refreshedFunds() async throws -> WithdrawEntryFunds {
        try await WithdrawEntryFunds.refreshed(session: session, ratesController: ratesController, calls: calls)
    }

    func trackedFunds(of sources: Set<String>, after sales: [WithdrawSale]) async throws -> WithdrawEntryFunds {
        for sale in sales {
            try checkSignedIn()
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
        let sources = terms.plan.legs.filter(\.conversion).map(\.source)
        let sellFeeBps = try await readTerms { try await poolFees(of: sources) }
        return try await WithdrawAuthorization.price(
            terms: terms,
            funds: funds,
            pins: pins(for: [WithdrawEntryFunds.dollarsID] + sources, in: terms.currency),
            sellFeeBps: sellFeeBps
        )
    }

    /// The newest proof held for each of `ids`, mints in base58, leaving out those with none.
    private func pins(for ids: [String], in currency: CurrencyCode) async throws -> [String: VerifiedState] {
        var pins: [String: VerifiedState] = [:]
        for id in ids {
            pins[id] = await ratesController.currentPinnedState(for: currency, mint: try PublicKey(base58: id))
        }
        return pins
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

    /// The flat fee the server charges now. Call inside ``readTerms(_:)``.
    private func flatFee() async throws -> TokenAmount {
        try await calls.refreshUserFlags().withdrawalFeeAmount
    }

    /// What the pool of each of `sources` charges to sell, in basis points. Read from the server,
    /// never the cache. Throws when one can't be sold: its VM or launchpad metadata is missing.
    /// Call inside ``readTerms(_:)``.
    private func poolFees(of sources: [String]) async throws -> [String: Int64] {
        var fees: [String: Int64] = [:]
        for source in sources {
            let mint = try PublicKey(base58: source)
            let stored: StoredMintMetadata
            try checkSignedIn()
            do {
                stored = try await calls.refreshMintMetadata(mint: mint)
            } catch Session.Error.mintNotFound {
                throw WithdrawTransportError.quoteChanged
            }
            guard stored.metadata.vmMetadata != nil, let launchpad = stored.metadata.launchpadMetadata else {
                throw WithdrawTransportError.quoteChanged
            }
            fees[source] = Int64(LaunchpadFee.poolSellFeeBps(launchpad.sellFeeBps))
        }
        return fees
    }

    func sell(_ sell: WithdrawAuthorization.Sell, under authorization: WithdrawAuthorization, swapID: SwapId, fundingIntentID: PublicKey, willSign: WillSignSale, mayFund: @escaping @Sendable () -> Bool) async throws {
        try checkConversions()
        let signed = try await signedSale(sell, under: authorization)
        try checkSignedIn()
        try willSign(signed.feeQuarks, signed.deliveredQuarks)
        try await calls.sell(
            amount: signed.amount,
            verifiedState: signed.pin,
            in: signed.amount.onChainAmount.mint,
            swapId: swapID,
            fundingIntentID: fundingIntentID,
            capsToBalance: false,
            maxProofAge: WithdrawAuthorization.maxProofAge,
            mayFund: mayFund
        )
    }

    func send(_ authorization: WithdrawAuthorization, destination: PublicKey, swapID: SwapId, fundingIntentID: PublicKey, mayFund: @escaping @Sendable () -> Bool) async throws {
        if !authorization.sells.isEmpty { try checkConversions() }
        let (amount, pin) = try await signedSend(under: authorization)
        try checkSignedIn()
        try await calls.withdrawAsUSDC(
            amount: amount,
            verifiedState: pin,
            destinationOwner: destination,
            fee: TokenAmount(quarks: authorization.feeQuarks, mint: .usdf),
            swapId: swapID,
            fundingIntentID: fundingIntentID,
            mayFund: mayFund
        )
        guard !session.isLoggedOut else { return }
        calls.updatePostTransaction()
    }

    /// Checked between reads and right before each call that moves money, since the account can sign
    /// out during any of the reads.
    private func checkSignedIn() throws {
        guard !session.isLoggedOut else { throw WithdrawTransportError.signedOut }
    }

    /// Prices `sell` and every sale after it against what the server charges and the newest proofs
    /// held. The proofs are picked after the reads, so a slow read can't let one go stale unseen.
    /// Throws ``WithdrawTransportError/feeChanged`` when fresh terms would settle it and nothing was sold.
    private func signedSale(_ sell: WithdrawAuthorization.Sell, under authorization: WithdrawAuthorization) async throws -> WithdrawAuthorization.SignedSale {
        let sources = authorization.sells.drop { $0 != sell }.map(\.source)
        let (fee, sellFeeBps) = try await readTerms { (try await flatFee(), try await poolFees(of: sources)) }
        let pins = try await pins(
            for: [WithdrawEntryFunds.dollarsID] + sources,
            in: CurrencyCode(currencyCode: authorization.currency)
        )
        let holdings = Dictionary(uniqueKeysWithValues: sources.map { source in
            (source, (try? PublicKey(base58: source)).flatMap { session.balance(for: $0)?.quarks } ?? 0)
        })
        return try authorization.signedSale(
            sell,
            market: .init(pins: pins, sellFeeBps: sellFeeBps, holdings: holdings),
            flatFeeQuarks: fee.quarks
        )
    }

    private func signedSend(under authorization: WithdrawAuthorization) async throws -> (ExchangedFiat, VerifiedState) {
        let fee = try await readTerms { try await flatFee() }
        let currency = try CurrencyCode(currencyCode: authorization.currency)
        guard let pin = await ratesController.currentPinnedState(for: currency, mint: .usdf) else {
            throw WithdrawTransportError.rateUnavailable
        }
        let amount = try authorization.signedSend(
            pin: pin,
            fee: fee,
            holdings: session.balance(for: .usdf)?.quarks ?? 0
        )
        return (amount, pin)
    }

    func pendingSwaps() async throws -> [PendingWithdrawSwap] {
        do {
            return try await calls.everyPendingSwap().map(PendingWithdrawSwap.init)
        } catch ErrorGetSwap.failedToParse {
            throw WithdrawTransportError.pendingUnreadable
        }
    }

    func fund(_ pending: PendingWithdrawSwap, sell: WithdrawAuthorization.Sell?, under authorization: WithdrawAuthorization, fundingIntentID: PublicKey, willSign: WillSignSale, mayFund: @escaping @Sendable () -> Bool) async throws {
        if !authorization.sells.isEmpty { try checkConversions() }
        let signed: WithdrawAuthorization.SignedSale?
        let amount: ExchangedFiat
        let pin: VerifiedState
        if let sell {
            let sale = try await signedSale(sell, under: authorization)
            (signed, amount, pin) = (sale, sale.amount, sale.pin)
        } else {
            signed = nil
            (amount, pin) = try await signedSend(under: authorization)
        }
        guard amount.onChainAmount == TokenAmount(quarks: pending.fundingQuarks, mint: pending.fromMint) else {
            throw WithdrawTransportError.quoteChanged
        }
        try checkSignedIn()
        if let signed { try willSign(signed.feeQuarks, signed.deliveredQuarks) }
        try await calls.fundCreatedWithdrawal(
            swapId: pending.swapID,
            fundingIntentID: fundingIntentID,
            amount: amount,
            to: pending.toMint,
            verifiedState: pin,
            mayFund: mayFund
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
        guard !session.isLoggedOut else { return }
        ErrorReporting.captureError(error, reason: "Failed to withdraw", metadata: metadata, userFacing: true)
    }

    func trackWithdrawal(amountMicros: Int64, currency: CurrencyCode, successful: Bool, error: Error?) {
        guard !session.isLoggedOut else { return }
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
