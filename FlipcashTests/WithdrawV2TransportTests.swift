//
//  WithdrawV2TransportTests.swift
//  FlipcashTests
//

import Foundation
import os
import Testing
import FlipcashAPI
@testable import FlipcashCore
import FlipcashStore
import GRPCCore
@testable import Flipcash

private let supply: UInt64 = 50_000 * 10_000_000_000
private let token: UInt64 = 10_000_000_000

private extension PublicKey {
    /// A second launchpad mint. `.mock` can't be one, since the mock owner's Dollars vault is
    /// derived from it.
    static let second = PublicKey.testMint(index: 2)
}

/// Stands in for the client that signs a created swap's funding, recording what the real session
/// hands it.
@MainActor
private final class FundingRecorder: CreatedSwapFunder {

    struct Funding {
        let swapID: SwapId
        let fundingIntentID: PublicKey
        let amount: ExchangedFiat
        let verifiedState: VerifiedState
        let from: PublicKey
        let to: PublicKey
        let sourceVault: PublicKey
        /// Read by the client right before each message that funds the swap.
        let mayFund: @Sendable () -> Bool

        var quarks: UInt64 { amount.onChainAmount.quarks }
    }

    private(set) var fundings: [Funding] = []

    func fundSwap(swapId: SwapId, fundingIntentID: PublicKey, amount: ExchangedFiat, verifiedState: VerifiedState, fromMint: MintMetadata, toMint: MintMetadata, sourceCluster: AccountCluster, mayFund: @Sendable @escaping () -> Bool) async throws -> SwapId {
        fundings.append(.init(
            swapID: swapId, fundingIntentID: fundingIntentID, amount: amount, verifiedState: verifiedState,
            from: fromMint.address, to: toMint.address, sourceVault: sourceCluster.vaultPublicKey, mayFund: mayFund
        ))
        return swapId
    }
}

/// Stands in for the session's network calls, recording each signed amount. A created swap is funded
/// through the real session, up to the client.
@MainActor
private final class FakeSessionCalls: WithdrawSessionCalls {

    var sells: [(mint: PublicKey, quarks: UInt64)] = []
    var withdrawals: [(quarks: UInt64, feeQuarks: UInt64, destination: PublicKey, swapID: SwapId)] = []
    /// What the session handed the client for each created swap it funded.
    var funded: [FundingRecorder.Funding] { funder.fundings }
    var pending: [SwapMetadata] = []
    /// What `everyPendingSwap()` throws instead of answering `pending`.
    var pendingError: Error?
    var states: [SwapId: SwapState] = [:]
    var pollError: Error?
    /// Runs as a sell's wait answers, to store the balances it delivered.
    var onSellFinalized: (() throws -> Void)?
    /// Runs once a sale or its funding reached the server. Throwing loses the call's answer.
    var onSaleSigned: (() throws -> Void)?
    /// Whether each sell let the session lower it to the balance.
    var sellCaps: [Bool] = []
    /// The proof age each sell let the session sign with.
    var saleProofLimits: [TimeInterval?] = []
    /// The native value signed with each sell.
    var sellValues: [Decimal] = []
    /// The ids each sell was made under.
    var sellTerms: [(swapID: SwapId, fundingIntentID: PublicKey)] = []
    /// What a balance fetch answers, when it isn't what the session stored.
    var holdings: [PublicKey: UInt64]?
    /// The metadata the server answers, when it isn't what the session stored.
    var metadata: [PublicKey: StoredMintMetadata] = [:]
    /// Makes every live metadata read fail.
    var metadataError: Error?
    /// The flags the server answers, when they aren't what the session stored.
    var serverFlags: UserFlags?
    /// Makes every live flags read fail.
    var flagsError: Error?
    private(set) var flagReads = 0
    var withdrawConversions: WithdrawConversions = .available
    /// The state a sell's wait answers. Anything but finalized leaves the server's own state alone.
    var sellAnswer: SwapState = .finalized
    /// Changes the rows an account read answers before they are parsed.
    var changeRows: ((inout [Ocp_Account_V1_TokenAccountInfo]) -> Void)?
    /// Changes the terms a read of a swap answers.
    var changeTerms: ((inout SwapTerms) -> Void)?
    /// The calls that sell, send or prove a sale, in order.
    private(set) var log: [String] = []
    /// Runs as each live metadata or flags read answers, before the money call those reads are for.
    var onRead: (() -> Void)?
    /// Runs once a send reached the server, before its call answers.
    var onSend: (() -> Void)?
    private(set) var postTransactionUpdates = 0
    private let session: Session
    private let funder = FundingRecorder()
    private var sellIDs: Set<SwapId> = []
    /// The terms each sale or funding was made under.
    fileprivate var recorded: [SwapId: SwapTerms] = [:]

    /// What the server records about a swap, besides its state.
    struct SwapTerms {
        var swapID: SwapId
        var from: PublicKey
        var to: PublicKey
        var quarks: UInt64
        var feeQuarks: UInt64 = 0
        var fundingSource: FundingSource
        var kind: VerifiedSwapMetadata.ClientParameters.Kind = .reserve
    }

    init(session: Session) {
        self.session = session
    }

    func fetchHoldings() async throws -> [PublicKey: UInt64] {
        served
    }

    private var served: [PublicKey: UInt64] {
        holdings ?? Dictionary(uniqueKeysWithValues: session.balances.map { ($0.mint, $0.quarks) })
    }

    /// Answers a locked, tracked row at the owner's vault for each balance served, through the parser
    /// the live read uses.
    func fetchEveryPrimaryAccount() async throws -> [AccountInfo] {
        log.append("accounts")
        var rows = try served.map { mint, quarks in
            let vault = if mint == .usdf {
                session.owner.vaultPublicKey
            } else {
                session.owner.use(mint: mint, timeAuthority: try #require(session.balance(for: mint)?.vmAuthority)).vaultPublicKey
            }
            var row = Ocp_Account_V1_TokenAccountInfo()
            row.address = vault.solanaAccountID
            row.mint = mint.solanaAccountID
            row.owner = session.ownerKeyPair.publicKey.solanaAccountID
            row.authority = session.ownerKeyPair.publicKey.solanaAccountID
            row.accountType = .primary
            row.balanceSource = .cache
            row.managementState = .locked
            row.balance = quarks
            return row
        }
        changeRows?(&rows)
        var response = Ocp_Account_V1_GetTokenAccountInfosResponse()
        for row in rows {
            response.tokenAccountInfos[try PublicKey(row.address.value).base58] = row
        }
        return try AccountInfoService.everyPrimaryAccount(in: response).get()
    }

    func storeHoldings(_ accounts: [AccountInfo], at now: Date) async throws -> [PublicKey: UInt64] {
        session.storeBalances(accounts, at: now)
        return Dictionary(uniqueKeysWithValues: accounts.map { ($0.mint, $0.quarks) })
    }

    func refreshMintMetadata(mint: PublicKey) async throws -> StoredMintMetadata {
        defer { onRead?() }
        if let metadataError { throw metadataError }
        if let changed = metadata[mint] { return changed }
        return try await session.fetchMintMetadata(mint: mint)
    }

    /// Stores what it answers, as the session does.
    func refreshUserFlags() async throws -> UserFlags {
        defer { onRead?() }
        flagReads += 1
        if let flagsError { throw flagsError }
        guard let flags = serverFlags ?? session.userFlags else { throw URLError(.timedOut) }
        session.userFlags = flags
        return flags
    }

    func sell(amount: ExchangedFiat, verifiedState: VerifiedState, in mint: PublicKey, swapId: SwapId, fundingIntentID: PublicKey, capsToBalance: Bool, maxProofAge: TimeInterval?, mayFund: (@Sendable () -> Bool)?) async throws -> SwapId {
        log.append("sell")
        saleProofLimits.append(maxProofAge)
        recorded[swapId] = .init(
            swapID: swapId, from: mint, to: .usdf, quarks: amount.onChainAmount.quarks, fundingSource: .submitIntent(id: fundingIntentID)
        )
        sells.append((mint, amount.onChainAmount.quarks))
        sellCaps.append(capsToBalance)
        sellValues.append(amount.nativeAmount.value)
        sellTerms.append((swapId, fundingIntentID))
        sellIDs.insert(swapId)
        states[swapId] = .created
        try sign(mayFund)
        states[swapId] = .funding
        try onSaleSigned?()
        return swapId
    }

    func withdrawAsUSDC(amount: ExchangedFiat, verifiedState: VerifiedState, destinationOwner: PublicKey, fee: TokenAmount, swapId: SwapId, fundingIntentID: PublicKey, mayFund: (@Sendable () -> Bool)?) async throws -> SwapId {
        log.append("send")
        withdrawals.append((amount.onChainAmount.quarks, fee.quarks, destinationOwner, swapId))
        states[swapId] = .created
        try sign(mayFund)
        states[swapId] = .funding
        onSend?()
        return swapId
    }

    /// Throws what the client throws when `mayFund` refuses a created swap's funding.
    private func sign(_ mayFund: (@Sendable () -> Bool)?) throws {
        guard mayFund?() ?? true else { throw ErrorSwap.fundingIntent(.grpcError(CancellationError())) }
    }

    func everyPendingSwap() async throws -> [SwapMetadata] {
        if let pendingError { throw pendingError }
        return pending
    }

    func fundCreatedWithdrawal(swapId: SwapId, fundingIntentID: PublicKey, amount: ExchangedFiat, to toMint: PublicKey, verifiedState: VerifiedState, mayFund: (@Sendable () -> Bool)?) async throws {
        try await session.fundCreatedWithdrawal(
            swapId: swapId, fundingIntentID: fundingIntentID, amount: amount, to: toMint, verifiedState: verifiedState, mayFund: mayFund, through: funder
        )
        try sign(mayFund)
        if toMint == .usdf {
            sellIDs.insert(swapId)
            recorded[swapId] = .init(swapID: swapId, from: amount.mint, to: toMint, quarks: amount.onChainAmount.quarks, fundingSource: .submitIntent(id: fundingIntentID))
        }
        states[swapId] = .funding
        if toMint == .usdf { try onSaleSigned?() }
    }

    func swapMetadata(swapId: SwapId) async throws -> SwapMetadata? {
        log.append("getSwap")
        return states[swapId].map { answer(swapId, $0) }
    }

    private func answer(_ swapId: SwapId, _ state: SwapState) -> SwapMetadata {
        guard var terms = recorded[swapId] else { return .makeTest(state: state, swapId: swapId) }
        changeTerms?(&terms)
        return .makeTest(
            state: state, swapId: terms.swapID, from: terms.from, to: terms.to, quarks: terms.quarks,
            feeQuarks: terms.feeQuarks, fundingSource: terms.fundingSource, kind: terms.kind
        )
    }

    func pollSwapState(swapId: SwapId, maxAttempts: Int, interval: Duration) async throws -> SwapMetadata {
        if let pollError { throw pollError }
        if sellIDs.contains(swapId) {
            try onSellFinalized?()
            guard sellAnswer == .finalized else { return answer(swapId, sellAnswer) }
        }
        states[swapId] = .finalized
        return answer(swapId, .finalized)
    }

    func updatePostTransaction() { postTransactionUpdates += 1 }
}

/// The real transport over a real session and rates controller.
@MainActor
private struct Production {
    let container: SessionContainer
    let calls: FakeSessionCalls
    let transport: SessionWithdrawTransport
    let store: WithdrawSubmissionStore
    private let defaults: UserDefaults
    let coordinator: WithdrawSubmissionCoordinator

    /// Holds `dollars` in USDF quarks, or no Dollars row when nil, and `tokens` of each launchpad
    /// mint, each priced at `supplyQuarks`. Shows amounts in `display` when given, else USD.
    init(
        dollars: UInt64?,
        tokens: [(PublicKey, UInt64)] = [],
        supplyQuarks: UInt64 = supply,
        feeQuarks: UInt64 = 250_000,
        display: (currency: CurrencyCode, fx: Double)? = nil,
        images: [PublicKey: URL] = [:]
    ) async throws {
        container = try SessionContainer.makeTest(
            holdings: (dollars.map { [.init(mint: .usdf, quarks: $0)] } ?? [])
                + tokens.map { .init(mint: .makeLaunchpad(address: $0.0, supplyFromBonding: supplyQuarks, imageURL: images[$0.0]), quarks: $0.1) }
        )
        container.ratesController.configureTestRates(
            balanceCurrency: display?.currency ?? .usd,
            rates: [.oneToOne] + (display.map { [Rate(exchangeRate: $0.fx, currency: $0.currency)] } ?? [])
        )
        await container.ratesController.awaitPendingRateWrites()
        container.session.userFlags = .fixture(withdrawalFeeAmount: TokenAmount(quarks: feeQuarks, mint: .usdf))
        await container.ratesController.verifiedProtoService.saveRates(
            [.freshRate()] + (display.map { [.freshRate(currencyCode: $0.currency.rawValue, rate: $0.fx)] } ?? [])
        )
        await container.ratesController.verifiedProtoService.saveReserveStates(tokens.map {
            .freshReserve(mint: $0.0, supplyFromBonding: supplyQuarks)
        })
        calls = FakeSessionCalls(session: container.session)
        transport = SessionWithdrawTransport(session: container.session, ratesController: container.ratesController, calls: calls)
        defaults = UserDefaults(suiteName: "WithdrawV2TransportTests.\(UUID().uuidString)")!
        store = WithdrawSubmissionStore(userID: container.session.userID, defaults: defaults)
        coordinator = Self.coordinator(over: transport, store: store)
    }

    /// The coordinator a launch starts with, over `store`'s kept attempt.
    static func coordinator(over transport: any WithdrawTransport, store: WithdrawSubmissionStore) -> WithdrawSubmissionCoordinator {
        WithdrawSubmissionCoordinator(
            transport: transport,
            store: store,
            timing: .init(
                callTimeout: .seconds(5),
                waitTimeout: .seconds(5),
                deliveryChecks: 3,
                deliveryInterval: .zero,
                balanceChecks: 3,
                balanceInterval: .zero,
                stillProcessingAfter: 30
            ),
            now: { Date(timeIntervalSince1970: 1_800_000_000) },
            sleep: { if $0 > .zero { try await Task.sleep(for: .seconds(3600)) } }
        )
    }

    /// The terms a review of `amountMicros` shows now.
    func terms(_ amountMicros: Int64 = 10_000_000) throws -> WithdrawReviewedTerms {
        let funds = try #require(WithdrawEntryFunds.current(session: container.session, ratesController: container.ratesController))
        return try #require(funds.reviewedTerms(plan: try WithdrawFunds.plan(funds, amountMicros)))
    }

    func prepared(_ amountMicros: Int64 = 10_000_000) async throws -> WithdrawAuthorization {
        try await transport.prepare(try terms(amountMicros), funds: try await transport.refreshedFunds())
    }

    /// Another transport over the same session, as after a relaunch.
    func relaunched() -> SessionWithdrawTransport {
        SessionWithdrawTransport(session: container.session, ratesController: container.ratesController, calls: calls)
    }

    /// The store a relaunch reads from what was persisted.
    func reloadedStore() -> WithdrawSubmissionStore {
        WithdrawSubmissionStore(userID: container.session.userID, defaults: defaults)
    }

    /// Keeps a sale for `terms` from before a relaunch, which may have been signed at `signedFee`, or
    /// at the reviewed fee, and which the server holds in CREATED. Returns its swap id.
    func keepCreatedSale(_ terms: WithdrawReviewedTerms, signedFee: SignedFee = .reviewed) async throws -> SwapId {
        let earlier = relaunched()
        var authorization = try await earlier.prepare(terms, funds: try await earlier.refreshedFunds())
        let sale = try #require(authorization.sells.first)
        switch signedFee {
        case .reviewed: authorization.keepSignedFees([sale.source: sale.soldQuarks - sale.netQuarks])
        case .quarks(let quarks): authorization.keepSignedFees([sale.source: quarks])
        case .missing: break
        }
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        let swapID = try #require(ids.swap)
        var kept = WithdrawSubmissionStore.Attempt(
            id: UUID(),
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            amountMicros: terms.amountMicros,
            receiveMicros: terms.amountMicros - terms.feeMicros,
            currency: terms.currency.rawValue,
            destination: WithdrawFunds.destination.base58,
            authorization: authorization,
            sells: [.init(source: sale.source, quarks: sale.quarks, netQuarks: sale.netQuarks, ids: ids, mayLand: true)]
        )
        // A swipe on the review kept the conversion it approved and each sale's share of it.
        kept.approvedConversionQuarks = sale.quarks
        kept.sells[0].approvedQuarks = sale.quarks
        kept.sells[0].soldQuarks = sale.soldQuarks
        try #require(store.begin(kept, replacing: nil))
        let terms = FakeSessionCalls.SwapTerms(
            swapID: swapID, from: try PublicKey(base58: sale.source), to: .usdf, quarks: sale.quarks,
            fundingSource: .submitIntent(id: try #require(ids.fundingIntent))
        )
        calls.recorded[swapID] = terms
        calls.states[swapID] = .created
        calls.pending = [.makeTest(
            state: .created, swapId: swapID, from: terms.from, to: terms.to, quarks: terms.quarks,
            fundingSource: terms.fundingSource, kind: terms.kind
        )]
        return swapID
    }

    /// The fee kept for a sale made before a relaunch.
    enum SignedFee: Sendable {
        case reviewed, missing
        case quarks(UInt64)
    }

    func submit(_ terms: WithdrawReviewedTerms) async {
        await coordinator.submit(terms: terms, address: WithdrawFunds.destination)
    }

    /// Stores a reserve of `supplyQuarks` for `mints`, newer than the one priced with.
    func moveReserve(of mints: [PublicKey], to supplyQuarks: UInt64) async {
        await container.ratesController.verifiedProtoService.saveReserveStates(mints.map {
            .freshReserve(mint: $0, supplyFromBonding: supplyQuarks)
        })
    }

    /// Replaces every proof held with the same USD rate and `mints` reserves, signed `rate` and
    /// `reserve` seconds ago.
    func ageProofs(rate: TimeInterval = 0, reserve: TimeInterval = 0, of mints: [PublicKey]) async {
        let pins = container.ratesController.verifiedProtoService
        await pins.clear()
        await pins.saveRates([.freshRate(age: rate)])
        await pins.saveReserveStates(mints.map { .freshReserve(mint: $0, supplyFromBonding: supply, age: reserve) })
    }

    /// Makes the pool of `mint` charge `sellFeeBps`, as the server answers it.
    func charge(_ sellFeeBps: Int, for mint: PublicKey) async throws {
        calls.metadata[mint] = try await container.session.fetchMintMetadata(mint: mint).changed(sellFeeBps: sellFeeBps)
    }

    /// Credits what the review said each sale made so far delivers to `dollars`, and takes its
    /// tokens from `tokens`, as each sale's wait answers.
    func creditSales(dollars: UInt64, tokens: [PublicKey: UInt64]) {
        calls.onSellFinalized = { [self] in
            var balances = tokens
            balances[.usdf] = dollars
            for sale in try #require(store.attempt).authorization.sells.prefix(calls.sells.count) {
                balances[.usdf]! += sale.netQuarks
                balances[try PublicKey(base58: sale.source)]! -= sale.quarks
            }
            try hold(balances)
        }
    }

