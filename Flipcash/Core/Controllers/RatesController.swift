//
//  RatesController.swift
//  Code
//
//  Created by Dima Bart on 2025-04-11.
//

import Foundation
// SAFETY: PassthroughSubject (used for ratesPublisher and
// reserveStatesPublisher) is not yet Sendable upstream. Publishers
// route through .receive(on: DispatchQueue.main) before any state
// mutation, so cross-isolation reads are sound today.
// FOLLOW-UP: Remove when Combine adopts Sendable on PassthroughSubject
// or these are migrated to AsyncSequence.
@preconcurrency import Combine
import FlipcashCore
import FlipcashStore

nonisolated private let logger = Logger(label: "flipcash.rates-controller")

/// Manages currency selection, exchange rates, and live mint data streaming.
///
/// Owns the ``VerifiedProtoService`` for exchange rate proofs and a
/// ``LiveMintDataStreamer`` for real-time rate updates. Currency preferences
/// are persisted to `UserDefaults` via `LocalDefaults`.
///
/// Inject via `@Environment(RatesController.self)`.
@Observable
class RatesController {
    /// The currency used for displaying balances.
    /// Persisted to `UserDefaults` on change.
    var balanceCurrency: CurrencyCode = .usd {
        willSet {
            LocalDefaults.balanceCurrency = newValue
            DisplayCurrency.setSharedSelection(newValue, in: sharedDefaults)
        }
        didSet {
            // The notification previews hold amounts already formatted in the old currency.
            if balanceCurrency != oldValue {
                NotificationPreviewCache.clear()
            }
        }
    }

    /// The currently selected token mint
    var selectedTokenMint: PublicKey? {
        didSet {
            if let mint = selectedTokenMint {
                LocalDefaults.storedTokenMint = mint.base58
            }
            // Only `selectToken(_:source: .user)` vouches for a pick; any other write is automatic.
            isSelectedTokenUserPicked = false
        }
    }

    /// Whether ``selectedTokenMint`` came from the user picking a currency in a send flow, rather
    /// than an automatic selection such as `Session.ensureValidTokenSelection` parking it on the
    /// highest balance. Persisted alongside the mint.
    private(set) var isSelectedTokenUserPicked: Bool = false {
        didSet {
            LocalDefaults.storedTokenMintUserPicked = isSelectedTokenUserPicked
        }
    }

    @ObservationIgnored private let client: Client
    @ObservationIgnored private let database: Database

    /// Where ``balanceCurrency`` is published for the notification extensions to read.
    @ObservationIgnored private let sharedDefaults: UserDefaults?

    /// Service for verified exchange rate and reserve state proofs
    @ObservationIgnored let verifiedProtoService: VerifiedProtoService

    /// Streamer for live mint data
    @ObservationIgnored private var liveMintDataStreamer: LiveMintDataStreamer?

    /// Current set of mints being streamed.
    /// Always includes USDF — the server only delivers core mint fiat
    /// exchange rates when the core mint is in the subscription.
    @ObservationIgnored private(set) var streamedMints: Set<PublicKey> = [.usdf]

    /// Mints added via ``ensureMintSubscribed(_:)`` that may not yet
    /// appear in the user's balance list. Prevents balance refreshes
    /// from dropping pending subscriptions.
    @ObservationIgnored private var pendingMints: Set<PublicKey> = []

    /// Combine cancellables for rate streaming subscription
    @ObservationIgnored private var cancellables = Set<AnyCancellable>()

    /// Serial queue for persisting rate updates off the main thread.
    /// The in-memory `cachedRates` mutation has to stay on main (it's
    /// `@Observable` and drives SwiftUI re-renders), but the SQLite
    /// write-through is pure I/O and belongs on a background queue.
    /// `internal` (not `private`) so tests can sync-wait on it via
    /// `@testable import Flipcash`.
    @ObservationIgnored let rateWriteQueue = DispatchQueue(
        label: "flipcash.rates-controller.db-writes",
        qos: .utility
    )

    // MARK: - Init -

