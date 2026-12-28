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
    /// What `everyPendingSwap()` throws instead of answering an empty list.
    var pendingError: Error?
    var states: [SwapId: SwapState] = [:]
    /// Runs as a sell's wait answers, to store the balances it delivered.
    var onSellFinalized: (() throws -> Void)?
    /// Runs once a sale or its funding reached the server. Throwing loses the call's answer.
    var onSaleSigned: (() throws -> Void)?
    /// Whether each sell let the session lower it to the balance.
    var sellCaps: [Bool] = []
    /// The native value signed with each sell.
    var sellValues: [Decimal] = []
    /// The ids each sell was made under.
    var sellTerms: [(swapID: SwapId, fundingIntentID: PublicKey)] = []
    /// The proof limit each sell was made with.
    var saleProofLimits: [TimeInterval?] = []
    /// What a balance fetch answers, when it isn't what the session stored.
    var holdings: [PublicKey: UInt64]?
    /// The flags the server answers, when they aren't what the session stored.
    var serverFlags: UserFlags?
    /// Makes every live flags read fail.
    var flagsError: Error?
    /// Changes the rows an account read answers before they are parsed.
    var changeRows: ((inout [Ocp_Account_V1_TokenAccountInfo]) -> Void)?
    /// Changes the terms a read of a swap answers.
    var changeTerms: ((inout SwapTerms) -> Void)?
    /// The calls that sell, send or prove a sale, in order.
    private(set) var log: [String] = []
    /// Runs as each live metadata or flags read answers, before the money call those reads are for.
    var onRead: (() -> Void)?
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
        return Dictionary(accounts.map { ($0.mint, $0.quarks) }, uniquingKeysWith: { $1 })
    }

    func refreshMintMetadata(mint: PublicKey) async throws -> StoredMintMetadata {
        defer { onRead?() }
        return try await session.fetchMintMetadata(mint: mint)
    }

    /// Stores what it answers, as the session does.
    func refreshUserFlags() async throws -> UserFlags {
        defer { onRead?() }
        if let flagsError { throw flagsError }
        guard let flags = serverFlags ?? session.userFlags else { throw URLError(.timedOut) }
        session.userFlags = flags
        return flags
    }

    func sell(amount: ExchangedFiat, verifiedState: VerifiedState, in mint: PublicKey, swapId: SwapId, fundingIntentID: PublicKey, capsToBalance: Bool, maxProofAge: TimeInterval?, mayFund: (@Sendable () -> Bool)?) async throws -> SwapId {
        log.append("sell")
        recorded[swapId] = .init(
            swapID: swapId, from: mint, to: .usdf, quarks: amount.onChainAmount.quarks, fundingSource: .submitIntent(id: fundingIntentID)
        )
        sells.append((mint, amount.onChainAmount.quarks))
        sellCaps.append(capsToBalance)
        sellValues.append(amount.nativeAmount.value)
        sellTerms.append((swapId, fundingIntentID))
        saleProofLimits.append(maxProofAge)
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
        return swapId
    }

    /// Throws what the client throws when `mayFund` refuses a created swap's funding.
    private func sign(_ mayFund: (@Sendable () -> Bool)?) throws {
        guard mayFund?() ?? true else { throw ErrorSwap.fundingIntent(.grpcError(CancellationError())) }
    }

    func everyPendingSwap() async throws -> [SwapMetadata] {
        if let pendingError { throw pendingError }
        return []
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
        if sellIDs.contains(swapId) {
            try onSellFinalized?()
        }
        states[swapId] = .finalized
        return answer(swapId, .finalized)
    }

    func updatePostTransaction() {}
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

/// Runs `beforeSell` and `beforeSend` after the ids are kept and before signing.
private final class ChangingTransport: WithdrawTransport {
    private let base: SessionWithdrawTransport
    private let beforeSell: (Int) async throws -> Void
    private let beforeSend: () async throws -> Void
    private(set) var sellCalls = 0
    private(set) var sendCalls = 0

    init(
        base: SessionWithdrawTransport,
        beforeSell: @escaping (Int) async throws -> Void,
        beforeSend: @escaping () async throws -> Void = {}
    ) {
        self.base = base
        self.beforeSell = beforeSell
        self.beforeSend = beforeSend
    }

    func send(_ authorization: WithdrawAuthorization, destination: PublicKey, swapID: SwapId, fundingIntentID: PublicKey, mayFund: @escaping @Sendable () -> Bool) async throws {
        sendCalls += 1
        try await beforeSend()
        try await base.send(authorization, destination: destination, swapID: swapID, fundingIntentID: fundingIntentID, mayFund: mayFund)
    }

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
        case duplicate, otherOwner, otherAuthority, otherAddress
        case unknownBalance, chainBalance, unlocked

        fileprivate func change(_ rows: inout [Ocp_Account_V1_TokenAccountInfo], of mint: PublicKey) {
            guard let index = rows.firstIndex(where: { $0.mint == mint.solanaAccountID }) else { return }
            let other = PublicKey.generate()!.solanaAccountID
            switch self {
            case .duplicate:
                var copy = rows[index]
                copy.address = other
                rows.append(copy)
            case .otherOwner: rows[index].owner = other
            case .otherAuthority: rows[index].authority = other
            case .otherAddress: rows[index].address = other
            case .unknownBalance: rows[index].balanceSource = .unknown
            case .chainBalance: rows[index].balanceSource = .blockchain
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

    @Test("A held currency the withdrawal doesn't sell stops it when the server can't say what it holds", arguments: [
        (nil, true),
        (.duplicate, false),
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

    @Test("Stored balances that differ from the ones just fetched are refused as a mixed snapshot")
    func refreshedFunds_incoherent_quoteChanged() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        rig.calls.holdings = [.usdf: 10_000_000, .jeffy: 2_000 * token]

        await #expect(throws: WithdrawTransportError.quoteChanged) {
            _ = try await rig.transport.refreshedFunds()
        }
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

    // MARK: Created swaps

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

        /// Holds the Dollars that leave CA$10.00 needing the whole balance, or `extraDollars` more.
        @MainActor
        static func rig(at supplyQuarks: UInt64 = supply, extraDollars: UInt64 = 0) async throws -> Production {
            try await Production(
                dollars: amountQuarks - soldQuarks + extraDollars,
                tokens: [(.jeffy, tokens(at: supplyQuarks))], supplyQuarks: supplyQuarks, display: (.cad, 1.2)
            )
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
        #expect(recorder.fundings.isEmpty)

        try await fund(amount(), proof())
        #expect(recorder.fundings.map(\.amount) == [amount()])
    }

    /// 780 seconds is the limit every other payment keeps, so this age still passes it.
    @Test("The session signs nothing for a withdrawal on a proof past ten minutes old")
    func withdrawalCalls_proofPastTenMinutes_refused() async throws {
        let rig = try await Production(dollars: 4_000_000, tokens: [(.jeffy, 2_000 * token)])
        let session = rig.container.session
        let recorder = FundingRecorder()
        let old = VerifiedState(
            rateProto: .freshRate(currencyCode: "USD", rate: 1, age: 601),
            reserveProto: .freshReserve(supplyFromBonding: supply, age: 601)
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
}