    /// Stores `balances` through the step a balance fetch stores what it read with.
    func hold(_ balances: [PublicKey: UInt64]) throws {
        let accounts = try balances.map { mint, quarks in
            var proto = Ocp_Account_V1_TokenAccountInfo()
            proto.address = mint.solanaAccountID
            proto.mint = mint.solanaAccountID
            proto.owner = mint.solanaAccountID
            proto.authority = mint.solanaAccountID
            proto.balance = quarks
            return try AccountInfo(proto)
        }
        container.session.storeBalances(accounts, at: .now)
    }
}

/// Runs `beforeSend` once the send's ids are kept and before it is signed, and `beforeSell`
/// with each sale's number, from 1, once its ids are kept. `beforeFund` gets the number of each kept
/// swap funded again.
private final class ChangingTransport: WithdrawTransport {
    private let base: SessionWithdrawTransport
    private let beforeSell: (Int) async throws -> Void
    private let beforeSend: () async throws -> Void
    private let beforeFund: (Int) async throws -> Void
    private(set) var sellCalls = 0
    private(set) var fundCalls = 0
    private(set) var sendCalls = 0

    init(
        base: SessionWithdrawTransport,
        beforeSell: @escaping (Int) async throws -> Void = { _ in },
        beforeSend: @escaping () async throws -> Void = {},
        beforeFund: @escaping (Int) async throws -> Void = { _ in }
    ) {
        self.base = base
        self.beforeSell = beforeSell
        self.beforeSend = beforeSend
        self.beforeFund = beforeFund
    }

    func send(_ authorization: WithdrawAuthorization, destination: PublicKey, swapID: SwapId, fundingIntentID: PublicKey, mayFund: @escaping @Sendable () -> Bool) async throws {
        sendCalls += 1
        try await beforeSend()
        try await base.send(authorization, destination: destination, swapID: swapID, fundingIntentID: fundingIntentID, mayFund: mayFund)
    }

    var conversions: WithdrawConversions { base.conversions }

    func refreshedFunds() async throws -> WithdrawEntryFunds { try await base.refreshedFunds() }

    func trackedFunds(of sources: Set<String>, after sales: [WithdrawSale]) async throws -> WithdrawEntryFunds {
        try await base.trackedFunds(of: sources, after: sales)
    }

    func prepare(_ terms: WithdrawReviewedTerms, funds: WithdrawEntryFunds) async throws -> WithdrawAuthorization {
        try await base.prepare(terms, funds: funds)
    }

    func sell(_ sell: WithdrawAuthorization.Sell, under authorization: WithdrawAuthorization, swapID: SwapId, fundingIntentID: PublicKey, willSign: WillSignSale, mayFund: @escaping @Sendable () -> Bool) async throws {
        sellCalls += 1
        try await beforeSell(sellCalls)
        try await base.sell(sell, under: authorization, swapID: swapID, fundingIntentID: fundingIntentID, willSign: willSign, mayFund: mayFund)
    }

    func pendingSwaps() async throws -> [PendingWithdrawSwap] { try await base.pendingSwaps() }

    func fund(_ pending: PendingWithdrawSwap, sell: WithdrawAuthorization.Sell?, under authorization: WithdrawAuthorization, fundingIntentID: PublicKey, willSign: WillSignSale, mayFund: @escaping @Sendable () -> Bool) async throws {
        fundCalls += 1
        try await beforeFund(fundCalls)
        try await base.fund(pending, sell: sell, under: authorization, fundingIntentID: fundingIntentID, willSign: willSign, mayFund: mayFund)
    }

    func state(of swapID: SwapId, sale: WithdrawSale?) async throws -> SwapState? { try await base.state(of: swapID, sale: sale) }

    func waitForTerminalState(of swapID: SwapId, sale: WithdrawSale?) async throws -> SwapState {
        try await base.waitForTerminalState(of: swapID, sale: sale)
    }

    func reportFailure(_ error: Error, metadata: [String: String]) {}

    func trackWithdrawal(amountMicros: Int64, currency: CurrencyCode, successful: Bool, error: Error?) {}
}

@MainActor
@Suite("Withdraw v2 transport")
struct WithdrawV2TransportTests {

    // MARK: Whole withdrawals

    @Test("The funds a review reads carry each balance's icon: Dollars its own, a currency with none, none")
    func currentFunds_carryIcons() async throws {
        let jeffyIcon = try #require(URL(string: "https://example.com/jeffy.png"))
        let rig = try await Production(
            dollars: 4_000_050,
            tokens: [(.jeffy, 2_000 * token), (.mock, 1_000 * token)],
            images: [.jeffy: jeffyIcon]
        )
        let funds = try #require(WithdrawEntryFunds.current(session: rig.container.session, ratesController: rig.container.ratesController))
        #expect(funds.imageURL(of: WithdrawEntryFunds.dollarsID) == MintMetadata.usdf.imageURL)
        #expect(funds.imageURL(of: PublicKey.jeffy.base58) == jeffyIcon)
        #expect(funds.imageURL(of: PublicKey.mock.base58) == nil)
    }

    @Test("A sale and send sign the quantities priced before the first sale")
    func submit_saleThenSend_signsAuthorizedQuantities() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        rig.calls.onSellFinalized = {
            let sale = try #require(rig.store.attempt?.authorization.sells.first)
            try rig.hold([.usdf: 4_000_050 + sale.netQuarks, .jeffy: 2_000 * token - sale.quarks])
        }
        let expected = try await rig.prepared()

        await rig.submit(try rig.terms())

        #expect(expected.sells.count == 1)
        #expect(rig.calls.sells.map(\.quarks) == expected.sells.map(\.quarks))
        #expect(rig.calls.sellCaps == [false])
        // B3: the sale is sized to the $5.999950 the Dollars fall short by, and its 1% fee comes out
        // of what it pays: floor(5_999_950 x 0.99) = 5_939_950. The send is the Dollars held then,
        // 4_000_050 + 5_939_950 = 9_940_000, and the receipt is that less the 250_000 flat fee.
        #expect(expected.sells[0].netQuarks == 5_939_950)
        #expect(rig.calls.withdrawals.map(\.quarks) == [9_940_000])
        #expect(rig.calls.withdrawals.map(\.feeQuarks) == [250_000])
        #expect(rig.calls.withdrawals.map(\.destination) == [WithdrawFunds.destination])
        guard case .succeeded(let receipt) = rig.coordinator.state else {
            Issue.record("Expected success, got \(rig.coordinator.state)")
            return
        }
        #expect(receipt.usdcMicros == 9_690_000)
    }