    /// Creates a controller that publishes ``balanceCurrency`` to `sharedDefaults`, which the app
    /// sets to ``DisplayCurrency/appGroupDefaults``.
    init(container: Container, database: Database, sharedDefaults: UserDefaults?) {
        self.client   = container.client
        self.database = database
        self.sharedDefaults = sharedDefaults
        self.verifiedProtoService = VerifiedProtoService(store: database)

        if LocalDefaults.balanceCurrency == nil {
            LocalDefaults.balanceCurrency = .local() ?? .usd
        }

        balanceCurrency = LocalDefaults.balanceCurrency!
        DisplayCurrency.setSharedSelection(balanceCurrency, in: sharedDefaults)
        let storedUserPicked = LocalDefaults.storedTokenMintUserPicked ?? false
        selectedTokenMint = loadSelectedToken()
        isSelectedTokenUserPicked = storedUserPicked

        // Rehydrate last-known display rates from the database so screens
        // that read rateForBalanceCurrency render in the user's selected
        // currency on cold launch instead of flashing USD while waiting for
        // the live mint stream to deliver its first batch.
        // The stream overwrites these within seconds. Display rates are
        // unsigned and have no validity window — intent submission still
        // goes through the verified-proof path (VerifiedProtoService),
        // which is intentionally untouched because those proofs carry
        // validity windows that would need a server-team conversation
        // before being persisted the same way.
        //
        // Runs synchronously on the main actor at init so the first
        // SwiftUI render already has warm data. The duration is logged
        // below as a regression guardrail — on a real device this is
        // expected to be a low single-digit millisecond cost for ~200
        // currencies. If it ever grows past ~20ms the read path should
        // be reshaped (bulk decode, column-typed storage, etc.) rather
        // than moved async, because async rehydration would bring the
        // USD flash back.
        let rehydrateStart = CFAbsoluteTimeGetCurrent()
        for rate in (try? database.getRates()) ?? [] {
            cachedRates[rate.currency] = rate
        }
        let rehydrateMs = (CFAbsoluteTimeGetCurrent() - rehydrateStart) * 1000
        logger.info("Rehydrated cached rates", metadata: [
            "count": "\(cachedRates.count)",
            "durationMs": "\(String(format: "%.2f", rehydrateMs))",
        ])

        // Create the streamer using the client factory method
        liveMintDataStreamer = client.createLiveMintDataStreamer(
            verifiedProtoService: verifiedProtoService
        )

        // Subscribe to rate updates from the verified proto service
        verifiedProtoService.ratesPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] rates in
                self?.updateRates(rates)
            }
            .store(in: &cancellables)

        // Subscribe to reserve state updates and persist live supply to database
        verifiedProtoService.reserveStatesPublisher
            .receive(on: DispatchQueue.main)
            .sink { [weak self] updates in
                guard let self else { return }
                do {
                    try self.database.updateLiveSupply(updates: updates, date: .now)
                } catch {
                    logger.warning("Failed to update live supply", metadata: ["error": "\(error)"])
                }
            }
            .store(in: &cancellables)
    }

    // MARK: - Streaming Lifecycle -

    /// Start streaming live mint data for the specified mints.
    /// Called when user logs in or app becomes active.
    func startStreaming(mints: [PublicKey]) {
        streamedMints = Set(mints).union([.usdf])
        Task { await liveMintDataStreamer?.start(mints: streamedMints) }
    }

    /// Stop streaming live mint data.
    /// Called when user logs out or app goes to background.
    func stopStreaming() {
        Task { await liveMintDataStreamer?.stop() }
    }

    /// Ensure the stream is alive after returning from background.
    func ensureStreamConnected() {
        Task { await liveMintDataStreamer?.ensureConnected() }
    }

    /// Update the list of mints to stream.
    /// Called when user's balances change (new tokens acquired).
    /// Preserves any mints added via ``ensureMintSubscribed(_:)``
    /// that aren't yet reflected in the balance list.
    func updateSubscribedMints(_ mints: [PublicKey]) {
        let merged = Set(mints).union(pendingMints).union([.usdf])
        // Drop pending mints that are now covered by the balance list
        pendingMints.subtract(mints)
        streamedMints = merged
        Task { await liveMintDataStreamer?.updateMints(merged) }
    }

    // MARK: - Verified Proofs -

    /// Get verified state for intent construction.
    /// Returns nil if no verified exchange rate is available.
    func getVerifiedState(for currency: CurrencyCode, mint: PublicKey) async -> VerifiedState? {
        await verifiedProtoService.getVerifiedState(for: currency, mint: mint)
    }

    /// Returns a non-stale `VerifiedState` if one is currently cached — otherwise nil.
    /// Does not poll, does not wait. Navigation handlers call this right before
    /// opening an amount-entry flow; if nil, they should silently decline to open
    /// the flow (per the zero-UX-changes rule — the stream + DB warm-load should
    /// keep the cache populated in practice).
    ///
    /// Cache-empty is already logged inside `VerifiedProtoService.getVerifiedState`.
    /// The stale branch is the one that would otherwise be silent, so that's
    /// where we emit. The AppRouter's navigation trail supplies the flow
    /// context, so we don't carry a per-call tag here.
    func currentPinnedState(for currency: CurrencyCode, mint: PublicKey) async -> VerifiedState? {
        guard let state = await verifiedProtoService.getVerifiedState(for: currency, mint: mint) else {
            return nil
        }
        guard !state.isStale else {
            logger.warning("No pinned state: stale", metadata: [
                "mint": "\(mint.base58)",
                "currency": "\(currency)",
                "ageSeconds": "\(state.age)",
            ])
            return nil
        }
        return state
    }

    /// Ensure a mint is included in the live stream subscription.
    /// The verified state will arrive asynchronously through the existing
    /// streaming pipeline. No-op if the mint is already subscribed.
    /// Extra subscriptions are harmless — they reset on app restart.
    func ensureMintSubscribed(_ mint: PublicKey) {
        pendingMints.insert(mint)
        guard !streamedMints.contains(mint) else { return }
        streamedMints.insert(mint)
        Task { await liveMintDataStreamer?.updateMints(streamedMints) }
    }

    /// Wait for verified state to become available in the cache.
    /// Call ``ensureMintSubscribed(_:)`` first to trigger the stream.
    /// Polls the cache at short intervals, returning `nil` on timeout.
    ///
    /// For non-core mints (launchpad currencies), this method waits until
    /// `reserveProto` is also present — the server rejects intents without it.
    func awaitVerifiedState(
        for currency: CurrencyCode,
        mint: PublicKey,
        maxAttempts: Int = 25,
        interval: Duration = .milliseconds(200)
    ) async -> VerifiedState? {
        let requiresReserveState = mint != .usdf
        for i in 0..<maxAttempts {
            if Task.isCancelled { return nil }
            if i > 0 {
                try? await Task.sleep(for: interval)
            }
            
            logger.debug("Polling verified state", metadata: [
                "attempt": "\(i + 1)/\(maxAttempts)",
                "mint": "\(mint.base58)"
            ])
            
            if let state = await verifiedProtoService.getVerifiedState(for: currency, mint: mint) {
                if requiresReserveState && state.reserveProto == nil {
                    continue
                }
                return state
            }
        }
        logger.error("awaitVerifiedState timed out", metadata: ["currency": "\(currency.rawValue)", "mint": "\(mint.base58)"])
        return nil
    }

    /// Wait for a *fresh* (non-stale) pinned verified state, polling the cache.
    ///
    /// Unlike ``awaitVerifiedState(for:mint:maxAttempts:interval:)`` this re-applies
    /// the staleness check on every poll, so a stale warm-loaded proof is rejected and
    /// we keep waiting for the live stream to deliver a fresh one. Use this on a path
    /// that races cold-start warm-up (e.g. a tip deep link) where the cache may be
    /// momentarily empty or holding a stale proof. Returns nil on timeout.
    func awaitPinnedState(
        for currency: CurrencyCode,
        mint: PublicKey,
        maxAttempts: Int = 25,
        interval: Duration = .milliseconds(200)
    ) async -> VerifiedState? {
        for i in 0..<maxAttempts {
            if Task.isCancelled { return nil }
            if i > 0 {
                try? await Task.sleep(for: interval)
            }
            if let state = await verifiedProtoService.getVerifiedState(for: currency, mint: mint), !state.isStale {
                return state
            }
        }
        logger.error("awaitPinnedState timed out", metadata: ["currency": "\(currency.rawValue)", "mint": "\(mint.base58)"])
        return nil
    }

    // MARK: - Rates -

    /// Cache of rates from streaming. Tracked by `@Observable` so views update automatically.
    private(set) var cachedRates: [CurrencyCode: Rate] = [:]

    func rateForBalanceCurrency() -> Rate {
        rate(for: balanceCurrency) ?? .oneToOne
    }

    /// The balance currency and the rates that restate every other amount into it.
    var displayCurrency: DisplayCurrency {
        DisplayCurrency(currency: balanceCurrency, rates: cachedRates)
    }

    func rate(for currency: CurrencyCode) -> Rate? {
        cachedRates[currency]
    }

    /// `currency`'s rate per US dollar as the double the server sent, the one input the USDC deposit
    /// quote may use; `nil` when none is held. A rate rehydrated from the database carries no wire
    /// double, so the verified proof is read when the cache has none.
    func wireRate(for currency: CurrencyCode) async -> Double? {
        if currency == .usd { return 1 }
        if let wire = cachedRates[currency]?.wireValue { return wire }
        return await verifiedProtoService.rate(for: currency)?.wireValue
    }

    func exchangedFiat(for amount: FiatAmount) throws -> ExchangedFiat {
        guard let rate = rate(for: amount.currency) else {
            throw Error.exchangeRateUnavailable
        }

        return ExchangedFiat(nativeAmount: amount, rate: rate)
    }

    /// Called when streaming delivers new rates. `VerifiedProtoService`
    /// has already deduped the batch against the last-known values, so
    /// everything in `rates` is a real delta that needs to be mirrored
    /// to the database. The in-memory mutation stays on main (drives
    /// SwiftUI via `@Observable`); the SQLite write runs on a
    /// background queue so it can't stall rendering.
    func updateRates(_ rates: [Rate]) {
        for rate in rates {
            cachedRates[rate.currency] = rate
        }

        // Capturing `database` across the queue boundary relies on
        // `Database: @unchecked Sendable`. If that conformance is ever
        // removed, this closure will fail to compile and the write path
        // needs to be reshaped (likely moving Database behind an actor).
        rateWriteQueue.async { [database] in
            do {
                try database.upsertRates(rates)
            } catch {
                logger.warning("Failed to persist rates", metadata: ["error": "\(error)"])
            }
        }
    }
    
    // MARK: - Token -
    private func loadSelectedToken() -> PublicKey? {
        guard let mintString = LocalDefaults.storedTokenMint,
              let mint = try? PublicKey(base58: mintString) else {
            return nil
        }
        
        return mint
    }
    
    /// Who chose a token selection.
    enum TokenSelectionSource {
        /// The user picked the currency in a send flow.
        case user
        /// The app chose it: a fallback to the highest balance, or a flow syncing its resolved
        /// balance back.
        case automatic
    }

    /// Selects `mint` and persists it along with whether the user picked it.
    func selectToken(_ mint: PublicKey, source: TokenSelectionSource) {
        selectedTokenMint = mint
        switch source {
        case .user:
            isSelectedTokenUserPicked = true
        case .automatic:
            isSelectedTokenUserPicked = false
        }
    }
    
    /// Check if a given mint is currently selected
    /// - Parameter mint: The mint to check
    /// - Returns: True if the mint is selected
    func isSelectedToken(_ mint: PublicKey) -> Bool {
        selectedTokenMint == mint
    }

    /// The balances a send or pay currency picker offers: the giveable ones, priced in the balance currency.
    func paymentOptions(session: Session) -> [ExchangedBalance] {
        session.balances(for: rateForBalanceCurrency()).giveable()
    }

    /// The balance an amount-entry flow (Send, Give, Tip) should open with. An
    /// explicit `mint` wins; otherwise the current selection when it's giveable,
    /// else the highest-value giveable balance — the fallback covers a stale
    /// selection.
    ///
    /// A Dollars selection is honored only when the user picked it. The auto-pick
    /// prefers a community currency and only lands on Dollars when there's nothing
    /// else: `Session.ensureValidTokenSelection` parks the global selection on the
    /// highest balance, which is routinely USDF, so treating that as an intentional
    /// Dollars choice would open every flow in Dollars. Where
    /// Dollars isn't giveable at all it can't be auto-picked either, so a
    /// Dollars-only account resolves to nothing.
    func resolveInitialBalance(mint: PublicKey?, session: Session) -> ExchangedBalance? {
        let rate = rateForBalanceCurrency()

        if let mint, let stored = session.balance(for: mint) {
            return stored.exchanged(with: rate)
        }

        let giveable = paymentOptions(session: session)

        if let stored = selectedTokenMint, stored != .usdf || isSelectedTokenUserPicked,
           let match = giveable.first(where: { $0.stored.mint == stored }) {
            return match
        }

        return giveable.first { $0.stored.mint != .usdf } ?? giveable.first
    }

    /// Prepare for logout of current user
    func prepareForLogout() {
        selectedTokenMint = nil
        isSelectedTokenUserPicked = false
        pendingMints.removeAll()
        stopStreaming()
        Task {
            await verifiedProtoService.clear()
        }
    }
}

// MARK: - Errors -

extension RatesController {
    enum Error: Swift.Error {
        case exchangeRateUnavailable
    }
}

extension RatesController.Error: ServerError {
    /// Expected, self-healing cold-start condition — the rate cache is momentarily
    /// empty or holding a stale proof while the live stream warms up. Worth an `.info`
    /// breadcrumb when it surfaces to the user, but never a Slack page.
    var reportingLevel: ErrorReportingLevel { .info }
}

// MARK: - LocalDefaults -

private enum LocalDefaults {
    @Defaults(.balanceCurrency)
    static var balanceCurrency: CurrencyCode?

    @Defaults(.storedTokenMint)
    static var storedTokenMint: String?

    @Defaults(.storedTokenMintUserPicked)
    static var storedTokenMintUserPicked: Bool?
}

