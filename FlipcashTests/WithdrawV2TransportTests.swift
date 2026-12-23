//
//  WithdrawV2TransportTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashAPI
import FlipcashCore
import FlipcashStore
import GRPCCore
@testable import Flipcash

private let supply: UInt64 = 50_000 * 10_000_000_000
private let token: UInt64 = 10_000_000_000

/// Stands in for the session's network calls, recording each signed amount.
@MainActor
private final class FakeSessionCalls: WithdrawSessionCalls {

    var sells: [(mint: PublicKey, quarks: UInt64)] = []
    var withdrawals: [(quarks: UInt64, feeQuarks: UInt64, destination: PublicKey, swapID: SwapId)] = []
    var funded: [(swapID: SwapId, fundingIntentID: PublicKey, quarks: UInt64)] = []
    var pending: [SwapMetadata] = []
    var states: [SwapId: SwapState] = [:]
    var pollError: Error?
    /// Runs as a sell's wait answers, to store the balances it delivered.
    var onSellFinalized: (() throws -> Void)?
    /// Whether each sell let the session lower it to the balance.
    var sellCaps: [Bool] = []
    /// What a balance fetch answers, when it isn't what the session stored.
    var holdings: [PublicKey: UInt64]?
    /// Metadata that replaces what the session has.
    var metadata: [PublicKey: StoredMintMetadata] = [:]
    private let session: Session
    private var sellIDs: Set<SwapId> = []

    init(session: Session) {
        self.session = session
    }

    func fetchHoldings() async throws -> [PublicKey: UInt64] {
        holdings ?? Dictionary(uniqueKeysWithValues: session.balances.map { ($0.mint, $0.quarks) })
    }

    func fetchMintMetadata(mint: PublicKey) async throws -> StoredMintMetadata {
        if let changed = metadata[mint] { return changed }
        return try await session.fetchMintMetadata(mint: mint)
    }

    func sell(amount: ExchangedFiat, verifiedState: VerifiedState, in mint: PublicKey, swapId: SwapId, fundingIntentID: PublicKey, capsToBalance: Bool) async throws -> SwapId {
        sells.append((mint, amount.onChainAmount.quarks))
        sellCaps.append(capsToBalance)
        sellIDs.insert(swapId)
        states[swapId] = .funding
        return swapId
    }

    func withdrawAsUSDC(amount: ExchangedFiat, verifiedState: VerifiedState, destinationOwner: PublicKey, fee: TokenAmount, swapId: SwapId, fundingIntentID: PublicKey) async throws -> SwapId {
        withdrawals.append((amount.onChainAmount.quarks, fee.quarks, destinationOwner, swapId))
        states[swapId] = .funding
        return swapId
    }

    func pendingSwaps() async throws -> [SwapMetadata] { pending }

    func fundCreatedSwap(swapId: SwapId, fundingIntentID: PublicKey, quarks: UInt64, from fromMint: PublicKey, to toMint: PublicKey, verifiedState: VerifiedState) async throws {
        funded.append((swapId, fundingIntentID, quarks))
        if toMint == .usdf { sellIDs.insert(swapId) }
        states[swapId] = .funding
    }

    func swapState(swapId: SwapId) async throws -> SwapState? { states[swapId] }