    @Test("A finalized sale whose Dollars are missing from the accounts read after it sends nothing")
    func submit_saleNotDelivered_sendsNothing() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])

        await rig.submit(try rig.terms())

        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.calls.sells.count == 1)
        #expect(rig.calls.withdrawals.isEmpty)
    }

    @Test("A poll the server refuses leaves a funded send unknown, and a retry sends nothing", arguments: [
        ClientError.swapDenied, .swapRejected,
    ])
    func submit_pollRefused_staysUnknown(error: ClientError) async throws {
        let rig = try await Production(dollars: 20_000_000)
        rig.calls.pollError = error
        let terms = try rig.terms()

        await rig.submit(terms)
        #expect(rig.coordinator.state == .stillProcessing)
        let ids = try #require(rig.store.attempt?.send?.ids)
        await rig.submit(terms)

        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.calls.withdrawals.map(\.swapID) == [ids.swap!])
        #expect(rig.store.attempt?.send?.ids.swap == ids.swap)
    }

    @Test("A second source with no usable pin stops the withdrawal before the first sale", arguments: [false, true])
    func submit_secondPinUnusable_sellsNothing(stale: Bool) async throws {
        let rig = try await Production(dollars: 0, tokens: [(.jeffy, 500 * token), (.second, 2_000 * token)])
        let terms = try rig.terms()
        #expect(terms.plan.legs.filter(\.conversion).count == 2)
        let pins = rig.container.ratesController.verifiedProtoService
        await pins.clear()
        await pins.saveRates([.freshRate()])
        await pins.saveReserveStates([.freshReserve(mint: .jeffy, supplyFromBonding: supply)])
        if stale {
            await pins.saveReserveStates([.staleReserve(mint: .second, supplyFromBonding: supply)])
        }

        await rig.submit(terms)

        #expect(rig.calls.sells.isEmpty)
        #expect(rig.calls.withdrawals.isEmpty)
        #expect(rig.coordinator.state == .failed(.rateUnavailable))
    }

    // MARK: The account proof

    /// Credits the first sale's Dollars and takes its tokens, as its wait answers.
    private func deliver(on rig: Production) {
        rig.calls.onSellFinalized = {
            let sale = try #require(rig.store.attempt?.authorization.sells.first)
            try rig.hold([.usdf: 4_000_050 + sale.netQuarks, .jeffy: 2_000 * token - sale.quarks])
        }
    }

    @Test("The accounts a send is paid from are read after the sale reads back finalized")
    func submit_readsAccountsAfterFinalizedSale() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        deliver(on: rig)

        await rig.submit(try rig.terms())

        #expect(rig.calls.log == ["accounts", "sell", "getSwap", "accounts", "send"])
    }

    @Test("The live session's own answer is that conversions are available")
    func session_conversions_available() async throws {
        let rig = try await Production(dollars: 20_000_000)

        #expect(rig.container.session.withdrawConversions == .available)
        let live = SessionWithdrawTransport(session: rig.container.session, ratesController: rig.container.ratesController)
        #expect(live.conversions == .available)
    }

    @Test("While conversions are paused a mixed withdrawal calls nothing, on the first swipe or a retry")
    func paused_mixed_callsNothing() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        rig.calls.withdrawConversions = .paused
        let terms = try rig.terms()

        for _ in 1...2 {
            await rig.submit(terms)
            #expect(rig.coordinator.state == .failed(.couldNotComplete))
            #expect(rig.store.attempt == nil)
        }
        #expect(rig.calls.sells.isEmpty)
        #expect(rig.calls.withdrawals.isEmpty)
        #expect(rig.calls.funded.isEmpty)
    }

    @Test("While conversions are paused a Dollars withdrawal still sends")
    func paused_dollarsOnly_sends() async throws {
        let rig = try await Production(dollars: 20_000_000)
        rig.calls.withdrawConversions = .paused

        await rig.submit(try rig.terms())

        #expect(rig.calls.withdrawals.map(\.quarks) == [10_000_000])
        guard case .succeeded = rig.coordinator.state else {
            Issue.record("Expected success, got \(rig.coordinator.state)")
            return
        }
    }

    @Test("While conversions are paused the transport itself refuses to sell, send or fund for a mixed withdrawal")
    func paused_transport_refusesEveryCall() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        let authorization = try await rig.prepared()
        let sale = try #require(authorization.sells.first)
        let id = SwapId.generate()
        let fundingID = try #require(PublicKey.generate())
        let created = PendingWithdrawSwap(
            swapID: id, state: .created, fundingIntentID: fundingID, fromMint: .jeffy, toMint: .usdf,
            destinationOwner: nil, amountQuarks: sale.quarks, feeQuarks: 0
        )
        rig.calls.withdrawConversions = .paused

        await #expect(throws: WithdrawTransportError.conversionsPaused) {
            try await rig.transport.sell(sale, under: authorization, swapID: id, fundingIntentID: fundingID)
        }
        await #expect(throws: WithdrawTransportError.conversionsPaused) {
            try await rig.transport.send(authorization, destination: WithdrawFunds.destination, swapID: id, fundingIntentID: fundingID)
        }
        for sell in [sale, nil] {
            await #expect(throws: WithdrawTransportError.conversionsPaused) {
                try await rig.transport.fund(created, sell: sell, under: authorization, fundingIntentID: fundingID)
            }
        }
        #expect(rig.calls.sells.isEmpty)
        #expect(rig.calls.withdrawals.isEmpty)
        #expect(rig.calls.funded.isEmpty)
    }

    @Test("A sale the server holds in CREATED is not funded while conversions are paused")
    func paused_createdSale_isNotFunded() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        let terms = try rig.terms()
        let swapID = try await rig.keepCreatedSale(terms)
        rig.calls.withdrawConversions = .paused

        for _ in 1...2 {
            await rig.submit(terms)
            #expect(rig.coordinator.state == .stillProcessing)
        }
        #expect(rig.calls.funded.isEmpty)
        #expect(rig.calls.sells.isEmpty)
        #expect(rig.calls.withdrawals.isEmpty)
        #expect(rig.store.attempt?.sells.map(\.ids.swap) == [swapID])
    }

    @Test("Dollars that arrive from elsewhere never stand in for a sale that has not finalized")
    func submit_unrelatedCredit_sendsNothing() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        rig.calls.sellAnswer = .funding
        rig.calls.onSellFinalized = { try rig.hold([.usdf: 50_000_000]) }

        await rig.submit(try rig.terms())
        #expect(rig.coordinator.state == .stillProcessing)
        await rig.coordinator.checkStatus()
        await rig.coordinator.resume()
        await rig.submit(try rig.terms())

        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.calls.sells.count == 1)
        #expect(rig.calls.withdrawals.isEmpty)
        #expect(rig.store.attempt?.sells.first?.mayLand == true)
    }

    enum OtherTerms: CaseIterable, Sendable {
        case swapID, fundingID, fundingKind, from, to, amountUp, amountDown, fee, kind

        fileprivate func change(_ terms: inout FakeSessionCalls.SwapTerms) {
            switch self {
            case .swapID: terms.swapID = .generate()
            case .fundingID: terms.fundingSource = .submitIntent(id: .generate()!)
            case .fundingKind: terms.fundingSource = .coinbaseOnramp(orderId: "order")
            case .from: terms.from = .mock
            case .to: terms.to = .usdc
            case .amountUp: terms.quarks += 1
            case .amountDown: terms.quarks -= 1
            case .fee: terms.feeQuarks = 1
            case .kind: terms.kind = .stablecoin(destinationOwner: WithdrawFunds.destination)
            }
        }
    }

    @Test("A finalized swap under any other terms proves no sale", arguments: OtherTerms.allCases)
    func finalizedUnderOtherTerms_provesNothing(other: OtherTerms) async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        deliver(on: rig)
        rig.calls.changeTerms = { other.change(&$0) }

        await rig.submit(try rig.terms())
        #expect(rig.coordinator.state == .stillProcessing)

        let kept = try #require(rig.store.attempt?.sells.first)
        let sale = WithdrawSale(
            swapID: try #require(kept.ids.swap),
            fundingIntentID: try #require(kept.ids.fundingIntent),
            source: .jeffy,
            quarks: kept.quarks
        )
        let reads = rig.calls.log.filter { $0 == "accounts" }.count
        await #expect(throws: WithdrawTransportError.saleUnproven) {
            _ = try await rig.transport.trackedFunds(of: [PublicKey.jeffy.base58], after: [sale])
        }
        #expect(rig.calls.log.filter { $0 == "accounts" }.count == reads)
        #expect(rig.calls.sells.count == 1)
        #expect(rig.calls.withdrawals.isEmpty)
    }

    @Test("A sale read back in any state but finalized proves nothing", arguments: [
        nil, .unknown, .created, .funding, .funded, .submitting, .failed, .cancelling, .cancelled,
    ] as [SwapState?])
    func unfinishedSale_provesNothing(state: SwapState?) async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        let authorization = try await rig.prepared()
        let sell = try #require(authorization.sells.first)
        let sale = WithdrawSale(swapID: .generate(), fundingIntentID: .generate()!, source: .jeffy, quarks: sell.quarks)
        try await rig.transport.sell(sell, under: authorization, swapID: sale.swapID, fundingIntentID: sale.fundingIntentID)
        rig.calls.states[sale.swapID] = state

        await #expect(throws: WithdrawTransportError.saleUnproven) {
            _ = try await rig.transport.trackedFunds(of: [PublicKey.jeffy.base58], after: [sale])
        }
        #expect(!rig.calls.log.contains("accounts"))

        rig.calls.states[sale.swapID] = .finalized
        _ = try await rig.transport.trackedFunds(of: [PublicKey.jeffy.base58], after: [sale])
        #expect(rig.calls.log.last == "accounts")
    }

    enum BadRow: CaseIterable, Sendable {
        case missing, duplicate, unparseable, otherOwner, otherAuthority, otherAddress
        case unknownBalance, chainBalance, unknownManagement, unlocked

        fileprivate func change(_ rows: inout [Ocp_Account_V1_TokenAccountInfo], of mint: PublicKey) {
            guard let index = rows.firstIndex(where: { $0.mint == mint.solanaAccountID }) else { return }
            let other = PublicKey.generate()!.solanaAccountID
            switch self {
            case .missing: rows.remove(at: index)
            case .duplicate:
                var copy = rows[index]
                copy.address = other
                rows.append(copy)
            case .unparseable: rows[index].owner = .init()
            case .otherOwner: rows[index].owner = other
            case .otherAuthority: rows[index].authority = other
            case .otherAddress: rows[index].address = other
            case .unknownBalance: rows[index].balanceSource = .unknown
            case .chainBalance: rows[index].balanceSource = .blockchain
            case .unknownManagement: rows[index].managementState = .unknown
            case .unlocked: rows[index].managementState = .unlocked
            }
        }
    }

    @Test("A Dollars or source account the server doesn't fully vouch for sells nothing, and sends nothing after a sale",
          arguments: BadRow.allCases, [PublicKey.usdf, .jeffy])
    func untrustedRow_failsClosed(row: BadRow, mint: PublicKey) async throws {
        for afterSale in [false, true] {
            let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
            deliver(on: rig)
            rig.calls.changeRows = { rows in
                guard !afterSale || !rig.calls.sells.isEmpty else { return }
                row.change(&rows, of: mint)
            }

            await rig.submit(try rig.terms())

            #expect(rig.calls.sells.count == (afterSale ? 1 : 0))
            #expect(rig.calls.withdrawals.isEmpty)
            guard case .failed(let route) = rig.coordinator.state else {
                Issue.record("Expected a failure, got \(rig.coordinator.state)")
                continue
            }
            #expect((route == .partiallyConverted) == afterSale)
        }
    }

    @Test("A held currency the withdrawal doesn't sell stops it only when the server's answer about it can't be trusted", arguments: [
        (nil, true),
        (.duplicate, false),
        (.unparseable, false),
        (.otherOwner, false),
        (.otherAuthority, false),
        (.unknownBalance, false),
    ] as [(BadRow?, Bool)])
    func unsoldRow(row: BadRow?, isTrusted: Bool) async throws {
        for afterSale in [false, true] {
            let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token), (.second, 5_000 * token)])
            let terms = try rig.terms()
            try #require(terms.plan.legs.filter(\.conversion).map(\.source) == [PublicKey.jeffy.base58])
            deliver(on: rig)
            rig.calls.changeRows = { rows in
                guard !afterSale || !rig.calls.sells.isEmpty else { return }
                row?.change(&rows, of: .second)
            }

            await rig.submit(terms)

            #expect(rig.calls.sells.count == (isTrusted || afterSale ? 1 : 0))
            #expect(rig.calls.withdrawals.count == (isTrusted ? 1 : 0))
            #expect((rig.coordinator.state == .failed(.partiallyConverted)) == (!isTrusted && afterSale))
        }
    }

    // MARK: Funds

    @Test("User flags that can't be read refuse the withdrawal instead of reading as a zero fee")
    func refreshedFunds_noUserFlags_throws() async throws {
        let rig = try await Production(dollars: 20_000_000)
        rig.container.session.userFlags = nil

        #expect(WithdrawEntryFunds.current(session: rig.container.session, ratesController: rig.container.ratesController) == nil)
        await #expect(throws: URLError.self) {
            _ = try await rig.transport.refreshedFunds()
        }
    }

    @Test("Refreshed funds take the fee the server charges now, not the cached one")
    func refreshedFunds_staleCachedFee_isReplaced() async throws {
        let rig = try await Production(dollars: 20_000_000)
        rig.calls.serverFlags = .fixture(withdrawalFeeAmount: TokenAmount(quarks: 500_000, mint: .usdf))

        #expect(try await rig.transport.refreshedFunds().fee.quarks == 500_000)
        #expect(rig.calls.flagReads == 1)
    }

    @Test("A swipe on a review with an out-of-date flat fee starts nothing")
    func submit_staleReviewedFee_sendsNothing() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        let terms = try rig.terms()
        rig.calls.serverFlags = .fixture(withdrawalFeeAmount: TokenAmount(quarks: 250_001, mint: .usdf))

        await rig.submit(terms)

        #expect(rig.coordinator.state == .failed(.feeChanged))
        #expect(rig.calls.sells.isEmpty)
        #expect(rig.calls.withdrawals.isEmpty)
        #expect(rig.store.attempt == nil)
    }

    @Test("Stored balances that differ from the ones just fetched are refused as a mixed snapshot")
    func refreshedFunds_incoherent_quoteChanged() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        rig.calls.holdings = [.usdf: 10_000_000, .jeffy: 2_000 * token]

        await #expect(throws: WithdrawTransportError.quoteChanged) {
            _ = try await rig.transport.refreshedFunds()
        }
        rig.calls.holdings = [.usdf: 4_000_050, .jeffy: 2_000 * token]
        #expect(try await rig.transport.refreshedFunds().holdings[WithdrawEntryFunds.dollarsID] == 4_000_050)
    }

    @Test("A positive balance the server lists and the session never stored is refused, Dollars included")
    func refreshedFunds_unstoredRow_quoteChanged() async throws {
        let rig = try await Production(dollars: nil, tokens: [(.jeffy, 2_000 * token)])
        rig.calls.holdings = [.usdf: 10_000_000, .jeffy: 2_000 * token]

        await #expect(throws: WithdrawTransportError.quoteChanged) {
            _ = try await rig.transport.refreshedFunds()
        }
        rig.calls.holdings = [.jeffy: 2_000 * token]
        #expect(try await rig.transport.refreshedFunds().holdings == [PublicKey.jeffy.base58: 2_000 * token])
    }

    @Test("A stored row the server left out is refused when positive, and proves nothing when zero", arguments: [0, 5])
    func refreshedFunds_rowLeftOut(stored: UInt64) async throws {
        let rig = try await Production(dollars: 10_000_000, tokens: [(.jeffy, stored)])
        rig.calls.holdings = [.usdf: 10_000_000]

        if stored == 0 {
            #expect(try await rig.transport.refreshedFunds().holdings == [WithdrawEntryFunds.dollarsID: 10_000_000])
            rig.calls.holdings = [.usdf: 10_000_000, .jeffy: 0]
            #expect(try await rig.transport.refreshedFunds().holdings == [WithdrawEntryFunds.dollarsID: 10_000_000, PublicKey.jeffy.base58: 0])
        } else {
            await #expect(throws: WithdrawTransportError.quoteChanged) {
                _ = try await rig.transport.refreshedFunds()
            }
        }
    }

    @Test("After a relaunch, a finished sale pays for nothing until the server lists the account it sold from")
    func relaunch_soldRowLeftOut_holdsUntilListed() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        // The review made before the sale. A new review over the Dollars it delivered would plan
        // another sale, so the relaunched swipe resumes this one.
        let terms = try rig.terms()
        await rig.submit(terms)
        let sale = try #require(rig.store.attempt?.sells.first)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        try rig.hold([.usdf: 4_000_050 + sale.netQuarks, .jeffy: 0])
        let next = Production.coordinator(over: rig.relaunched(), store: rig.store)

        rig.calls.holdings = [.usdf: 4_000_050 + sale.netQuarks]
        await next.submit(terms: terms, address: WithdrawFunds.destination)
        #expect(next.state == .failed(.partiallyConverted))
        #expect(rig.calls.withdrawals.isEmpty)

        rig.calls.holdings = [.usdf: 4_000_050 + sale.netQuarks, .jeffy: 0]
        await next.submit(terms: terms, address: WithdrawFunds.destination)
        // The send is the Dollars held once the sale paid: 4_000_050 + 5_939_950.
        #expect(rig.calls.withdrawals.map(\.quarks) == [9_940_000])
        #expect(rig.calls.sells.count == 1)
        guard case .succeeded = next.state else {
            Issue.record("Expected success, got \(next.state)")
            return
        }
    }

    enum Change: CaseIterable, Sendable {
        case withdrawalFee, noFlags, rate, dollars
    }

    @Test("A fee, rate or balance that changed after the ids were kept is not signed, and the sale before it shows 4.3d",
          arguments: Change.allCases, [false, true])
    func submit_changedAfterPersistence_sendsNothing(change: Change, afterSale: Bool) async throws {
        let rig = try await Production(dollars: afterSale ? 4_000_050 : 20_000_000, tokens: afterSale ? [(.jeffy, 2_000 * token)] : [])
        let terms = try rig.terms()
        let pins = rig.container.ratesController.verifiedProtoService
        let transport = ChangingTransport(base: rig.transport, beforeSend: {
            switch change {
            case .withdrawalFee:
                // Only the server has the new fee; the session still caches the reviewed one.
                rig.calls.serverFlags = .fixture(withdrawalFeeAmount: TokenAmount(quarks: 600_000, mint: .usdf))
            case .noFlags:
                rig.calls.flagsError = URLError(.timedOut)
            case .rate:
                await pins.clear()
                await pins.saveRates([.staleRate()])
            case .dollars:
                // Less than the 1% the swipe tolerates: the send floor is 9_902_500, since
                // net x 100 >= 99 x 9_750_000 needs a net of 9_652_500 before the 250_000 fee.
                try rig.hold([.usdf: 9_000_000])
            }
        })
        if afterSale {
            rig.calls.onSellFinalized = {
                let sale = try #require(rig.store.attempt?.authorization.sells.first)
                try rig.hold([.usdf: 4_000_050 + sale.netQuarks, .jeffy: 2_000 * token - sale.quarks])
            }
        }
        let coordinator = Production.coordinator(over: transport, store: rig.store)

        await coordinator.submit(terms: terms, address: WithdrawFunds.destination)

        #expect(transport.sendCalls == 1)
        let unread = change == .rate || change == .noFlags
        let route: WithdrawFailureRoute = if afterSale {
            .partiallyConverted
        } else if unread {
            .rateUnavailable
        } else {
            change == .withdrawalFee ? .feeChanged : .balanceChanged
        }
        #expect(coordinator.state == .failed(route))
        #expect(rig.calls.sells.count == (afterSale ? 1 : 0))
        #expect(rig.calls.withdrawals.isEmpty)
        #expect(rig.store.attempt?.send?.mayLand == false)
    }

    enum SaleChange: CaseIterable, Sendable {
        case poolFeeUp, poolFeeOnePoint, noMetadata, withdrawalFee, noFlags, reserveLower, tokens

        /// Whether the terms couldn't be read, as opposed to read and different.
        var isUnread: Bool { self == .noMetadata || self == .noFlags }

        /// What the change shows when nothing was sold yet.
        var refusal: WithdrawFailureRoute {
            switch self {
            case .poolFeeUp, .poolFeeOnePoint, .withdrawalFee: .feeChanged
            case .noMetadata, .noFlags: .rateUnavailable
            // B7: a net that fell past 1% asks, and with no sale finished that is the requote route.
            case .reserveLower: .feeChanged
            case .tokens: .balanceChanged
            }
        }
    }

    /// The sale being dispatched, and the one whose terms changed.
    enum Dispatch: CaseIterable, Sendable {
        case first, firstWithSecondChanged, second

        var number: Int { self == .second ? 2 : 1 }
    }

    @Test("Terms that changed after a sale's ids were kept, its own or a later sale's, stop it, and the sale before it shows 4.3d",
          arguments: SaleChange.allCases, Dispatch.allCases)
    func submit_changedBeforeSale_sellsNothingMore(change: SaleChange, dispatch: Dispatch) async throws {
        let number = dispatch.number
        let rig = try await Production(dollars: 0, tokens: [(.jeffy, 500 * token), (.second, 2_000 * token)])
        let terms = try rig.terms()
        try #require(terms.plan.legs.map(\.source) == [PublicKey.jeffy.base58, PublicKey.second.base58])
        let mint: PublicKey = dispatch == .first ? .jeffy : .second
        let transport = ChangingTransport(base: rig.transport, beforeSell: { sale in
            guard sale == number else { return }
            switch change {
            case .poolFeeUp:
                try await rig.charge(200, for: mint)
            case .poolFeeOnePoint:
                // The reserve rose enough that the sale still delivers its share, and nothing shown
                // reads higher.
                await rig.moveReserve(of: [mint], to: supply + 200 * token)
                try await rig.charge(101, for: mint)
            case .noMetadata:
                rig.calls.metadataError = URLError(.timedOut)
            case .withdrawalFee:
                rig.calls.serverFlags = .fixture(withdrawalFeeAmount: TokenAmount(quarks: 249_999, mint: .usdf))
            case .noFlags:
                rig.calls.flagsError = URLError(.timedOut)
            case .reserveLower:
                // 30,000 tokens lower pays 2.6% less for the same quantity, so either sale alone takes
                // the whole net past 1% (500 tokens: 5,170,571 -> 5,036,281; gen_withdraw_v2.py `curve_net`).
                // A rise is never asked about, so no case moves the reserve up.
                await rig.moveReserve(of: [mint], to: supply - 30_000 * token)
            case .tokens:
                let held = try #require(rig.store.attempt?.authorization.sells.first { $0.source == mint.base58 }).quarks
                try rig.hold([mint: held - 1])
            }
        })
        rig.calls.onSellFinalized = {
            let sold = try #require(rig.store.attempt?.authorization.sells.first)
            try rig.hold([.usdf: sold.netQuarks, .jeffy: 0, .second: 2_000 * token])
        }
        let coordinator = Production.coordinator(over: transport, store: rig.store)

        await coordinator.submit(terms: terms, address: WithdrawFunds.destination)

        #expect(transport.sellCalls == number)
        #expect(rig.calls.sells.map(\.mint) == (number == 1 ? [] : [.jeffy]))
        #expect(rig.calls.withdrawals.isEmpty)
        let route: WithdrawFailureRoute = number == 2 ? .partiallyConverted : change.refusal
        #expect(coordinator.state == .failed(route))
        // The ids were kept before the terms were read again, and nothing went out under them.
        let sells = try #require(rig.store.attempt?.sells)
        try #require(sells.count == 2)
        let kept = sells[number - 1]
        #expect(kept.source == (number == 1 ? PublicKey.jeffy : .second).base58)
        #expect(kept.ids.swap != nil)
        #expect(!kept.mayLand)
    }

    @Test("An exchange rate that ticks after the ids are kept is not signed at the reviewed rate", arguments: [false, true])
    func submit_cadRateMovedAfterPersistence_quoteChanged(beforeSend: Bool) async throws {
        let rig = try await Production(dollars: 4_000_000, tokens: [(.jeffy, 2_000 * token)], display: (.cad, 1.40))
        let terms = try rig.terms(14_000_000)
        func tick() async {
            await rig.container.ratesController.verifiedProtoService.saveRates([.freshRate(currencyCode: "CAD", rate: 1.41)])
        }
        let transport = ChangingTransport(
            base: rig.transport,
            beforeSell: { _ in if !beforeSend { await tick() } },
            beforeSend: { if beforeSend { await tick() } }
        )
        rig.calls.onSellFinalized = {
            let sale = try #require(rig.store.attempt?.authorization.sells.first)
            try rig.hold([.usdf: 4_000_000 + sale.netQuarks, .jeffy: 2_000 * token - sale.quarks])
        }
        let coordinator = Production.coordinator(over: transport, store: rig.store)

        await coordinator.submit(terms: terms, address: WithdrawFunds.destination)

        #expect(transport.sellCalls == 1)
        #expect(transport.sendCalls == (beforeSend ? 1 : 0))
        #expect(rig.calls.sells.count == (beforeSend ? 1 : 0))
        #expect(rig.calls.withdrawals.isEmpty)
        #expect(coordinator.state == .failed(beforeSend ? .partiallyConverted : .balanceChanged))
    }

    // MARK: Signing

    @Test("A pool that fell after pricing is not sold into")
    func sell_poolFell_quoteChanged() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        let authorization = try await rig.prepared()
        let sale = try #require(authorization.sells.first)
        await rig.container.ratesController.verifiedProtoService.saveReserveStates([
            .freshReserve(mint: .jeffy, supplyFromBonding: supply / 2),
        ])

        // B7: a pool that halves pays far more than 1% less than the approved net, which only a fresh
        // review can settle, so the swipe asks for one (feeChanged) and sells nothing.
        await #expect(throws: WithdrawTransportError.feeChanged) {
            try await rig.transport.sell(sale, under: authorization, swapID: .generate(), fundingIntentID: .generate()!)
        }
        #expect(rig.calls.sells.isEmpty)
    }

    @Test("A balance below the authorized sale is not sold short")
    func sell_holdingsShort_quoteChanged() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        let authorization = try await rig.prepared()
        let sale = try #require(authorization.sells.first)
        try rig.hold([.usdf: 4_000_050, .jeffy: sale.quarks - 1])

        await #expect(throws: WithdrawTransportError.quoteChanged) {
            try await rig.transport.sell(sale, under: authorization, swapID: .generate(), fundingIntentID: .generate()!)
        }
        #expect(rig.calls.sells.isEmpty)
    }

    @Test("A fee that changed or can't be read after review is not signed", arguments: [500_000, 249_999, nil] as [UInt64?])
    func send_feeMoved_isNotSigned(feeQuarks: UInt64?) async throws {
        let rig = try await Production(dollars: 20_000_000)
        let authorization = try await rig.prepared()
        rig.calls.serverFlags = feeQuarks.map { .fixture(withdrawalFeeAmount: TokenAmount(quarks: $0, mint: .usdf)) }
        rig.calls.flagsError = feeQuarks == nil ? URLError(.timedOut) : nil

        await #expect(throws: feeQuarks == nil ? WithdrawTransportError.rateUnavailable : .feeChanged) {
            try await rig.transport.send(authorization, destination: WithdrawFunds.destination, swapID: .generate(), fundingIntentID: .generate()!)
        }
        #expect(rig.calls.withdrawals.isEmpty)
    }

    @Test("Dollars below the authorized amount are not sent short")
    func send_holdingsShort_quoteChanged() async throws {
        let rig = try await Production(dollars: 20_000_000)
        let authorization = try await rig.prepared()
        try rig.hold([.usdf: 9_999_999])

        await #expect(throws: WithdrawTransportError.quoteChanged) {
            try await rig.transport.send(authorization, destination: WithdrawFunds.destination, swapID: .generate(), fundingIntentID: .generate()!)
        }
        #expect(rig.calls.withdrawals.isEmpty)
    }

    @Test("A rate other than the reviewed one is not signed")
    func signedSend_rateMoved_quoteChanged() throws {
        let funds = WithdrawFunds.cad(fx: 1.40, feeMicros: 350_000)
        let terms = try #require(funds.reviewedTerms(plan: try WithdrawFunds.plan(funds, 14_000_000)))
        let authorization = WithdrawFunds.authorization(terms)
        func signed(currency: String, fx: Double) throws -> UInt64 {
            try authorization.signedSend(
                pin: .fresh(bonded: false, currencyCode: currency, exchangeRate: fx),
                fee: funds.fee,
                holdings: 20_000_000
            ).onChainAmount.quarks
        }

        #expect(try signed(currency: "CAD", fx: 1.40) == 10_000_000)
        #expect(throws: WithdrawTransportError.quoteChanged) { try signed(currency: "CAD", fx: 1.41) }
        #expect(throws: WithdrawTransportError.quoteChanged) { try signed(currency: "USD", fx: 1.40) }
    }

    @Test("The send is signed at the send, not at the amount entered")
    func signedSend_conversionWithdrawal_signsTheSend() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        let authorization = try await rig.prepared()

        let signed = try authorization.signedSend(
            pin: .fresh(bonded: false, currencyCode: "USD", exchangeRate: 1.0),
            fee: TokenAmount(quarks: 250_000, mint: .usdf),
            holdings: 9_940_000
        )

        #expect(signed.onChainAmount.quarks == 9_940_000)
        #expect(signed.nativeAmount.value == Decimal(string: "9.94"))
        #expect(throws: WithdrawTransportError.quoteChanged) {
            try authorization.signedSend(
                pin: .fresh(bonded: false, currencyCode: "USD", exchangeRate: 1.0),
                fee: TokenAmount(quarks: 250_000, mint: .usdf),
                holdings: 9_939_999
            )
        }
    }

    /// An installed build stored the send as `amountQuarks` and its display amount as `amountMicros`,
    /// with none of the new fields.
    @Test("A record stored before the send had its own figure signs its stored amount")
    func signedSend_legacyRecord_signsItsStoredAmount() throws {
        let funds = WithdrawFunds.usd(dollars: 20_000_000, tokens: [], feeQuarks: 250_000)
        let terms = try #require(funds.reviewedTerms(plan: try WithdrawFunds.plan(funds, 10_000_000)))
        var legacy = WithdrawFunds.authorization(terms)
        legacy.enteredQuarks = nil
        legacy.sendMicros = nil
        legacy.terms = nil

        let signed = try legacy.signedSend(
            pin: .fresh(bonded: false, currencyCode: "USD", exchangeRate: 1.0),
            fee: funds.fee,
            holdings: 20_000_000
        )

        #expect(signed.onChainAmount.quarks == 10_000_000)
        #expect(legacy.netQuarks == 9_750_000)
    }

    // MARK: Pricing

    /// Prices $10.00 from Dollars and a one-cent sale of Jeffy, holding `tokens` and `held`
    /// Dollars once reviewed. The cent is the smallest sale a plan makes: a leg that sells less
    /// than one smallest unit (10,000 micros here) is refused when the plan is made.
    private func priceCentSale(tokens: UInt64, held: UInt64 = 9_990_000) throws -> WithdrawAuthorization {
        func funds(dollars: UInt64, tokens: UInt64) -> WithdrawEntryFunds {
            WithdrawEntryFunds(
                currency: .usd,
                rate: .oneToOne,
                dollarsQuarks: dollars,
                sources: [WithdrawSource(id: PublicKey.jeffy.base58, tokenQuarks: tokens, supplyQuarks: supply, sellFeeBps: 100)],
                feeMicros: 250_000,
                fee: TokenAmount(quarks: 250_000, mint: .usdf)
            )
        }
        let reviewed = funds(dollars: 9_990_000, tokens: 10 * token)
        return try WithdrawAuthorization.price(
            terms: try #require(reviewed.reviewedTerms(plan: try WithdrawFunds.plan(reviewed))),
            funds: funds(dollars: held, tokens: tokens),
            pins: [
                WithdrawEntryFunds.dollarsID: .fresh(bonded: false),
                PublicKey.jeffy.base58: .fresh(bonded: true, supplyFromBonding: supply),
            ],
            sellFeeBps: [PublicKey.jeffy.base58: 100]
        )
    }

    @Test("A sale the tokens held cover exactly is priced, and one quark fewer is refused, not clamped")
    func price_tokensShort_quoteChanged() throws {
        let sold = try #require(try priceCentSale(tokens: 10 * token).sells.first).quarks

        #expect(try priceCentSale(tokens: sold).sells.map(\.quarks) == [sold])
        #expect(throws: WithdrawTransportError.quoteChanged) { try priceCentSale(tokens: sold - 1) }
    }

    @Test("Dollars other than the ones the sale was sized to are refused, more or fewer", arguments: [9_989_999, 9_990_001] as [UInt64])
    func price_dollarsMoved_quoteChanged(held: UInt64) throws {
        #expect(try priceCentSale(tokens: 10 * token).sells.count == 1)
        #expect(throws: WithdrawTransportError.quoteChanged) {
            try priceCentSale(tokens: 10 * token, held: held)
        }
    }

    /// B1: the amount entered is the total taken, so conversion fees come out of it. Worked by hand:
    /// the sale sells 5,999,950 and delivers 5,939,950, a fee of 60,000. The send is
    /// 10,000,000 − 60,000 = 9,940,000, which is exactly the Dollars held plus what the sale
    /// delivers (4,000,050 + 5,939,950). The net is 9,940,000 − 250,000 = 9,690,000.
    @Test("A conversion withdrawal is priced with the send as the amount less the conversion fees")
    func price_conversionWithdrawal_sendIsAmountLessConversionFees() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])

        let authorization = try await rig.prepared()

        #expect(authorization.sells.map(\.soldQuarks) == [5_999_950])
        #expect(authorization.sells.map(\.netQuarks) == [5_939_950])
        #expect(authorization.amountMicros == 10_000_000)
        #expect(authorization.enteredQuarks == 10_000_000)
        #expect(authorization.amountQuarks == 9_940_000)
        #expect(authorization.sendMicros == 9_940_000)
        #expect(authorization.netQuarks == 9_690_000)
        #expect(authorization.terms == WithdrawAuthorization.amountIncludesFees)
    }

    /// A swipe that replaces an untagged record writes its authorization without the tag and the amount
    /// entered. The send's display figure and the Dollars counted on stay, so it still signs the send.
    @Test("An authorization written without its tags keeps the send and the Dollars it was priced at, and signs the send")
    func dropTags_keepsTheSendFigures_andSigns() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        var authorization = try await rig.prepared()

        authorization.dropTags()

        #expect(authorization.terms == nil)
        #expect(authorization.enteredQuarks == nil)
        #expect(authorization.sendMicros == 9_940_000)
        #expect(authorization.dollarsQuarks == 4_000_050)
        let signed = try authorization.signedSend(
            pin: .fresh(bonded: false, currencyCode: "USD", exchangeRate: 1.0),
            fee: TokenAmount(quarks: 250_000, mint: .usdf),
            holdings: 9_940_000
        )
        #expect(signed.onChainAmount.quarks == 9_940_000)
        #expect(signed.nativeAmount.value == Decimal(string: "9.94"))
    }

    /// B7 sizes the sale so what it sells (before the fee) reaches the shortfall of 5,999,950 micros.
    /// `smallest_quantity(S, 2000 tokens, 5_999_950, 0)` gives 5,744,194,009,046 quarks, which sell
    /// for 5,999,950.0000004 and one fewer for 5,999,949.999999.
    @Test("A partial sale takes the fewest tokens that sell for the rest")
    func price_quantity_isSmallest() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        let sale = try #require(try await rig.prepared().sells.first)
        func delivered(_ quarks: UInt64) throws -> Decimal {
            let sold = DiscreteBondingCurve().sell(tokenQuarks: Int(quarks), feeBps: 0, supplyQuarks: Int(supply))
            return try #require(sold).netUSDF.asDecimal() * 1_000_000
        }

        #expect(sale.quarks == 5_744_194_009_046)
        #expect(try delivered(sale.quarks) >= 5_999_950)
        #expect(try delivered(sale.quarks - 1) < 5_999_950)
    }

    /// Both amounts take one more token quark once the reserve is 2,000 quarks lower (the fewest
    /// quarks netting 5,940,000 and 4,415,400, from `smallest_quantity` in gen_withdraw_v2.py).
    /// B7 prices the swipe at the approved quantity and stops only on a net that fell past 1%, so
    /// both swipes sell the reviewed quantity, which pays about one micro less. The send is the Dollars
    /// held once the sale paid. Worked by hand: $10.00 sells 6,000,000 and delivers 5,940,000, so
    /// 4,000,000 + 5,940,000 = 9,940,000; $8.46 sells 4,460,000 and delivers floor(4,460,000 x 0.99) =
    /// 4,415,400, so 4,000,000 + 4,415,400 = 8,415,400.
    @Test("One more token quark at the same cents still sends the reviewed quantity", arguments: [
        (10_000_000, 5_744_241_888_695, 9_940_000), (8_460_000, 4_269_612_774_372, 8_415_400),
    ] as [(Int64, UInt64, UInt64)])
    func submit_reserve2000QuarksLower(amountMicros: Int64, reviewed: UInt64, send: UInt64) async throws {
        let rig = try await Production(dollars: 4_000_000, tokens: [(.jeffy, 2_000 * token)])
        let terms = try rig.terms(amountMicros)
        #expect(terms.plan.legs.last?.tokenQuarks == reviewed)
        await rig.moveReserve(of: [.jeffy], to: supply - 2_000)
        let funds = try await rig.transport.refreshedFunds()
        let fresh = try #require(funds.reviewedTerms(plan: try WithdrawFunds.plan(funds, amountMicros)))
        #expect(fresh.plan.legs.last?.tokenQuarks == reviewed + 1)
        #expect(fresh.plan.legs.last?.soldMicros == terms.plan.legs.last?.soldMicros)
        rig.calls.onSellFinalized = {
            let sale = try #require(rig.store.attempt?.authorization.sells.first)
            try rig.hold([.usdf: 4_000_000 + sale.netQuarks, .jeffy: 2_000 * token - sale.quarks])
        }

        await rig.submit(terms)

        #expect(rig.calls.sells.map(\.quarks) == [reviewed])
        #expect(rig.calls.withdrawals.map(\.quarks) == [send])
        guard case .succeeded = rig.coordinator.state else {
            Issue.record("Expected success, got \(rig.coordinator.state)")
            return
        }
    }

    // MARK: Prices that moved

    /// A pool's reserve above the reviewed one, and the fee it charges.
    struct Pool: Sendable {
        var tokensAdded: UInt64 = 0
        var sellFeeBps = 100
    }

    /// $6.00 of Jeffy at a $0.06 fee, after its pool moves before the swipe and again at dispatch.
    struct Move: Sendable {
        let atSubmit: Pool
        let atDispatch: Pool
        /// The worth and fee signed in USDF quarks, or nil when a fresh review has to approve them.
        let signed: (soldQuarks: UInt64, feeQuarks: UInt64)?
    }

    /// B7: the swipe sells the approved quantity, 5,744,241,888,695 token quarks, at the price then. A rise
    /// is never asked about and the send stays at the approved 9,940,000; only a fee rate above the review's
    /// asks. The figures are `curve_gross` at the pool's supply in gen_withdraw_v2.py, with the sold figure
    /// rounded half-up and the fee that less floor(gross x (10,000 - bps) / 10,000).
    @Test("A sale is signed at what its tokens are worth now, and only a fee rate above the review's stops it", arguments: [
        Move(atSubmit: .init(), atDispatch: .init(), signed: (6_000_000, 60_000)),
        Move(atSubmit: .init(tokensAdded: 100), atDispatch: .init(tokensAdded: 100), signed: (6_000_526, 60_005)),
        Move(atSubmit: .init(), atDispatch: .init(tokensAdded: 100), signed: (6_000_526, 60_005)),
        Move(atSubmit: .init(tokensAdded: 100), atDispatch: .init(), signed: (6_000_000, 60_000)),
        Move(atSubmit: .init(sellFeeBps: 99), atDispatch: .init(sellFeeBps: 99), signed: (6_000_000, 59_400)),
        Move(atSubmit: .init(), atDispatch: .init(sellFeeBps: 99), signed: (6_000_000, 59_400)),
        // The fee back at the reviewed one is no rise: the review is the baseline, not the last read.
        Move(atSubmit: .init(sellFeeBps: 99), atDispatch: .init(), signed: (6_000_000, 60_000)),
        Move(atSubmit: .init(tokensAdded: 500), atDispatch: .init(tokensAdded: 800), signed: (6_004_212, 60_043)),
        // A price rise is never asked about, however far it shows, and the send stays the approved one.
        Move(atSubmit: .init(tokensAdded: 500), atDispatch: .init(tokensAdded: 900), signed: (6_004_739, 60_048)),
        Move(atSubmit: .init(tokensAdded: 800), atDispatch: .init(tokensAdded: 900), signed: (6_004_739, 60_048)),
        Move(atSubmit: .init(tokensAdded: 900), atDispatch: .init(tokensAdded: 900), signed: (6_004_739, 60_048)),
        Move(atSubmit: .init(), atDispatch: .init(tokensAdded: 900), signed: (6_004_739, 60_048)),
        // One more basis point asks, whatever the price did.
        Move(atSubmit: .init(tokensAdded: 200, sellFeeBps: 101), atDispatch: .init(tokensAdded: 200, sellFeeBps: 101), signed: nil),
        Move(atSubmit: .init(), atDispatch: .init(tokensAdded: 200, sellFeeBps: 101), signed: nil),
    ])
    func submit_poolMoved_signsCurrentWorth(move: Move) async throws {
        let rig = try await Production(dollars: 4_000_000, tokens: [(.jeffy, 2_000 * token)])
        let terms = try rig.terms()
        func apply(_ pool: Pool) async throws {
            await rig.moveReserve(of: [.jeffy], to: supply + pool.tokensAdded * token)
            try await rig.charge(pool.sellFeeBps, for: .jeffy)
        }
        try await apply(move.atSubmit)
        rig.creditSales(dollars: 4_000_000, tokens: [.jeffy: 2_000 * token])
        var keptFees: [[String: UInt64]] = []
        rig.calls.onSaleSigned = { keptFees.append(try #require(rig.store.attempt).authorization.signedFeeQuarks) }
        let coordinator = Production.coordinator(
            over: ChangingTransport(base: rig.transport, beforeSell: { _ in try await apply(move.atDispatch) }),
            store: rig.store
        )

        await coordinator.submit(terms: terms, address: WithdrawFunds.destination)

        guard let signed = move.signed else {
            #expect(rig.calls.sells.isEmpty)
            #expect(rig.calls.withdrawals.isEmpty)
            #expect(coordinator.state == .failed(.feeChanged))
            return
        }
        #expect(rig.calls.sells.map(\.quarks) == [5_744_241_888_695])
        #expect(rig.calls.sellValues == [Decimal(signed.soldQuarks) / 1_000_000])
        // The fee was kept before the sale's answer came back.
        #expect(keptFees == [[PublicKey.jeffy.base58: signed.feeQuarks]])
        #expect(rig.calls.withdrawals.map(\.quarks) == [9_940_000])
        #expect(rig.calls.withdrawals.map(\.feeQuarks) == [250_000])
        guard case .succeeded(let receipt) = coordinator.state else {
            Issue.record("Expected success, got \(coordinator.state)")
            return
        }
        #expect(receipt.usdcMicros == 9_690_000)
    }

    /// $8.42 whose fees show $0.05 and $0.03, and $0.08 together at $0.084141.
    private func feesUnderHalfACent() async throws -> (rig: Production, terms: WithdrawReviewedTerms) {
        let tokens: [PublicKey: UInt64] = [.jeffy: 500 * token, .second: 2_000 * token]
        let rig = try await Production(dollars: 6_000, tokens: [(.jeffy, 500 * token), (.second, 2_000 * token)])
        rig.creditSales(dollars: 6_000, tokens: tokens)
        let terms = try rig.terms(8_420_000)
        let conversions = terms.plan.legs.filter(\.conversion)
        try #require(conversions.map { $0.soldQuarks - $0.deliveredQuarks } == [52_228, 31_913])
        return (rig, terms)
    }

    /// B7 compares no fee, so two fees whose sum shows more than reviewed stop nothing: each sale sells
    /// the reviewed quantity, and the send stays the one approved. The sold figures round the exact
    /// curve value (`curve_gross`) at the pool's price then. The first sale is the whole 500-token
    /// balance: 5,223,257 and 3,191,481 at 100 tokens more, 5,223,716 and 3,191,761 at 200. The send is the approved $8.42 less the reviewed fees of
    /// 52,228 + 31,913 = 84,141, which is 8,335,859.
    @Test("Pools that rise sell the reviewed quantities, whatever the fees sum to", arguments: [100, 200] as [UInt64], [false, true])
    func submit_feesTogetherShowMore_sellsReviewedQuantities(tokensAdded: UInt64, atDispatch: Bool) async throws {
        let (rig, terms) = try await feesUnderHalfACent()
        func move() async { await rig.moveReserve(of: [.jeffy, .second], to: supply + tokensAdded * token) }
        if !atDispatch { await move() }
        let transport = ChangingTransport(base: rig.transport, beforeSell: { if atDispatch, $0 == 1 { await move() } })
        let coordinator = Production.coordinator(over: transport, store: rig.store)

        await coordinator.submit(terms: terms, address: WithdrawFunds.destination)

        let sold: [Decimal] = tokensAdded == 100 ? [5_223_257, 3_191_481] : [5_223_716, 3_191_761]
        #expect(rig.calls.sellValues == sold.map { $0 / 1_000_000 })
        #expect(rig.calls.withdrawals.map(\.quarks) == [8_335_859])
    }

    /// The first sale is signed at a $0.052233 fee, above the reviewed $0.052228. B7 compares no fee
    /// sum, so the second sale is signed whatever it comes to, at its own price (3,191,481 at 100 tokens
    /// more, 3,191,761 at 200, from `curve_gross`), and the send is the approved 8,335,859.
    @Test("A second sale is signed after a first that cost more in fees, even when the first's answer was lost",
          arguments: [100, 200] as [UInt64], [false, true])
    func submit_secondSale_countsSignedFee(tokensAdded: UInt64, losesAnswer: Bool) async throws {
        let (rig, terms) = try await feesUnderHalfACent()
        rig.calls.onSaleSigned = { if losesAnswer, rig.calls.sells.count == 1 { throw URLError(.timedOut) } }
        let transport = ChangingTransport(base: rig.transport, beforeSell: { sale in
            if sale == 1 {
                await rig.moveReserve(of: [.jeffy], to: supply + 100 * token)
            } else {
                await rig.moveReserve(of: [.second], to: supply + tokensAdded * token)
            }
        })
        let coordinator = Production.coordinator(over: transport, store: rig.store)

        await coordinator.submit(terms: terms, address: WithdrawFunds.destination)

        #expect(transport.sellCalls == 2)
        let second: Decimal = tokensAdded == 100 ? 3_191_481 : 3_191_761
        #expect(rig.calls.sellValues == [Decimal(5_223_257) / 1_000_000, second / 1_000_000])
        #expect(rig.calls.withdrawals.map(\.quarks) == [8_335_859])
    }

    /// B7 compares no fee against the review, so a kept sale is funded again at either fee while the fee
    /// stays within what the sale sold (`createdSale_withoutSignedFee_holds` covers the ones that don't).
    @Test("A kept sale is funded again at any signed fee the sale could have paid",
          arguments: [52_236, 52_228] as [UInt64])
    func createdSale_countsHighestPossibleFee(signedFee: UInt64) async throws {
        let (rig, terms) = try await feesUnderHalfACent()
        let swapID = try await rig.keepCreatedSale(terms, signedFee: .quarks(signedFee))
        // The second sale's fee is $0.032768 before the retry, which would sign the first at $0.052228.
        await rig.moveReserve(of: [.second], to: supply + 200 * token)

        await rig.submit(terms)

        #expect(rig.calls.funded.map(\.swapID) == [swapID])
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.calls.sells.isEmpty)
        #expect(rig.calls.withdrawals.isEmpty)
        let kept = try #require(rig.reloadedStore().attempt)
        #expect(kept.sells.first?.ids.swap == swapID)
        #expect(kept.authorization.signedFeeQuarks == [PublicKey.jeffy.base58: signedFee])
    }

    @Test("A kept sale whose signed fee is missing or impossible holds at 4.2 with its ids and is never funded",
          arguments: [nil, .max, 5_222_874] as [UInt64?])
    func createdSale_withoutSignedFee_holds(signedFee: UInt64?) async throws {
        let (rig, terms) = try await feesUnderHalfACent()
        let swapID = try await rig.keepCreatedSale(terms, signedFee: signedFee.map { .quarks($0) } ?? .missing)
        let before = try #require(rig.store.attempt)
        try #require(before.authorization.sells.first?.soldQuarks ?? .max < 5_222_874)

        await rig.submit(terms)

        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.calls.funded.isEmpty)
        #expect(rig.calls.sells.isEmpty)
        #expect(rig.calls.withdrawals.isEmpty)
        let kept = try #require(rig.reloadedStore().attempt)
        #expect(kept.sells.first?.ids.swap == swapID)
        #expect(kept.sells.first?.mayLand == true)
        #expect(kept.authorization.signedFeeQuarks == before.authorization.signedFeeQuarks)
    }

    /// How a retry of a sale loses its own answer.
    enum LostRetry: CaseIterable, Sendable {
        case timedOut, alreadyExists

        var error: any Error {
            switch self {
            case .timedOut: URLError(.timedOut)
            case .alreadyExists: ErrorSwap.fundingIntent(.staleState([], kinds: [.intentAlreadyExists]))
            }
        }
    }

    /// The first call signs the first sale at $0.052236, 170 tokens above the review, and the retry
    /// signs it at $0.052228.
    @Test("A retry at a lower fee never replaces the higher one a lost call may have been signed at",
          arguments: LostRetry.allCases, [170, 0] as [UInt64])
    func createdSale_retriedLower_keepsHighestFee(lost: LostRetry, tokensAdded: UInt64) async throws {
        let (rig, terms) = try await feesUnderHalfACent()
        let firstFee: UInt64 = tokensAdded == 0 ? 52_228 : 52_236
        await rig.moveReserve(of: [.jeffy], to: supply + tokensAdded * token)
        rig.calls.onSaleSigned = {
            for swapID in Array(rig.calls.states.keys) { rig.calls.states[swapID] = .created }
            throw URLError(.timedOut)
        }

        await rig.submit(terms)

        #expect(rig.coordinator.state == .stillProcessing)
        let kept = try #require(rig.reloadedStore().attempt)
        try #require(kept.authorization.signedFeeQuarks == [PublicKey.jeffy.base58: firstFee])
        let swapIDs = try kept.sells.map { try #require($0.ids.swap) }
        rig.calls.pending = try kept.sells.map { sell in
            .makeTest(
                state: .created, swapId: try #require(sell.ids.swap), from: try PublicKey(base58: sell.source), to: .usdf,
                quarks: sell.quarks, fundingSource: .submitIntent(id: try #require(sell.ids.fundingIntent)), kind: .reserve
            )
        }
        for swapID in swapIDs { rig.calls.states[swapID] = .created }

        // Relaunch with the pool back where it was reviewed. The second pool rises once the first
        // sale is done.
        await rig.moveReserve(of: [.jeffy], to: supply)
        var feesAtRetry: [[String: UInt64]] = []
        rig.calls.onSaleSigned = {
            feesAtRetry.append(try #require(rig.reloadedStore().attempt).authorization.signedFeeQuarks)
            if rig.calls.funded.count == 1 { throw lost.error }
        }
        let store = rig.reloadedStore()
        let transport = ChangingTransport(base: rig.relaunched(), beforeFund: { call in
            if call == 2 { await rig.moveReserve(of: [.second], to: supply + 200 * token) }
        })
        let coordinator = Production.coordinator(over: transport, store: store)

        await coordinator.submit(terms: terms, address: WithdrawFunds.destination)

        #expect(transport.fundCalls == 2)
        #expect(feesAtRetry.first == [PublicKey.jeffy.base58: firstFee])
        // B7 compares no fee sum, so the second kept sale is funded after the first at either fee.
        #expect(rig.calls.funded.map(\.swapID) == swapIDs)
        #expect(rig.calls.sells.count == 1)
        #expect(rig.calls.withdrawals.isEmpty)
        #expect(coordinator.state == .failed(.partiallyConverted))
        #expect(rig.reloadedStore().attempt?.authorization.signedFeeQuarks[PublicKey.jeffy.base58] == firstFee)
    }

    @Test("A sale the server failed leaves its signed fee with its own attempt")
    func failedSale_feeIsNotCarriedOver() async throws {
        let (rig, terms) = try await feesUnderHalfACent()
        let swapID = try await rig.keepCreatedSale(terms, signedFee: .quarks(52_236))
        rig.calls.states[swapID] = .failed
        rig.calls.pending = []
        await rig.moveReserve(of: [.second], to: supply + 200 * token)

        await rig.submit(terms)

        #expect(rig.calls.funded.isEmpty)
        #expect(rig.calls.sells.count == 2)
        #expect(!rig.calls.sellTerms.map(\.swapID).contains(swapID))
        #expect(rig.calls.withdrawals.map(\.quarks) == [8_335_859])
    }

    enum Moment: CaseIterable, Sendable {
        case prepare, firstSale, secondSale, send

        /// The sales already made by then.
        var sales: Int {
            switch self {
            case .prepare, .firstSale: 0
            case .secondSale: 1
            case .send: 2
            }
        }
    }

    struct ProofAge: Sendable {
        var rate: TimeInterval = 0
        var reserve: TimeInterval = 0
    }

    @Test("A rate or reserve proof over ten minutes old is not signed with, at any step", arguments: Moment.allCases, [
        ProofAge(rate: 570), ProofAge(reserve: 570), ProofAge(rate: 660), ProofAge(reserve: 660),
    ])
    func submit_proofAged_stopsPastTenMinutes(moment: Moment, age: ProofAge) async throws {
        let rig = try await Production(dollars: 0, tokens: [(.jeffy, 500 * token), (.second, 2_000 * token)])
        let terms = try rig.terms()
        rig.creditSales(dollars: 0, tokens: [.jeffy: 500 * token, .second: 2_000 * token])
        func ageProofs() async { await rig.ageProofs(rate: age.rate, reserve: age.reserve, of: [.jeffy, .second]) }
        let transport = ChangingTransport(
            base: rig.transport,
            beforeSell: { sale in
                if (moment == .firstSale && sale == 1) || (moment == .secondSale && sale == 2) { await ageProofs() }
            },
            beforeSend: { if moment == .send { await ageProofs() } }
        )
        if moment == .prepare { await ageProofs() }
        let coordinator = Production.coordinator(over: transport, store: rig.store)

        await coordinator.submit(terms: terms, address: WithdrawFunds.destination)

        // The send moves Dollars alone, so it is signed with the rate and no reserve.
        if age.rate < 600, age.reserve < 600 || moment == .send {
            #expect(rig.calls.sells.count == 2)
            // B1: the two sales deliver 5,170,571 and 4,729,428 (the `withdraw-two-sales` figures), so the
            // send is their sum, 9,899,999.
            #expect(rig.calls.withdrawals.map(\.quarks) == [9_899_999])
        } else {
            #expect(rig.calls.sells.count == moment.sales)
            #expect(rig.calls.withdrawals.isEmpty)
            #expect(coordinator.state == .failed(moment.sales == 0 ? .rateUnavailable : .partiallyConverted))
        }
    }

    /// $10.00 in a currency that doesn't show two decimals, and what the review of it reads.
    struct Precision: Sendable {
        let currency: CurrencyCode
        let fx: Double
        let amountMicros: Int64
        let digits: Int
        let sold: String
        let fee: String
    }

    /// The review sizes the sale at $6.00 and the fee at $0.06, which read ¥900 and ¥9, or 1.842 and
    /// 0.018 in KWD. 500 tokens more make the sale worth 6,002,632 micros and 600 more 6,003,159
    /// (`curve_gross` of 5,744,241,888,695 quarks, rounded), which is one more of the currency's own
    /// unit in each. B7 never asks about a rise, so both sell the reviewed quantity at the price then
    /// and send the approved $9.94.
    @Test("A sale that shows one more of the currency's own smallest unit still sells the reviewed quantity", arguments: [
        Precision(currency: .jpy, fx: 150, amountMicros: 1_500_000_000, digits: 0, sold: "900", fee: "9"),
        Precision(currency: .kwd, fx: 0.307, amountMicros: 3_070_000, digits: 3, sold: "1.842", fee: "0.018"),
    ], [false, true])
    func submit_showsOneUnitHigher_sellsReviewedQuantity(shown: Precision, atDispatch: Bool) async throws {
        #expect(shown.currency.maximumFractionDigits == shown.digits)
        #expect(CurrencyCode.allCurrencies(in: .current).contains { $0.currency == shown.currency })
        for tokensAdded in [500, 600] as [UInt64] {
            let rig = try await Production(
                dollars: 4_000_000, tokens: [(.jeffy, 2_000 * token)], display: (shown.currency, shown.fx)
            )
            rig.creditSales(dollars: 4_000_000, tokens: [.jeffy: 2_000 * token])
            let review = WithdrawReviewModel(
                amountMicros: shown.amountMicros,
                address: WithdrawFunds.destination,
                funds: try #require(WithdrawEntryFunds.current(session: rig.container.session, ratesController: rig.container.ratesController)),
                onSubmit: { _, _ in }
            )
            func figure(_ text: String) -> Substring? { text.split { !$0.isNumber && $0 != "." }.last }
            let row = try #require(review.breakdownRows.last).amount
            #expect(figure(row) == shown.sold[...])
            #expect(figure(review.conversionFeesText) == shown.fee[...])

            let terms = try rig.terms(shown.amountMicros)
            func move() async { await rig.moveReserve(of: [.jeffy], to: supply + tokensAdded * token) }
            if !atDispatch { await move() }
            let coordinator = Production.coordinator(
                over: ChangingTransport(base: rig.transport, beforeSell: { _ in if atDispatch { await move() } }),
                store: rig.store
            )

            await coordinator.submit(terms: terms, address: WithdrawFunds.destination)

            let fx = Rate(exchangeRate: shown.fx, currency: shown.currency).fx
            let sold: Decimal = tokensAdded == 500 ? 6_002_632 : 6_003_159
            #expect(rig.calls.sells.map(\.quarks) == [5_744_241_888_695])
            #expect(rig.calls.sellValues == [sold * fx / 1_000_000])
            #expect(rig.calls.withdrawals.map(\.quarks) == [9_940_000])
        }
    }

    /// `price-smallest-quantity-delivers-a-surplus`: on a 20,000,000-token supply one token quark is
    /// worth more than a USDF quark, so the smallest sale worth $6.00 is worth $6.000016 and delivers
    /// $5.940016 after the fee. $6.00 is taken, the send is $9.94, and the 16 quarks stay in Dollars.
    @Test("The surplus of the smallest sale stays in Dollars, and the approved send and payout don't change")
    func submit_smallestSaleDeliversSurplus_staysInDollars() async throws {
        let held: UInt64 = 10_000_000
        let rig = try await Production(dollars: 4_000_000, tokens: [(.jeffy, held)], supplyQuarks: 20_000_000 * token)
        rig.creditSales(dollars: 4_000_000, tokens: [.jeffy: held])
        let terms = try rig.terms()
        let leg = try #require(terms.plan.legs.last)
        #expect(leg.tokenQuarks == 144_259)
        #expect(leg.deliveredQuarks == 5_940_016)

        await rig.submit(terms)

        #expect(rig.calls.sells.map(\.quarks) == [144_259])
        #expect(rig.calls.sellValues == [Decimal(6_000_016) / 1_000_000])
        #expect(rig.calls.withdrawals.map(\.quarks) == [9_940_000])
        #expect(rig.calls.withdrawals.map(\.feeQuarks) == [250_000])
        // The fake never debits the send, so the balance still holds the $9.94 it moves and the 16 over.
        let balanceLeft: UInt64 = 9_940_000 + 16
        #expect(rig.container.session.balance(for: .usdf)?.quarks == balanceLeft)
        #expect(rig.container.session.balance(for: .jeffy)?.quarks == held - 144_259)
        guard case .succeeded(let receipt) = rig.coordinator.state else {
            Issue.record("Expected success, got \(rig.coordinator.state)")
            return
        }
        #expect(receipt.usdcMicros == 9_690_000)
    }

    // MARK: Sweep

    enum Wallet: CaseIterable, Sendable {
        /// $4.00 of Dollars and 2,000 Jeffy.
        case oneCurrencyAndDollars
        /// No Dollars, 500 Jeffy and 2,000 Mock.
        case twoCurrencies
    }

    /// What a swipe on a review from before the reserve moved did.
    private struct Refusals: Equatable {
        var sent = 0
        /// The sales' net fell more than 1% under the review's, and nothing was sold.
        var netFellPastOnePercent = 0
        /// The transport's answer differs from the cause worked out from the curve.
        var unexplained = 0
    }

    @Test("Every cent from $8.00 to $10.99 sends on the reviewed reserve, and each refusal after it moves has a known cause",
          arguments: Wallet.allCases)
    func sweep_productionPath(wallet: Wallet) async throws {
        let tokens: [(PublicKey, UInt64)] = wallet == .oneCurrencyAndDollars
            ? [(.jeffy, 2_000 * token)]
            : [(.jeffy, 500 * token), (.second, 2_000 * token)]
        let rig = try await Production(dollars: wallet == .oneCurrencyAndDollars ? 4_000_000 : 0, tokens: tokens)
        let reviews = try (Int64(800)..<1_100).map { try rig.terms($0 * 10_000) }

        let dollars: UInt64 = wallet == .oneCurrencyAndDollars ? 4_000_000 : 0

        /// B7 stops a swipe when the net it would deliver is more than 1% under the review's: what the
        /// sales pay now, added to the Dollars held, up to the approved send, less the flat fee, in
        /// integers. The prices come from `WithdrawSource`, which the pricing vectors cover.
        func swipe(at supplyQuarks: UInt64) async throws -> Refusals {
            await rig.moveReserve(of: tokens.map(\.0), to: supplyQuarks)
            let funds = try await rig.transport.refreshedFunds()
            var result = Refusals()
            for terms in reviews {
                let conversions = terms.plan.legs.filter(\.conversion)
                let delivered = try conversions.reduce(UInt64(0)) { total, leg in
                    let source = WithdrawSource(
                        id: leg.source, tokenQuarks: leg.heldTokenQuarks, supplyQuarks: supplyQuarks, sellFeeBps: leg.sellFeeBps
                    )
                    return total + (try #require(source.price(selling: leg.tokenQuarks))).deliveredQuarks
                }
                let netNow = min(terms.sendQuarks, dollars + delivered) - terms.feeQuarks
                let fellPastOnePercent = netNow * 100 < 99 * terms.netQuarks
                do {
                    let authorization = try await rig.transport.prepare(terms, funds: funds)
                    let signed = authorization.sells.map(\.quarks) == conversions.map(\.tokenQuarks)
                        && authorization.amountQuarks == terms.sendQuarks
                    if signed, !fellPastOnePercent { result.sent += 1 } else { result.unexplained += 1 }
                } catch WithdrawTransportError.feeChanged {
                    if fellPastOnePercent { result.netFellPastOnePercent += 1 } else { result.unexplained += 1 }
                }
            }
            return result
        }

        // A price step is 100 tokens, and a 100-token fall moves a sale about 0.01%, so a rise or a small
        // fall is sent for every cent: B7 stops only a net more than 1% under the review's.
        #expect(try await swipe(at: supply) == Refusals(sent: 300))
        #expect(try await swipe(at: supply + 2_000) == Refusals(sent: 300))
        #expect(try await swipe(at: supply - 2_000) == Refusals(sent: 300))
        #expect(try await swipe(at: supply - 100 * token) == Refusals(sent: 300))
        #expect(try await swipe(at: supply + 100 * token) == Refusals(sent: 300))
        #expect(try await swipe(at: supply + 1_000 * token) == Refusals(sent: 300))
        #expect(try await swipe(at: supply + 10_000 * token) == Refusals(sent: 300))
        // A fall of 30,000 tokens takes 2.6% off a 500-token sale, which is past 1% for every cent.
        #expect(try await swipe(at: supply - 30_000 * token) == Refusals(netFellPastOnePercent: 300))
        // Around the 1% edge the transport and the curve agree on which cents go.
        let edge = try await swipe(at: supply - 12_000 * token)
        #expect(edge.unexplained == 0)
        #expect(edge.sent + edge.netFellPastOnePercent == 300)
    }

    @Test("Every sale the sweep authorizes is signed at its reviewed tokens and value")
    func sweep_signsReviewedQuantities() async throws {
        let rig = try await Production(dollars: 4_000_000, tokens: [(.jeffy, 2_000 * token)])
        for cents in Int64(800)..<1_100 {
            let terms = try rig.terms(cents * 10_000)
            let leg = try #require(terms.plan.legs.last)
            let authorization = try await rig.transport.prepare(terms, funds: try await rig.transport.refreshedFunds())
            let sale = try #require(authorization.sells.first)
            try await rig.transport.sell(sale, under: authorization, swapID: .generate(), fundingIntentID: .generate()!)

            #expect(rig.calls.sells.last?.quarks == leg.tokenQuarks)
            #expect(rig.calls.sellValues.last == Decimal(leg.soldMicros) / 1_000_000)
            // $4.00 of Dollars and the sale cover the send.
            #expect(4_000_000 + leg.deliveredQuarks >= terms.sendQuarks)
        }
        #expect(rig.calls.sells.count == 300)
    }

    // MARK: Rounding

    /// An entered CAD amount at the server's rate, and what it must sign and show.
    struct Entered: Sendable {
        let amountMicros: Int64
        let fx: Double
        let gross: UInt64
        let fee: UInt64
        let net: UInt64
        let receive: String
        /// What the receipt shows when a sale of 200,000 covers the shortfall: the 1% pool fee is 2,000,
        /// so the send and the net are each 2,000 under the figures above.
        let convertedReceive: String
    }

    @Test("The amount signed, the review, a refreshed quote and the receipt agree on one rounding", arguments: [
        Entered(amountMicros: 1_000_000, fx: 1.40, gross: 714_286, fee: 250_000, net: 464_286, receive: "$0.46", convertedReceive: "$0.46"),
        Entered(amountMicros: 1_890_000, fx: 1.40, gross: 1_350_000, fee: 250_000, net: 1_100_000, receive: "$1.10", convertedReceive: "$1.10"),
        Entered(amountMicros: 1_010_000, fx: 1.28, gross: 789_063, fee: 250_000, net: 539_063, receive: "$0.54", convertedReceive: "$0.54"),
        Entered(amountMicros: 1_000_000, fx: 1.01, gross: 990_099, fee: 250_000, net: 740_099, receive: "$0.74", convertedReceive: "$0.74"),
        Entered(amountMicros: 107_650_000, fx: 1.3737, gross: 78_365_000, fee: 500_000, net: 77_865_000, receive: "$77.87", convertedReceive: "$77.86"),
    ], [false, true])
    func cadAmounts_agreeEverywhere(entered: Entered, converts: Bool) async throws {
        // Short by $0.20 when converting, so a sale of Jeffy covers the rest and the quote refreshes. The
        // sale is sized to sell 200,000 USDF quarks and delivers floor(200,000 × 0.99) = 198,000, so the
        // 1% pool fee of 2,000 comes out of the amount entered: the send and the net are 2,000 lower.
        let conversionFee: UInt64 = converts ? 2_000 : 0
        let send = entered.gross - conversionFee
        let net = entered.net - conversionFee
        let dollars = converts ? entered.gross - 200_000 : 200_000_000
        let rig = try await Production(
            dollars: dollars, tokens: converts ? [(.jeffy, 2_000 * token)] : [], feeQuarks: entered.fee, display: (.cad, entered.fx)
        )
        rig.calls.onSellFinalized = {
            let sale = try #require(rig.store.attempt?.authorization.sells.first)
            try rig.hold([.usdf: dollars + sale.netQuarks, .jeffy: 2_000 * token - sale.quarks])
        }
        var submitted: WithdrawReviewedTerms?
        let review = WithdrawReviewModel(
            amountMicros: entered.amountMicros,
            address: WithdrawFunds.destination,
            funds: try #require(WithdrawEntryFunds.current(session: rig.container.session, ratesController: rig.container.ratesController)),
            onSubmit: { terms, _ in submitted = terms }
        )
        #expect(review.displayedEstimateMicros == Int64(net))
        #expect(review.receiveText.contains(converts ? entered.convertedReceive : entered.receive))

        // A quote at the same terms compares the same figure, so nothing needs accepting.
        #expect(review.isRefreshable == converts)
        await review.refresh { try await rig.transport.refreshedFunds() }
        #expect(review.pill == (converts ? .updated : nil))
        #expect(!review.requiresAccept)
        #expect(review.displayedEstimateMicros == Int64(net))

        try await review.commitSwipe(arm: review.swipeArm)
        let terms = try #require(submitted)
        #expect(terms.amountQuarks == entered.gross)
        #expect(terms.sendQuarks == send)
        #expect(terms.netQuarks == net)
        await rig.submit(terms)

        #expect(rig.calls.sells.count == (converts ? 1 : 0))
        #expect(rig.calls.withdrawals.map(\.quarks) == [send])
        #expect(rig.calls.withdrawals.map(\.feeQuarks) == [entered.fee])
        guard case .succeeded(let receipt) = rig.coordinator.state else {
            Issue.record("Expected success, got \(rig.coordinator.state)")
            return
        }
        #expect(receipt.usdcMicros == Int64(net))
        #expect(review.receiveText == WithdrawReviewModel.usdcText(receipt.usdcMicros))
    }

    @Test("A sale worth less than a cent at signing is refused, though it would round up to one")
    func signedSale_belowOneCent_quoteChanged() throws {
        let pin = VerifiedState.fresh(bonded: true, supplyFromBonding: supply)
        func sign(soldQuarks: UInt64) throws -> UInt64 {
            let source = PublicKey.jeffy.base58
            let tokens = WithdrawSource.worth(source, Int64(soldQuarks)).tokenQuarks
            let price = try #require(WithdrawSource.held(source, tokens).price(selling: tokens))
            try #require(price.soldQuarks == soldQuarks)
            let sale = WithdrawAuthorization.Sell(
                source: source, soldQuarks: soldQuarks, quarks: tokens, netQuarks: price.deliveredQuarks, sellFeeBps: 100
            )
            let authorization = WithdrawAuthorization(
                currency: CurrencyCode.usd.rawValue, fx: pin.rate.fx.description, sells: [sale],
                amountMicros: 10_000_000, amountQuarks: 10_000_000, feeQuarks: 250_000
            )
            let market = WithdrawAuthorization.Market(
                pins: [WithdrawEntryFunds.dollarsID: .fresh(bonded: false), source: pin],
                sellFeeBps: [source: 100],
                holdings: [source: 10 * token]
            )
            return try authorization.signedSale(sale, market: market, flatFeeQuarks: 250_000).amount.onChainAmount.quarks
        }

        #expect(try sign(soldQuarks: 10_000) > 0)
        #expect(throws: WithdrawTransportError.quoteChanged) { try sign(soldQuarks: 9_999) }
    }

    enum MetadataChange: CaseIterable, Sendable {
        case none, poolFee, poolFeeDown, vmAuthority, launchpad

        var allowsSale: Bool { self == .none || self == .poolFeeDown }
    }

    @Test("A second source whose fee rose or whose metadata is missing stops the withdrawal before the first sale", arguments: MetadataChange.allCases)
    func submit_secondSourceMetadata_sellsNothing(change: MetadataChange) async throws {
        let rig = try await Production(dollars: 0, tokens: [(.jeffy, 500 * token), (.second, 2_000 * token)])
        let terms = try rig.terms(8_410_000)
        #expect(terms.plan.legs.filter(\.conversion).count == 2)
        let last = try PublicKey(base58: try #require(terms.plan.legs.filter(\.conversion).last).source)
        rig.calls.metadata[last] = try await rig.container.session.fetchMintMetadata(mint: last).changed(change)

        await rig.submit(terms)

        if change.allowsSale {
            #expect(!rig.calls.sells.isEmpty)
        } else {
            #expect(rig.calls.sells.isEmpty)
            #expect(rig.coordinator.state == .failed(change == .poolFee ? .feeChanged : .balanceChanged))
            #expect(rig.store.attempt == nil)
        }
        #expect(rig.calls.withdrawals.isEmpty)
    }

    // MARK: Created swaps

    @Test("Funding a created swap sends its exact amount plus fee")
    func fund_covered_fundsAmountPlusFee() async throws {
        let rig = try await Production(dollars: 10_000_000)
        let swapID = SwapId.generate()
        let fundingIntentID = PublicKey.generate()!
        rig.calls.pending = [.makeTest(
            state: .created, swapId: swapID, from: .usdf, to: .usdc, quarks: 9_750_000, feeQuarks: 250_000,
            fundingSource: .submitIntent(id: fundingIntentID), kind: .stablecoin(destinationOwner: WithdrawFunds.destination)
        )]

        let pending = try await rig.transport.pendingSwaps()
        #expect(pending == [PendingWithdrawSwap(
            swapID: swapID, state: .created, fundingIntentID: fundingIntentID, fromMint: .usdf, toMint: .usdc,
            destinationOwner: WithdrawFunds.destination, amountQuarks: 9_750_000, feeQuarks: 250_000
        )])
        let authorization = try await rig.prepared()
        try await rig.transport.fund(try #require(pending.first), sell: nil, under: authorization, fundingIntentID: fundingIntentID)

        #expect(rig.calls.funded.map(\.quarks) == [10_000_000])
        #expect(rig.calls.funded.map(\.fundingIntentID) == [fundingIntentID])
    }

    @Test("A pending list with an entry the app can't read throws pendingUnreadable, and any other failure passes through")
    func pendingSwaps_unreadableEntry_throwsPendingUnreadable() async throws {
        let rig = try await Production(dollars: 10_000_000)

        rig.calls.pendingError = ErrorGetSwap.failedToParse
        await #expect(throws: WithdrawTransportError.pendingUnreadable) {
            try await rig.transport.pendingSwaps()
        }

        rig.calls.pendingError = ErrorGetSwap.denied
        await #expect(throws: ErrorGetSwap.denied) {
            try await rig.transport.pendingSwaps()
        }
    }

    @Test("A created swap is not funded from a short balance or on a stale rate")
    func fund_shortOrStale_refused() async throws {
        let rig = try await Production(dollars: 20_000_000)
        let authorization = try await rig.prepared()
        try rig.hold([.usdf: 9_999_999])
        let pending = PendingWithdrawSwap(
            swapID: .generate(), state: .created, fundingIntentID: .generate()!, fromMint: .usdf, toMint: .usdc,
            destinationOwner: WithdrawFunds.destination, amountQuarks: 9_750_000, feeQuarks: 250_000
        )
        await #expect(throws: WithdrawTransportError.quoteChanged) {
            try await rig.transport.fund(pending, sell: nil, under: authorization, fundingIntentID: .generate()!)
        }

        try rig.hold([.usdf: 20_000_000])
        let pins = rig.container.ratesController.verifiedProtoService
        await pins.clear()
        await pins.saveRates([.staleRate()])
        await #expect(throws: WithdrawTransportError.rateUnavailable) {
            try await rig.transport.fund(pending, sell: nil, under: authorization, fundingIntentID: .generate()!)
        }
        #expect(rig.calls.funded.isEmpty)
    }

    enum Drift: CaseIterable, Sendable {
        case none, higherSupply, poolFeeDown
        case missingReserve, lowerSupply, oneMoreQuark, showsMore, poolFee, poolFeeOnePoint, withdrawalFee, noFlags, noMetadata, tokens
        case rateTooOld, reserveTooOld

        /// The highest conversion fee the sale may have been signed at once it is funded again, or nil
        /// when it can't be. The earlier call's $0.06 still counts after the pool's fee fell. B7 compares
        /// no fee against the review, so a pool that rose 1,000 tokens funds it too, signed at
        /// sold − floor(gross × 0.99) of `curve_gross` there for the 5,744,241,888,695 tokens: 6,005,265 − 5,945,212 = 60,053.
        /// A pool 2,000 quarks lower prices the sale at 5,999,999.9999996 (`curve_gross`): it still rounds to the
        /// 6,000,000 sold, but floor(gross × 0.99) falls to 5,939,999, so the fee it is funded at is 60,001.
        var signedFee: UInt64? {
            switch self {
            case .none, .poolFeeDown: 60_000
            case .higherSupply: 60_005
            case .showsMore: 60_053
            case .oneMoreQuark: 60_001
            case .missingReserve, .lowerSupply, .poolFee, .poolFeeOnePoint, .withdrawalFee,
                 .noFlags, .noMetadata, .tokens, .rateTooOld, .reserveTooOld: nil
            }
        }
    }

    @Test("A sale left in created is funded only while a new sale would still be signed, and holds at 4.2 otherwise", arguments: Drift.allCases)
    func createdSale_drifted_isNotFunded(drift: Drift) async throws {
        let rig = try await Production(dollars: 4_000_000, tokens: [(.jeffy, 2_000 * token)])
        let terms = try rig.terms()
        let swapID = try await rig.keepCreatedSale(terms)
        let pins = rig.container.ratesController.verifiedProtoService
        switch drift {
        case .none:
            break
        case .higherSupply:
            await rig.moveReserve(of: [.jeffy], to: supply + 100 * token)
        case .showsMore:
            await rig.moveReserve(of: [.jeffy], to: supply + 1_000 * token)
        case .poolFeeDown:
            try await rig.charge(99, for: .jeffy)
        case .poolFeeOnePoint:
            await rig.moveReserve(of: [.jeffy], to: supply + 200 * token)
            try await rig.charge(101, for: .jeffy)
        case .rateTooOld:
            await rig.ageProofs(rate: 660, of: [.jeffy])
        case .reserveTooOld:
            await rig.ageProofs(reserve: 660, of: [.jeffy])
        case .missingReserve:
            await pins.clear()
            await pins.saveRates([.freshRate()])
        case .lowerSupply:
            await rig.moveReserve(of: [.jeffy], to: supply / 2)
        case .oneMoreQuark:
            await rig.moveReserve(of: [.jeffy], to: supply - 2_000)
        case .noFlags:
            rig.calls.flagsError = URLError(.timedOut)
        case .noMetadata:
            rig.calls.metadataError = URLError(.timedOut)
        case .tokens:
            try rig.hold([.jeffy: try #require(terms.plan.legs.last).tokenQuarks - 1])
        case .poolFee:
            try await rig.charge(200, for: .jeffy)
        case .withdrawalFee:
            rig.calls.serverFlags = .fixture(withdrawalFeeAmount: TokenAmount(quarks: 500_000, mint: .usdf))
        }
        var keptFees: [[String: UInt64]] = []
        rig.calls.onSaleSigned = { keptFees.append(try #require(rig.store.attempt).authorization.signedFeeQuarks) }

        await rig.submit(terms)

        #expect(rig.calls.sells.isEmpty)
        #expect(rig.calls.withdrawals.isEmpty)
        if let signedFee = drift.signedFee {
            // The balances never show the credit, and the sale still isn't made twice.
            #expect(rig.calls.funded.map(\.swapID) == [swapID])
            #expect(rig.calls.funded.map(\.quarks) == [5_744_241_888_695])
            let pools: [Drift: UInt64] = [.higherSupply: supply + 100 * token, .showsMore: supply + 1_000 * token, .oneMoreQuark: supply - 2_000]
            #expect(rig.calls.funded.map(\.verifiedState.supplyFromBonding) == [pools[drift] ?? supply])
            #expect(keptFees == [[PublicKey.jeffy.base58: signedFee]])
            #expect(rig.coordinator.state == .failed(.partiallyConverted))
        } else {
            #expect(rig.calls.funded.isEmpty)
            #expect(rig.coordinator.state == .stillProcessing)
            #expect(rig.store.attempt?.sells.first?.ids.swap == swapID)
        }
    }

    // MARK: One unit of rounding

    /// A sale sized to sell 4,345,833 USDF quarks, which is CA$5.2149996 at 1.2 and shows CA$5.21.
    /// Rounded to micros first it would show CA$5.22. The fewest token quarks selling that much on the
    /// reviewed supply are 4,160,296,846,287 (`smallest_quantity` in gen_withdraw_v2.py with a 0 fee),
    /// worth 4,345,833.0000005. Both refreshed supplies still round to 4,345,833, at 4,345,833.137
    /// and 4,345,833.412, and the second is worth CA$5.2150001 priced again from the exact curve.
    private enum HalfCent {
        static let tokens: UInt64 = 4_160_296_846_287
        static let refreshedSupplies: [UInt64] = [500_000_300_000_000, 500_000_900_000_000]
        static let refreshedValue = Decimal(string: "5.2149996")!
        /// What the review needs, in token quarks, on each supply: the fewest that sell 4,345,833.
        static func tokens(at supplyQuarks: UInt64) -> UInt64 {
            switch supplyQuarks {
            case refreshedSupplies[0]: 4_160_296_714_682
            case refreshedSupplies[1]: 4_160_296_451_472
            default: tokens
            }
        }
        /// The 4,345,833 the sale sells.
        static let soldQuarks: UInt64 = 4_345_833
        /// CA$10.00 at 1.2, in USDF quarks.
        static let amountQuarks: UInt64 = 8_333_333
        /// The send: the amount less the sale's fee, 4,345,833 - floor(4,345,833 x 0.99) = 43,459.
        static let sendQuarks: UInt64 = 8_289_874

        static func price(at supplyQuarks: UInt64) throws -> WithdrawSalePrice {
            try #require(WithdrawSource(id: PublicKey.jeffy.base58, tokenQuarks: tokens, supplyQuarks: supplyQuarks, sellFeeBps: 100).price(selling: tokens))
        }

        /// Holds the Dollars that leave CA$10.00 needing the whole balance, or `extraDollars` more.
        @MainActor
        static func rig(at supplyQuarks: UInt64 = supply, extraDollars: UInt64 = 0) async throws -> Production {
            try await Production(
                dollars: amountQuarks - soldQuarks + extraDollars,
                tokens: [(.jeffy, tokens(at: supplyQuarks))], supplyQuarks: supplyQuarks, display: (.cad, 1.2)
            )
        }
    }

    private func review(_ rig: Production, amountMicros: Int64 = 10_000_000) throws -> WithdrawReviewModel {
        WithdrawReviewModel(
            amountMicros: amountMicros,
            address: WithdrawFunds.destination,
            funds: try #require(WithdrawEntryFunds.current(session: rig.container.session, ratesController: rig.container.ratesController)),
            onSubmit: { _, _ in }
        )
    }

    @Test("Review shows CA$5.21 for a sale just under half a cent more, whole or in part", arguments: [supply] + HalfCent.refreshedSupplies)
    func review_justUnderHalfACent_roundsOnce(supplyQuarks: UInt64) async throws {
        let price = try HalfCent.price(at: supplyQuarks)
        #expect(price.soldQuarks == HalfCent.soldQuarks)

        let whole = try review(try await HalfCent.rig(at: supplyQuarks))
        #expect(whole.displayPlan?.legs.last?.tokenQuarks == HalfCent.tokens(at: supplyQuarks))
        #expect(whole.breakdownRows.last?.amount == "CA$5.21")
        #expect(whole.conversionFeesText == "CA$0.05")

        let part = try review(try await HalfCent.rig(at: supplyQuarks, extraDollars: 2))
        #expect(part.displayPlan?.legs.last?.partial == true)
        #expect(part.breakdownRows.last?.amount == "CA$5.21")
        #expect(part.breakdownRows.last?.partialDetail == "CA$5.21 of CA$5.21")
    }

    /// 20,833 USDF quarks are CA$0.0249996. The sale sells 2,083,300 (`smallest_quantity` gives
    /// 1,994,165,881,285 token quarks, worth 2,083,300.0000004), and 2,083,300 - floor(2,083,300 x 0.99) = 20,833.
    @Test("The conversion fees round once from their sum")
    func review_feesJustUnderHalfACent_roundOnce() async throws {
        let rig = try await Production(
            dollars: HalfCent.amountQuarks - 2_083_300, tokens: [(.jeffy, 2_000 * token)], display: (.cad, 1.2)
        )
        let model = try review(rig)
        #expect(model.displayPlan?.conversionFeeQuarks == 20_833)
        #expect(model.conversionFeesText == "CA$0.02")
    }

    @Test("A sale left in created is funded at exactly the value checked against the review", arguments: HalfCent.refreshedSupplies)
    func createdSale_justUnderHalfACent_fundsCheckedAmount(supplyQuarks: UInt64) async throws {
        let rig = try await HalfCent.rig()
        let terms = try rig.terms()
        let swapID = try await rig.keepCreatedSale(terms)
        let kept = try #require(rig.store.attempt)
        #expect(kept.authorization.sells.map(\.soldQuarks) == [HalfCent.soldQuarks])
        let fundingIntentID = try #require(kept.sells.first?.ids.fundingIntent)
        await rig.moveReserve(of: [.jeffy], to: supplyQuarks)
        var after: WithdrawAuthorization?
        rig.calls.onSaleSigned = { after = rig.store.attempt?.authorization }

        await rig.submit(terms)

        let funding = try #require(rig.calls.funded.first)
        #expect(rig.calls.funded.count == 1)
        #expect(rig.calls.sells.isEmpty)
        let rate = Rate(exchangeRate: 1.2, currency: .cad)
        #expect(funding.amount == ExchangedFiat(
            onChainAmount: TokenAmount(quarks: HalfCent.tokens, mint: .jeffy),
            nativeAmount: FiatAmount(value: HalfCent.refreshedValue, currency: .cad),
            currencyRate: rate
        ))
        #expect(funding.swapID == swapID)
        #expect(funding.fundingIntentID == fundingIntentID)
        #expect(funding.from == .jeffy)
        #expect(funding.to == .usdf)
        let session = rig.container.session
        let vmAuthority = try #require(session.balance(for: .jeffy)?.vmAuthority)
        #expect(funding.sourceVault == session.owner.use(mint: .jeffy, timeAuthority: vmAuthority).vaultPublicKey)
        #expect(funding.verifiedState.supplyFromBonding == supplyQuarks)
        #expect(funding.verifiedState.rate == rate)

        // The review stays the approval, and the fee kept is the highest either call was signed at.
        let signed = try #require(after)
        #expect(signed.sells == kept.authorization.sells)
        let fees = [try HalfCent.price(at: supply).feeQuarks, try HalfCent.price(at: supplyQuarks).feeQuarks]
        #expect(signed.signedFeeQuarks[PublicKey.jeffy.base58] == fees.max())

        if supplyQuarks == HalfCent.refreshedSupplies.last {
            let repriced = ExchangedFiat.compute(
                onChainAmount: funding.amount.onChainAmount, rate: rate, supplyQuarks: supplyQuarks
            )
            #expect(repriced.nativeAmount.value >= Decimal(string: "5.215")!)
        }
    }

    @Test("A new sale is signed at the same checked value, under the ids kept for it", arguments: HalfCent.refreshedSupplies)
    func newSale_justUnderHalfACent_signsCheckedAmount(supplyQuarks: UInt64) async throws {
        let rig = try await HalfCent.rig()
        let dollars = try #require(rig.container.session.balance(for: .usdf)?.quarks)
        rig.creditSales(dollars: dollars, tokens: [.jeffy: HalfCent.tokens])
        let terms = try rig.terms()
        var ids: WithdrawSubmissionStore.KeptIDs?
        rig.calls.onSaleSigned = { ids = rig.store.attempt?.sells.first?.ids }
        await rig.moveReserve(of: [.jeffy], to: supplyQuarks)

        await rig.submit(terms)

        #expect(rig.calls.sells.map(\.quarks) == [HalfCent.tokens])
        #expect(rig.calls.sellValues == [HalfCent.refreshedValue])
        let kept = try #require(ids)
        #expect(rig.calls.sellTerms.map(\.swapID) == [kept.swap])
        #expect(rig.calls.sellTerms.map(\.fundingIntentID) == [kept.fundingIntent])
        #expect(rig.calls.funded.isEmpty)
        #expect(rig.calls.withdrawals.map(\.quarks) == [HalfCent.sendQuarks])
    }

    /// 7,142,857 USDF quarks are CA$9.9999998 at 1.4, so pricing them again loses the CA$10.00.
    @Test("A Dollars send left in created is funded at the amount entered")
    func createdSend_cad_fundsEnteredAmount() async throws {
        let rig = try await Production(dollars: 20_000_000, display: (.cad, 1.4))
        let authorization = try await rig.prepared()
        let fundingIntentID = PublicKey.generate()!
        let pending = PendingWithdrawSwap(
            swapID: .generate(), state: .created, fundingIntentID: fundingIntentID, fromMint: .usdf, toMint: .usdc,
            destinationOwner: WithdrawFunds.destination, amountQuarks: 6_892_857, feeQuarks: 250_000
        )

        try await rig.transport.fund(pending, sell: nil, under: authorization, fundingIntentID: fundingIntentID)

        let funding = try #require(rig.calls.funded.first)
        #expect(rig.calls.funded.count == 1)
        #expect(funding.amount == ExchangedFiat(
            onChainAmount: TokenAmount(quarks: 7_142_857, mint: .usdf),
            nativeAmount: FiatAmount(value: 10, currency: .cad),
            currencyRate: Rate(exchangeRate: 1.4, currency: .cad)
        ))
        #expect(funding.swapID == pending.swapID)
        #expect(funding.fundingIntentID == fundingIntentID)
        #expect(funding.from == .usdf)
        #expect(funding.to == .usdc)
        #expect(funding.sourceVault == rig.container.session.owner.vaultPublicKey)
    }

    /// Proofs age by the wall clock, so one signed 600 seconds ago is already past the limit when it
    /// is checked. 595 leaves the test five seconds to run.
    @Test("A sale left in created is funded on proofs up to ten minutes old", arguments: [595, 600, 601] as [TimeInterval], [false, true])
    func createdSale_proofAtTenMinutes(age: TimeInterval, agesRate: Bool) async throws {
        #expect(WithdrawAuthorization.maxProofAge == 600)
        let rig = try await Production(dollars: 4_000_000, tokens: [(.jeffy, 2_000 * token)])
        let terms = try rig.terms()
        let swapID = try await rig.keepCreatedSale(terms)
        await rig.ageProofs(rate: agesRate ? age : 0, reserve: agesRate ? 0 : age, of: [.jeffy])

        await rig.submit(terms)

        #expect(rig.calls.funded.map(\.swapID) == (age < 600 ? [swapID] : []))
        #expect(rig.calls.sells.isEmpty)
    }

    @Test("The session funds nothing when the amount and its proof disagree, or the proof is unusable")
    func fundCreatedWithdrawal_unusableProof_refused() async throws {
        let rig = try await Production(dollars: 4_000_000, tokens: [(.jeffy, 2_000 * token)])
        let recorder = FundingRecorder()
        func fund(_ amount: ExchangedFiat, _ proof: VerifiedState) async throws {
            try await rig.container.session.fundCreatedWithdrawal(
                swapId: .generate(), fundingIntentID: .generate()!, amount: amount, to: .usdf, verifiedState: proof, through: recorder
            )
        }
        func amount(quarks: UInt64 = token, fx: Double = 1.2) -> ExchangedFiat {
            ExchangedFiat(
                onChainAmount: TokenAmount(quarks: quarks, mint: .jeffy),
                nativeAmount: FiatAmount(value: 1, currency: .cad),
                currencyRate: Rate(exchangeRate: fx, currency: .cad)
            )
        }
        func proof(bonded: Bool = true) -> VerifiedState {
            .fresh(bonded: bonded, currencyCode: "CAD", exchangeRate: 1.2, supplyFromBonding: supply)
        }

        await #expect(throws: Session.Error.invalidAmount) { try await fund(amount(fx: 1.3), proof()) }
        await #expect(throws: Session.Error.invalidAmount) { try await fund(amount(quarks: 0), proof()) }
        await #expect(throws: Session.Error.missingSupply) { try await fund(amount(), proof(bonded: false)) }
        let stale = VerifiedState(rateProto: .staleRate(currencyCode: "CAD", rate: 1.2), reserveProto: .freshReserve(supplyFromBonding: supply))
        await #expect(throws: Session.Error.verifiedStateStale) { try await fund(amount(), stale) }
        #expect(recorder.fundings.isEmpty)

        try await fund(amount(), proof())
        #expect(recorder.fundings.map(\.amount) == [amount()])
    }

    /// 780 seconds is the limit every other payment keeps, so these ages still pass it.
    @Test("The session signs nothing for a withdrawal on a proof past ten minutes old", arguments: [601, 700] as [TimeInterval])
    func withdrawalCalls_proofPastTenMinutes_refused(age: TimeInterval) async throws {
        let rig = try await Production(dollars: 4_000_000, tokens: [(.jeffy, 2_000 * token)])
        let session = rig.container.session
        let recorder = FundingRecorder()
        let old = VerifiedState(
            rateProto: .freshRate(currencyCode: "USD", rate: 1, age: age),
            reserveProto: .freshReserve(supplyFromBonding: supply, age: age)
        )
        #expect(!old.isStale)
        let sale = ExchangedFiat.compute(onChainAmount: TokenAmount(quarks: token, mint: .jeffy), rate: old.rate, supplyQuarks: supply)
        let send = ExchangedFiat(nativeAmount: FiatAmount(value: 2, currency: .usd), rate: old.rate)

        await #expect(throws: Session.Error.verifiedStateStale) {
            try await session.sell(
                amount: sale, verifiedState: old, in: .jeffy, capsToBalance: false, maxProofAge: WithdrawAuthorization.maxProofAge
            )
        }
        await #expect(throws: Session.Error.verifiedStateStale) {
            try await session.fundCreatedWithdrawal(
                swapId: .generate(), fundingIntentID: .generate()!, amount: sale, to: .usdf, verifiedState: old, through: recorder
            )
        }
        await #expect(throws: Session.Error.verifiedStateStale) {
            try await session.withdrawAsUSDC(
                amount: send, verifiedState: old, destinationOwner: WithdrawFunds.destination, fee: TokenAmount(quarks: 250_000, mint: .usdf),
                swapId: .generate(), fundingIntentID: .generate()!
            )
        }
        #expect(recorder.fundings.isEmpty)
    }

    @Test("A sale carries the withdrawal's own proof limit past the session's reads")
    func sale_carriesTenMinuteLimit() async throws {
        let rig = try await Production(dollars: 4_000_000, tokens: [(.jeffy, 2_000 * token)])
        await rig.submit(try rig.terms())
        #expect(!rig.calls.sells.isEmpty)
        #expect(rig.calls.saleProofLimits == rig.calls.sells.map { _ in 600 })
    }

    // MARK: Logout

    enum SigningCall: CaseIterable, Sendable {
        case sell, send, fund
    }

    @Test("Logging out while a call reads what it signs with stops it before any money moves", arguments: SigningCall.allCases)
    func logoutDuringRead_callsNothing(call: SigningCall) async throws {
        let isMixed = call != .send
        let rig = try await Production(dollars: isMixed ? 4_000_050 : 20_000_000, tokens: isMixed ? [(.jeffy, 2_000 * token)] : [])
        let authorization = try await rig.prepared()
        let id = SwapId.generate()
        let fundingID = try #require(PublicKey.generate())
        var reads = 0
        rig.calls.onRead = {
            reads += 1
            rig.container.session.prepareForLogout()
        }

        let error = await #expect(throws: (any Error).self) {
            switch call {
            case .sell:
                try await rig.transport.sell(
                    try #require(authorization.sells.first), under: authorization, swapID: id, fundingIntentID: fundingID
                )
            case .send:
                try await rig.transport.send(authorization, destination: WithdrawFunds.destination, swapID: id, fundingIntentID: fundingID)
            case .fund:
                let sale = try #require(authorization.sells.first)
                let created = PendingWithdrawSwap(
                    swapID: id, state: .created, fundingIntentID: fundingID, fromMint: .jeffy, toMint: .usdf,
                    destinationOwner: nil, amountQuarks: sale.quarks, feeQuarks: 0
                )
                try await rig.transport.fund(created, sell: sale, under: authorization, fundingIntentID: fundingID)
            }
        }
        // Logout clears a sale's proofs too, so a sale can fail on a missing rate first.
        if call == .send { #expect(error as? WithdrawTransportError == .signedOut) }
        #expect(reads > 0)
        #expect(rig.calls.sells.isEmpty)
        #expect(rig.calls.withdrawals.isEmpty)
        #expect(rig.calls.funded.isEmpty)
    }

    @Test("The transport hands the session the gate the record answers, for a sale, a send and a created swap", arguments: SigningCall.allCases)
    func recordGate_reachesTheSession(call: SigningCall) async throws {
        let isMixed = call != .send
        let rig = try await Production(dollars: isMixed ? 4_000_050 : 20_000_000, tokens: isMixed ? [(.jeffy, 2_000 * token)] : [])
        let authorization = try await rig.prepared()
        let id = SwapId.generate()
        let fundingID = try #require(PublicKey.generate())

        await #expect(throws: ErrorSwap.self) {
            switch call {
            case .sell:
                try await rig.transport.sell(
                    try #require(authorization.sells.first), under: authorization, swapID: id, fundingIntentID: fundingID,
                    willSign: { _, _ in }, mayFund: { false }
                )
            case .send:
                try await rig.transport.send(
                    authorization, destination: WithdrawFunds.destination, swapID: id, fundingIntentID: fundingID, mayFund: { false }
                )
            case .fund:
                let sale = try #require(authorization.sells.first)
                let created = PendingWithdrawSwap(
                    swapID: id, state: .created, fundingIntentID: fundingID, fromMint: .jeffy, toMint: .usdf,
                    destinationOwner: nil, amountQuarks: sale.quarks, feeQuarks: 0
                )
                try await rig.transport.fund(
                    created, sell: sale, under: authorization, fundingIntentID: fundingID, willSign: { _, _ in }, mayFund: { false }
                )
            }
        }
        #expect(rig.calls.funded.allSatisfy { !$0.mayFund() })
    }

    @Test("A send that answers after logout leaves the balance and feed refresh alone", arguments: [false, true])
    func sendAnswersAfterLogout_refreshesNothing(logsOut: Bool) async throws {
        let rig = try await Production(dollars: 20_000_000)
        let authorization = try await rig.prepared()
        rig.calls.onSend = { if logsOut { rig.container.session.prepareForLogout() } }

        try await rig.transport.send(
            authorization, destination: WithdrawFunds.destination, swapID: .generate(), fundingIntentID: try #require(PublicKey.generate())
        )

        #expect(rig.calls.withdrawals.count == 1)
        #expect(rig.calls.postTransactionUpdates == (logsOut ? 0 : 1))
    }

    @Test("The session signs no sale or funding for a withdrawal once logged out")
    func sessionCalls_afterLogout_signNothing() async throws {
        let rig = try await Production(dollars: 4_000_000, tokens: [(.jeffy, 2_000 * token)])
        let session = rig.container.session
        let recorder = FundingRecorder()
        let state = VerifiedState(
            rateProto: .freshRate(currencyCode: "USD", rate: 1),
            reserveProto: .freshReserve(supplyFromBonding: supply)
        )
        let sale = ExchangedFiat.compute(onChainAmount: TokenAmount(quarks: token, mint: .jeffy), rate: state.rate, supplyQuarks: supply)
        session.prepareForLogout()

        await #expect(throws: WithdrawTransportError.signedOut) {
            try await session.sell(
                amount: sale, verifiedState: state, in: .jeffy, capsToBalance: false, maxProofAge: WithdrawAuthorization.maxProofAge
            )
        }
        await #expect(throws: WithdrawTransportError.signedOut) {
            try await session.fundCreatedWithdrawal(
                swapId: .generate(), fundingIntentID: .generate()!, amount: sale, to: .usdf, verifiedState: state, through: recorder
            )
        }
        #expect(recorder.fundings.isEmpty)
    }

    @Test("A funding handed to the client asks whether the account is still signed in")
    func sessionFunding_mayFund_endsAtLogout() async throws {
        let rig = try await Production(dollars: 4_000_000, tokens: [(.jeffy, 2_000 * token)])
        let session = rig.container.session
        let recorder = FundingRecorder()
        let state = VerifiedState(
            rateProto: .freshRate(currencyCode: "USD", rate: 1),
            reserveProto: .freshReserve(supplyFromBonding: supply)
        )
        let sale = ExchangedFiat.compute(onChainAmount: TokenAmount(quarks: token, mint: .jeffy), rate: state.rate, supplyQuarks: supply)

        try await session.fundCreatedWithdrawal(
            swapId: .generate(), fundingIntentID: .generate()!, amount: sale, to: .usdf, verifiedState: state, through: recorder
        )

        let mayFund = try #require(recorder.fundings.first).mayFund
        #expect(mayFund())
        session.prepareForLogout()
        #expect(!mayFund())
    }

    @Test("A withdrawal's own gate is asked while signed in, and not once signed out")
    func sessionFunding_ownGate_isAddedToSignIn() async throws {
        let rig = try await Production(dollars: 4_000_000, tokens: [(.jeffy, 2_000 * token)])
        let session = rig.container.session
        let recorder = FundingRecorder()
        let state = VerifiedState(
            rateProto: .freshRate(currencyCode: "USD", rate: 1),
            reserveProto: .freshReserve(supplyFromBonding: supply)
        )
        let sale = ExchangedFiat.compute(onChainAmount: TokenAmount(quarks: token, mint: .jeffy), rate: state.rate, supplyQuarks: supply)
        let gate = OSAllocatedUnfairLock(initialState: (allows: true, asked: 0))

        try await session.fundCreatedWithdrawal(
            swapId: .generate(), fundingIntentID: .generate()!, amount: sale, to: .usdf, verifiedState: state,
            mayFund: { gate.withLock { $0.asked += 1; return $0.allows } }, through: recorder
        )

        let mayFund = try #require(recorder.fundings.first).mayFund
        #expect(mayFund())
        gate.withLock { $0.allows = false }
        #expect(!mayFund())
        gate.withLock { $0.allows = true }
        session.prepareForLogout()
        #expect(!mayFund())
        #expect(gate.withLock { $0.asked } == 2, "Asking records that the funding may be signed, so a signed-out account never asks")
    }

    /// Forced logout, switching accounts and deleting the account all go through the same `logout()`.
    @Test("Logging out through the authenticator stops the session's withdrawal")
    func authenticatorLogout_stopsWithdrawal() async throws {
        let rig = try await Production(dollars: 20_000_000)
        let session = rig.container.session
        let terms = try rig.terms()
        let running = session.withdrawal
        #expect(session.withdrawal === running)
        let before = running.state

        let priorEmail = CoinbaseOrderEmail.unverifiedEmail
        defer { CoinbaseOrderEmail.unverifiedEmail = priorEmail }
        SessionAuthenticator(container: .mock, loggedIn: rig.container).logout()

        #expect(session.isLoggedOut)
        for coordinator in [running, session.withdrawal] {
            await coordinator.submit(terms: terms, address: WithdrawFunds.destination)
            #expect(coordinator.state == before)
            #expect(coordinator.processing == nil)
        }
    }

    // MARK: Client errors

    @Test("Client errors that may hide a landed swap are unknown, and refusals keep their route", arguments: [
        (ErrorSwap.grpcStatus(RPCError(code: .unavailable, message: "")), WithdrawCallFailure.unknown),
        (ErrorSwap.unknown, .unknown),
        (ErrorSwap.fundingIntent(.grpcStatus(RPCError(code: .deadlineExceeded, message: ""))), .unknown),
        (ErrorSwap.fundingIntent(.unknown), .unknown),
        (URLError(.timedOut), .unknown),
        (CancellationError(), .unknown),
        (ErrorSwap.denied([], kinds: [], messages: []), .refused(nil)),
        (ErrorSwap.denied([], kinds: [.insufficientSellFee], messages: []), .refused(.feeExceedsAmount(onlyDone: false))),
        (ErrorSwap.invalidSwap(reasons: []), .refused(nil)),
        (ErrorSwap.fundingIntent(.denied([], messages: [])), .refused(nil)),
        (Session.Error.verifiedStateStale, .refused(.rateUnavailable)),
        (Session.Error.insufficientBalance, .refused(.balanceChanged)),
        (WithdrawTransportError.quoteChanged, .refused(.balanceChanged)),
    ] as [(any Error, WithdrawCallFailure)])
    func callFailure_classifies(error: any Error, expected: WithdrawCallFailure) {
        #expect(WithdrawCallFailure(error) == expected)
    }
}

/// B7 against the real transport: what a price that moved before any sale asks, and what it never asks.
@MainActor
@Suite("Withdraw v2 asks for fresh terms")
struct WithdrawV2AskTests {

    /// How far the Jeffy reserve moves, in whole tokens (a fall lowers what a sale delivers), and whether
    /// the swipe then asks for fresh terms.
    /// Only a net that fell more than 1% under the lower of the estimate shown and the net approved asks;
    /// a price that rose never does.
    @Test("A swipe asks for fresh terms only when the net fell past 1%, and sells nothing when it does",
          arguments: [
              (-1, false), (-200, false), (-10_000, false), (-18_500, false), (-19_000, true), (-20_000, true), (-40_000, true),
              (10_000, false), (40_000, false),
          ] as [(Int64, Bool)])
    func priceMoved_beforeAnySale(shift: Int64, asks: Bool) async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        let terms = try rig.terms()
        let reviewed = try #require(terms.plan.legs.last?.tokenQuarks)
        await rig.moveReserve(of: [.jeffy], to: UInt64(Int64(supply) + shift * Int64(token)))
        rig.calls.onSellFinalized = {
            let sale = try #require(rig.store.attempt?.authorization.sells.first)
            try rig.hold([.usdf: 4_000_050 + sale.netQuarks, .jeffy: 2_000 * token - sale.quarks])
        }