    func pollSwapState(swapId: SwapId, maxAttempts: Int, interval: Duration) async throws -> SwapMetadata {
        if let pollError { throw pollError }
        if sellIDs.contains(swapId) { try onSellFinalized?() }
        states[swapId] = .finalized
        return .makeTest(state: .finalized, swapId: swapId)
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
    let coordinator: WithdrawSubmissionCoordinator

    /// Holds `dollars` in USDF quarks, or no Dollars row when nil, and `tokens` of each launchpad
    /// mint, each priced at `supply`.
    init(dollars: UInt64?, tokens: [(PublicKey, UInt64)] = [], feeQuarks: UInt64 = 250_000) async throws {
        container = try SessionContainer.makeTest(
            holdings: (dollars.map { [.init(mint: .usdf, quarks: $0)] } ?? [])
                + tokens.map { .init(mint: .makeLaunchpad(address: $0.0, supplyFromBonding: supply), quarks: $0.1) }
        )
        container.ratesController.configureTestRates(balanceCurrency: .usd, rates: [.oneToOne])
        await container.ratesController.awaitPendingRateWrites()
        container.session.userFlags = .fixture(withdrawalFeeAmount: TokenAmount(quarks: feeQuarks, mint: .usdf))
        await container.ratesController.verifiedProtoService.saveRates([.freshRate()])
        await container.ratesController.verifiedProtoService.saveReserveStates(tokens.map {
            .freshReserve(mint: $0.0, supplyFromBonding: supply)
        })
        calls = FakeSessionCalls(session: container.session)
        transport = SessionWithdrawTransport(session: container.session, ratesController: container.ratesController, calls: calls)
        store = WithdrawSubmissionStore(
            userID: container.session.userID,
            defaults: UserDefaults(suiteName: "WithdrawV2TransportTests.\(UUID().uuidString)")!
        )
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

    /// A transport with none of the pins this one priced with, as after a relaunch.
    func relaunched() -> SessionWithdrawTransport {
        SessionWithdrawTransport(session: container.session, ratesController: container.ratesController, calls: calls)
    }

    /// Keeps a sale for `terms` from before a relaunch, which the server holds in
    /// CREATED, and returns its swap id.
    func keepCreatedSale(_ terms: WithdrawReviewedTerms) async throws -> SwapId {
        let earlier = relaunched()
        let authorization = try await earlier.prepare(terms, funds: try await earlier.refreshedFunds())
        let sale = try #require(authorization.sells.first)
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        let swapID = try #require(ids.swap)
        let kept = WithdrawSubmissionStore.Attempt(
            id: UUID(),
            startedAt: Date(timeIntervalSince1970: 1_800_000_000),
            amountMicros: terms.amountMicros,
            receiveMicros: terms.amountMicros - terms.feeMicros,
            currency: terms.currency.rawValue,
            destination: WithdrawFunds.destination.base58,
            authorization: authorization,
            sells: [.init(source: sale.source, quarks: sale.quarks, netQuarks: sale.netQuarks, ids: ids, mayLand: true)]
        )
        try #require(store.begin(kept, replacing: nil))
        calls.states[swapID] = .created
        calls.pending = [.makeTest(
            state: .created, swapId: swapID, from: try PublicKey(base58: sale.source), to: .usdf, quarks: sale.quarks,
            fundingSource: .submitIntent(id: try #require(ids.fundingIntent)), kind: .reserve
        )]
        return swapID
    }

    func submit(_ terms: WithdrawReviewedTerms) async {
        await coordinator.submit(terms: terms, address: WithdrawFunds.destination)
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

/// Runs `beforeSend` once the send's ids are kept and before `sender` signs it.
private final class ChangingTransport: WithdrawTransport {
    private let base: SessionWithdrawTransport
    private let sender: SessionWithdrawTransport
    private let beforeSend: () async throws -> Void
    private(set) var sendCalls = 0

    init(base: SessionWithdrawTransport, sender: SessionWithdrawTransport, beforeSend: @escaping () async throws -> Void) {
        self.base = base
        self.sender = sender
        self.beforeSend = beforeSend
    }

    func send(_ authorization: WithdrawAuthorization, destination: PublicKey, swapID: SwapId, fundingIntentID: PublicKey) async throws {
        sendCalls += 1
        try await beforeSend()
        try await sender.send(authorization, destination: destination, swapID: swapID, fundingIntentID: fundingIntentID)
    }

    func refreshedFunds() async throws -> WithdrawEntryFunds { try await base.refreshedFunds() }

    func prepare(_ terms: WithdrawReviewedTerms, funds: WithdrawEntryFunds) async throws -> WithdrawAuthorization {
        try await base.prepare(terms, funds: funds)
    }

    func sell(_ sell: WithdrawAuthorization.Sell, under authorization: WithdrawAuthorization, swapID: SwapId, fundingIntentID: PublicKey) async throws {
        try await base.sell(sell, under: authorization, swapID: swapID, fundingIntentID: fundingIntentID)
    }

    func pendingSwaps() async throws -> [PendingWithdrawSwap] { try await base.pendingSwaps() }

    func fund(_ pending: PendingWithdrawSwap, sell: WithdrawAuthorization.Sell?, under authorization: WithdrawAuthorization, fundingIntentID: PublicKey) async throws {
        try await base.fund(pending, sell: sell, under: authorization, fundingIntentID: fundingIntentID)
    }

    func state(of swapID: SwapId) async throws -> SwapState? { try await base.state(of: swapID) }

    func waitForTerminalState(of swapID: SwapId, isSend: Bool) async throws -> SwapState {
        try await base.waitForTerminalState(of: swapID, isSend: isSend)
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
        #expect(4_000_050 + expected.sells[0].netQuarks >= 10_000_000)
        #expect(rig.calls.withdrawals.map(\.quarks) == [10_000_000])
        #expect(rig.calls.withdrawals.map(\.feeQuarks) == [250_000])
        #expect(rig.calls.withdrawals.map(\.destination) == [WithdrawFunds.destination])
        guard case .succeeded(let receipt) = rig.coordinator.state else {
            Issue.record("Expected success, got \(rig.coordinator.state)")
            return
        }
        #expect(receipt.usdcMicros == 9_750_000)
    }

    @Test("A finalized sale whose balances have not moved is not sold again")
    func submit_saleNotDelivered_isNotRepeated() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])

        await rig.submit(try rig.terms())
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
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
        let rig = try await Production(dollars: 0, tokens: [(.jeffy, 500 * token), (.mock, 2_000 * token)])
        let terms = try rig.terms()
        #expect(terms.plan.legs.filter(\.conversion).count == 2)
        let pins = rig.container.ratesController.verifiedProtoService
        await pins.clear()
        await pins.saveRates([.freshRate()])
        await pins.saveReserveStates([.freshReserve(mint: .jeffy, supplyFromBonding: supply)])
        if stale {
            await pins.saveReserveStates([.staleReserve(mint: .mock, supplyFromBonding: supply)])
        }

        await rig.submit(terms)

        #expect(rig.calls.sells.isEmpty)
        #expect(rig.calls.withdrawals.isEmpty)
        #expect(rig.coordinator.state == .failed(.rateUnavailable))
    }

    // MARK: Funds

    @Test("Missing user flags refuse the withdrawal instead of reading as a zero fee")
    func refreshedFunds_noUserFlags_throws() async throws {
        let rig = try await Production(dollars: 20_000_000)
        rig.container.session.userFlags = nil

        #expect(WithdrawEntryFunds.current(session: rig.container.session, ratesController: rig.container.ratesController) == nil)
        await #expect(throws: WithdrawTransportError.rateUnavailable) {
            _ = try await rig.transport.refreshedFunds()
        }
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

    @Test("After a relaunch, a sale of everything held is not taken as delivered until the server lists its row")
    func relaunch_soldRowLeftOut_holdsUntilListed() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        await rig.submit(try rig.terms())
        var kept = try #require(rig.store.attempt)
        let sale = try #require(kept.sells.first)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        // Reads as a sale of the whole balance, so its cached row is zero.
        kept.earlier = .init(
            approved: .init(currency: kept.currency, amountMicros: kept.amountMicros, amountQuarks: 10_000_000),
            sourcesAtMost: [PublicKey.jeffy.base58: 0],
            dollarsAtLeast: 4_000_050 + sale.netQuarks
        )
        kept.sells = []
        try #require(rig.store.save(kept))
        try rig.hold([.usdf: 4_000_050 + sale.netQuarks, .jeffy: 0])
        let terms = try rig.terms()
        let next = Production.coordinator(over: rig.relaunched(), store: rig.store)

        rig.calls.holdings = [.usdf: 4_000_050 + sale.netQuarks]
        await next.submit(terms: terms, address: WithdrawFunds.destination)
        #expect(next.state == .failed(.partiallyConverted))
        #expect(rig.calls.withdrawals.isEmpty)

        rig.calls.holdings = [.usdf: 4_000_050 + sale.netQuarks, .jeffy: 0]
        await next.submit(terms: terms, address: WithdrawFunds.destination)
        #expect(rig.calls.withdrawals.map(\.quarks) == [10_000_000])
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
        // A priced rate that expired is one the sending transport no longer has.
        let transport = ChangingTransport(base: rig.transport, sender: change == .rate ? rig.relaunched() : rig.transport) {
            switch change {
            case .withdrawalFee:
                rig.container.session.userFlags = .fixture(withdrawalFeeAmount: TokenAmount(quarks: 600_000, mint: .usdf))
            case .noFlags:
                rig.container.session.userFlags = nil
            case .rate:
                await pins.clear()
                await pins.saveRates([.staleRate()])
            case .dollars:
                try rig.hold([.usdf: 9_999_999])
            }
        }
        if afterSale {
            rig.calls.onSellFinalized = {
                let sale = try #require(rig.store.attempt?.authorization.sells.first)
                try rig.hold([.usdf: 4_000_050 + sale.netQuarks, .jeffy: 2_000 * token - sale.quarks])
            }
        }
        let coordinator = Production.coordinator(over: transport, store: rig.store)

        await coordinator.submit(terms: terms, address: WithdrawFunds.destination)

        #expect(transport.sendCalls == 1)
        #expect(coordinator.state == .failed(afterSale ? .partiallyConverted : change == .rate ? .rateUnavailable : .balanceChanged))
        #expect(rig.calls.sells.count == (afterSale ? 1 : 0))
        #expect(rig.calls.withdrawals.isEmpty)
        #expect(rig.store.attempt?.send?.mayLand == false)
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

        await #expect(throws: WithdrawTransportError.quoteChanged) {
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

    @Test("A fee that changed or went missing after review is not signed", arguments: [500_000, nil] as [UInt64?])
    func send_feeMoved_quoteChanged(feeQuarks: UInt64?) async throws {
        let rig = try await Production(dollars: 20_000_000)
        let authorization = try await rig.prepared()
        rig.container.session.userFlags = feeQuarks.map { .fixture(withdrawalFeeAmount: TokenAmount(quarks: $0, mint: .usdf)) }

        await #expect(throws: WithdrawTransportError.quoteChanged) {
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
        let funds = WithdrawFunds.cad(fx: 1.40, dollars: 28_000_000, feeMicros: 350_000)
        let terms = try #require(funds.reviewedTerms(plan: try WithdrawFunds.plan(funds, 14_000_000)))
        let authorization = WithdrawFunds.authorization(terms, holdings: funds.holdings)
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

    // MARK: Pricing

    /// Prices $10.00 from Dollars and a one-cent sale of Jeffy, holding `tokens` and `held`
    /// Dollars once reviewed.
    private func priceCentSale(tokens: UInt64, held: UInt64 = 9_990_050) throws -> WithdrawAuthorization {
        func funds(dollars: UInt64) -> WithdrawEntryFunds {
            WithdrawEntryFunds(
                currency: .usd,
                rate: .oneToOne,
                balances: [
                    CollectionFundingBalance(id: WithdrawEntryFunds.dollarsID, fiatMicros: 9_990_050, sellFeeBps: 0),
                    CollectionFundingBalance(id: PublicKey.jeffy.base58, fiatMicros: 10_051, sellFeeBps: 100),
                ],
                feeMicros: 250_000,
                fee: TokenAmount(quarks: 250_000, mint: .usdf),
                holdings: [WithdrawEntryFunds.dollarsID: dollars, PublicKey.jeffy.base58: tokens]
            )
        }
        let reviewed = funds(dollars: 9_990_050)
        return try WithdrawAuthorization.price(
            terms: try #require(reviewed.reviewedTerms(plan: try WithdrawFunds.plan(reviewed))),
            funds: funds(dollars: held),
            pins: [
                WithdrawEntryFunds.dollarsID: .fresh(bonded: false),
                PublicKey.jeffy.base58: .fresh(bonded: true, supplyFromBonding: supply),
            ]
        )
    }

    @Test("A sale the tokens held cover exactly is priced, and one quark fewer is refused, not clamped")
    func price_tokensShort_quoteChanged() throws {
        let sold = try #require(try priceCentSale(tokens: 10 * token).sells.first).quarks

        #expect(try priceCentSale(tokens: sold).sells.map(\.quarks) == [sold])
        #expect(throws: WithdrawTransportError.quoteChanged) { try priceCentSale(tokens: sold - 1) }
    }

    @Test("Proceeds one quark short of the send are refused, not made up by selling more")
    func price_oneQuarkShort_quoteChanged() throws {
        let sale = try #require(try priceCentSale(tokens: 10 * token).sells.first)
        let covering = 10_000_000 - sale.netQuarks

        #expect(try priceCentSale(tokens: 10 * token, held: covering).sells == [sale])
        #expect(throws: WithdrawTransportError.quoteChanged) {
            try priceCentSale(tokens: 10 * token, held: covering - 1)
        }
    }

    @Test("A sale takes the most tokens worth no more than the review showed")
    func price_quantity_isCeiling() async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        let sale = try #require(try await rig.prepared().sells.first)
        func micros(_ quarks: UInt64) throws -> Decimal {
            let sold = DiscreteBondingCurve().sell(tokenQuarks: Int(quarks), feeBps: 0, supplyQuarks: Int(supply))
            return try #require(sold).netUSDF.asDecimal() * 1_000_000
        }

        #expect(try micros(sale.quarks) <= Decimal(sale.soldMicros))
        #expect(try micros(sale.quarks + 2) > Decimal(sale.soldMicros))
    }

    @Test("A sale worth less than a cent at signing is refused")
    func signedSale_belowOneCent_quoteChanged() throws {
        let pin = VerifiedState.fresh(bonded: true, supplyFromBonding: supply)
        func sign(micros: Int64) throws -> UInt64 {
            let entered = FiatAmount(value: Decimal(micros) / 1_000_000, currency: .usd)
            let worth = try #require(ExchangedFiat.compute(fromEntered: entered, rate: pin.rate, mint: .jeffy, supplyQuarks: supply))
            let sale = WithdrawAuthorization.Sell(
                source: PublicKey.jeffy.base58, soldMicros: micros, quarks: worth.onChainAmount.quarks, netQuarks: 1, sellFeeBps: 100
            )
            let authorization = WithdrawAuthorization(
                currency: CurrencyCode.usd.rawValue, fx: pin.rate.fx.description, sells: [sale],
                amountMicros: 10_000_000, amountQuarks: 10_000_000, feeQuarks: 250_000, holdingsBefore: [:]
            )
            return try authorization.signedSale(sale, pin: pin, holdings: 10 * token).onChainAmount.quarks
        }

        #expect(try sign(micros: 10_000) > 0)
        #expect(throws: WithdrawTransportError.quoteChanged) { try sign(micros: 9_999) }
    }

    enum MetadataChange: CaseIterable, Sendable {
        case none, poolFee, vmAuthority, launchpad
    }

    @Test("A second source whose fee changed or whose metadata is missing stops the withdrawal before the first sale", arguments: MetadataChange.allCases)
    func submit_secondSourceMetadata_sellsNothing(change: MetadataChange) async throws {
        let rig = try await Production(dollars: 0, tokens: [(.jeffy, 500 * token), (.mock, 2_000 * token)])
        let terms = try rig.terms(8_410_000)
        #expect(terms.plan.legs.filter(\.conversion).count == 2)
        let last = try PublicKey(base58: try #require(terms.plan.legs.filter(\.conversion).last).source)
        rig.calls.metadata[last] = try await rig.container.session.fetchMintMetadata(mint: last).changed(change)

        await rig.submit(terms)

        if change == .none {
            #expect(!rig.calls.sells.isEmpty)
        } else {
            #expect(rig.calls.sells.isEmpty)
            #expect(rig.coordinator.state == .failed(.balanceChanged))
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
            try await rig.relaunched().fund(pending, sell: nil, under: authorization, fundingIntentID: .generate()!)
        }
        #expect(rig.calls.funded.isEmpty)
    }

    enum Drift: CaseIterable, Sendable {
        case none, missingReserve, lowerSupply, poolFee, withdrawalFee
    }

    @Test("A sale left in created is funded only while a new sale would still be signed, and holds at 4.2 otherwise", arguments: Drift.allCases)
    func createdSale_drifted_isNotFunded(drift: Drift) async throws {
        let rig = try await Production(dollars: 4_000_050, tokens: [(.jeffy, 2_000 * token)])
        let terms = try rig.terms()
        let swapID = try await rig.keepCreatedSale(terms)
        let pins = rig.container.ratesController.verifiedProtoService
        switch drift {
        case .none:
            break
        case .missingReserve:
            await pins.clear()
            await pins.saveRates([.freshRate()])
        case .lowerSupply:
            await pins.saveReserveStates([.freshReserve(mint: .jeffy, supplyFromBonding: supply / 2)])
        case .poolFee:
            rig.calls.metadata[.jeffy] = try await rig.container.session.fetchMintMetadata(mint: .jeffy).changed(.poolFee)
        case .withdrawalFee:
            rig.container.session.userFlags = .fixture(withdrawalFeeAmount: TokenAmount(quarks: 500_000, mint: .usdf))
        }

        await rig.submit(terms)

        #expect(rig.calls.sells.isEmpty)
        #expect(rig.calls.withdrawals.isEmpty)
        if drift == .none {
            #expect(rig.calls.funded.map(\.swapID) == [swapID])
        } else {
            #expect(rig.calls.funded.isEmpty)
            #expect(rig.coordinator.state == .stillProcessing)
            #expect(rig.store.attempt?.sells.first?.ids.swap == swapID)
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

private extension StoredMintMetadata {
    func changed(_ change: WithdrawV2TransportTests.MetadataChange) -> StoredMintMetadata {
        StoredMintMetadata(
            mint: mint, name: name, symbol: symbol, decimals: decimals, bio: bio, imageURL: imageURL,
            vmAddress: vmAddress,
            vmAuthority: change == .vmAuthority ? nil : vmAuthority,
            lockDuration: lockDuration,
            currencyConfig: currencyConfig,
            liquidityPool: change == .launchpad ? nil : liquidityPool,
            seed: seed, authority: authority, mintVault: mintVault, coreMintVault: coreMintVault, coreMintFees: coreMintFees,
            supplyFromBonding: supplyFromBonding,
            sellFeeBps: change == .poolFee ? 200 : sellFeeBps,
            updatedAt: updatedAt
        )
    }
}