        await rig.submit(terms)

        if asks {
            #expect(rig.coordinator.state == .failed(.feeChanged))
            #expect(rig.calls.sells.isEmpty)
            #expect(rig.calls.withdrawals.isEmpty)
        } else {
            guard case .succeeded = rig.coordinator.state else {
                Issue.record("Expected success, got \(rig.coordinator.state)")
                return
            }
            // The approved quantity is sold whatever it is worth now.
            #expect(rig.calls.sells.map(\.quarks) == [reviewed])
        }
    }
}

/// A sale counts for the figure it was priced at when it was signed (`expected_delivered`), not for the
/// one the review showed, in B7's tolerance, the balance wait's target and the credit-lag ledger.
@MainActor
@Suite("Withdraw v2 signed sales", .serialized)
struct WithdrawV2SignedSaleTests {

    /// What selling `quarks` of `mint` delivers when the pool's supply is `supplyTokens` whole tokens.
    private func delivered(_ quarks: UInt64, of mint: PublicKey, atSupply supplyTokens: UInt64, feeBps: Int64) throws -> UInt64 {
        let source = WithdrawSource(id: mint.base58, tokenQuarks: quarks, supplyQuarks: supplyTokens * token, sellFeeBps: feeBps)
        return try #require(source.price(selling: quarks)?.deliveredQuarks)
    }

    /// The supply, in whole tokens, whose price delivers `target` (to the token, so a hair above or below).
    private func supplyTokens(delivering target: UInt64, selling quarks: UInt64, of mint: PublicKey, feeBps: Int64) throws -> UInt64 {
        var low: UInt64 = 1_000, high: UInt64 = 400_000
        while low < high {
            let middle = (low + high) / 2
            if try delivered(quarks, of: mint, atSupply: middle, feeBps: feeBps) >= target { high = middle } else { low = middle + 1 }
        }
        return low
    }

    private struct Move {
        let mint: PublicKey
        let supplyTokens: UInt64
        let delivered: UInt64
    }

    /// The supply at which `leg` delivers `percent`/1000 of its reviewed figure.
    private func move(_ mint: PublicKey, _ leg: WithdrawPricedPlan.Leg, to permille: UInt64) throws -> Move {
        let target = leg.deliveredQuarks * permille / 1_000
        let tokens = try supplyTokens(delivering: target, selling: leg.tokenQuarks, of: mint, feeBps: leg.sellFeeBps)
        return Move(mint: mint, supplyTokens: tokens, delivered: try delivered(leg.tokenQuarks, of: mint, atSupply: tokens, feeBps: leg.sellFeeBps))
    }

    /// Credits what each sale made so far actually delivers, the way the chain pays it: the moved figure
    /// where its pool moved, else the review's.
    private func credit(_ rig: Production, dollars: UInt64, tokens: [PublicKey: UInt64], legs: [WithdrawPricedPlan.Leg], moves: [Move]) {
        rig.calls.onSellFinalized = {
            var balances = tokens
            balances[.usdf] = dollars
            for leg in legs.prefix(rig.calls.sells.count) {
                let mint = try PublicKey(base58: leg.source)
                balances[.usdf]! += moves.first { $0.mint == mint }?.delivered ?? leg.deliveredQuarks
                balances[mint]! -= leg.tokenQuarks
            }
            try rig.hold(balances)
        }
    }

    private func jeffyAndSecond() async throws -> (rig: Production, terms: WithdrawReviewedTerms, legs: [WithdrawPricedPlan.Leg], tokens: [PublicKey: UInt64]) {
        let tokens: [PublicKey: UInt64] = [.jeffy: 500 * token, .second: 2_000 * token]
        let rig = try await Production(dollars: 6_000, tokens: [(.jeffy, 500 * token), (.second, 2_000 * token)])
        let terms = try rig.terms(8_420_000)
        let legs = terms.plan.legs.filter(\.conversion)
        try #require(legs.map(\.source) == [PublicKey.jeffy.base58, PublicKey.second.base58])
        return (rig, terms, legs, tokens)
    }

    private func run(
        _ rig: Production, _ terms: WithdrawReviewedTerms, moving moves: [Move], tokens: [PublicKey: UInt64], legs: [WithdrawPricedPlan.Leg]
    ) async {
        credit(rig, dollars: 6_000, tokens: tokens, legs: legs, moves: moves)
        // Each pool moves just before its own sale is signed.
        let transport = ChangingTransport(base: rig.transport, beforeSell: { sale in
            if let move = moves.first(where: { $0.mint.base58 == legs[sale - 1].source }) {
                await rig.moveReserve(of: [move.mint], to: move.supplyTokens * token)
            }
        })
        await Production.coordinator(over: transport, store: rig.store).submit(terms: terms, address: WithdrawFunds.destination)
    }

    /// $8.42, reviewed to net $8.085859 at 1% of $0.080859. The first sale is signed 1.2% below its
    /// review ($0.062 less) and the second 1% below ($0.032 less): each is inside the tolerance on its
    /// own, together they are $0.094 and past it. The second sale is refused, since the first counts
    /// for what it was signed at.
    @Test("Two sales that each fall under 1% and together fall past it stop the second")
    func twoSmallFalls_stopTheSecond() async throws {
        let (rig, terms, legs, tokens) = try await jeffyAndSecond()
        let net = terms.sendQuarks - terms.feeQuarks
        let first = try move(.jeffy, legs[0], to: 988)
        let second = try move(.second, legs[1], to: 990)
        let firstFall = legs[0].deliveredQuarks - first.delivered
        let secondFall = legs[1].deliveredQuarks - second.delivered
        try #require(firstFall < net / 100 && secondFall < net / 100 && firstFall + secondFall > net / 100 + net / 1_000)

        await run(rig, terms, moving: [first, second], tokens: tokens, legs: legs)

        #expect(rig.calls.sells.map(\.mint) == [.jeffy])
        #expect(rig.calls.withdrawals.isEmpty)
    }

    /// The same second fall with the first sale at its review price is inside the tolerance: both sell.
    @Test("The same second fall after a first sale at its review price sells both")
    func secondFallAlone_sellsBoth() async throws {
        let (rig, terms, legs, tokens) = try await jeffyAndSecond()
        let second = try move(.second, legs[1], to: 990)

        await run(rig, terms, moving: [second], tokens: tokens, legs: legs)

        #expect(rig.calls.sells.map(\.mint) == [.jeffy, .second])
        #expect(rig.calls.withdrawals.count == 1)
    }

    /// A first sale signed 1.3% above its review offsets a second that falls 3.2%, which alone is past 1%
    /// of the approved net (`tolerance-finished-sale-gain-offsets-the-next`): both sell.
    @Test("A gain on the first sale offsets a fall on the second")
    func firstGain_offsetsTheSecondFall() async throws {
        let (rig, terms, legs, tokens) = try await jeffyAndSecond()
        let net = terms.sendQuarks - terms.feeQuarks
        let first = try move(.jeffy, legs[0], to: 1_013)
        let second = try move(.second, legs[1], to: 968)
        let gain = first.delivered - legs[0].deliveredQuarks
        let fall = legs[1].deliveredQuarks - second.delivered
        try #require(fall > net / 100 + net / 1_000 && fall - gain < net / 100 - net / 1_000)

        await run(rig, terms, moving: [first, second], tokens: tokens, legs: legs)

        #expect(rig.calls.sells.map(\.mint) == [.jeffy, .second])
        #expect(rig.calls.withdrawals.count == 1)
    }

    /// $4 of Dollars and a Jeffy sale that is credited 1.2% under its review, exactly what it was signed to
    /// deliver. The sale is proven and the send is what the wallet holds, not a hold on a credit that
    /// the review's figure said would be larger.
    @Test("A sale credited what it was signed to deliver is proven, not held")
    func creditedAsSigned_isProven() async throws {
        let tokens: [PublicKey: UInt64] = [.jeffy: 700 * token]
        let rig = try await Production(dollars: 4_000_000, tokens: [(.jeffy, 700 * token)])
        let terms = try rig.terms(10_000_000)
        let legs = terms.plan.legs.filter(\.conversion)
        try #require(legs.count == 1)
        let fall = try move(.jeffy, legs[0], to: 988)
        try #require(fall.delivered < legs[0].deliveredQuarks)
        rig.calls.onSellFinalized = { try rig.hold([.usdf: 4_000_000 + fall.delivered, .jeffy: 700 * token - legs[0].tokenQuarks]) }
        let transport = ChangingTransport(base: rig.transport, beforeSell: { _ in
            await rig.moveReserve(of: [.jeffy], to: fall.supplyTokens * token)
        })

        await Production.coordinator(over: transport, store: rig.store).submit(terms: terms, address: WithdrawFunds.destination)

        #expect(rig.calls.withdrawals.map(\.quarks) == [4_000_000 + fall.delivered])
        let sales = rig.store.sales()
        #expect(sales.map(\.expectedDelivered) == [fall.delivered])
        #expect(sales.map(\.isProven) == [true])
    }

    /// A call signed twice (the sale, then its funding) keeps the lower figure, the side B7 reads safely.
    @Test("A sale signed twice keeps the lower delivered figure")
    func signedTwice_keepsTheLower() async throws {
        let rig = try await Production(dollars: nil, tokens: [(.jeffy, 700 * token)])
        var authorization = try await rig.prepared(6_000_000)
        let sell = try #require(authorization.sells.first)
        #expect(authorization.expectedDelivered(of: sell) == sell.netQuarks)
        authorization.keepSignedDelivered([sell.source: 5_900_000])
        authorization.keepSignedDelivered([sell.source: 5_950_000])
        #expect(authorization.expectedDelivered(of: sell) == 5_900_000)
        authorization.keepSignedDelivered([sell.source: 5_800_000])
        #expect(authorization.expectedDelivered(of: sell) == 5_800_000)
    }

    /// A record written before signed figures were kept has no such key and reads the review's figure.
    @Test("A stored authorization with no signed figures reads the review's")
    func storedWithoutKey_readsReviewed() async throws {
        let rig = try await Production(dollars: nil, tokens: [(.jeffy, 700 * token)])
        let authorization = try await rig.prepared(6_000_000)
        var json = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(authorization)) as? [String: Any])
        json.removeValue(forKey: "signedDeliveredQuarks")
        let decoded = try JSONDecoder().decode(WithdrawAuthorization.self, from: JSONSerialization.data(withJSONObject: json))
        let sell = try #require(decoded.sells.first)
        #expect(decoded.signedDeliveredQuarks == nil)
        #expect(decoded.expectedDelivered(of: sell) == sell.netQuarks)
    }
}

private extension StoredMintMetadata {
    func changed(_ change: WithdrawV2TransportTests.MetadataChange) -> StoredMintMetadata {
        changed(change, sellFeeBps: change == .poolFee ? 200 : change == .poolFeeDown ? 99 : sellFeeBps)
    }

    func changed(_ change: WithdrawV2TransportTests.MetadataChange = .none, sellFeeBps: Int?) -> StoredMintMetadata {
        StoredMintMetadata(
            mint: mint, name: name, symbol: symbol, decimals: decimals, bio: bio, imageURL: imageURL,
            vmAddress: vmAddress,
            vmAuthority: change == .vmAuthority ? nil : vmAuthority,
            lockDuration: lockDuration,
            currencyConfig: currencyConfig,
            liquidityPool: change == .launchpad ? nil : liquidityPool,
            seed: seed, authority: authority, mintVault: mintVault, coreMintVault: coreMintVault, coreMintFees: coreMintFees,
            supplyFromBonding: supplyFromBonding,
            sellFeeBps: sellFeeBps,
            updatedAt: updatedAt
        )
    }
}
