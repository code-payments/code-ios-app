//
//  Session.swift
//  Code
//
//  Created by Dima Bart on 2025-04-15.
//

import UIKit
import FlipcashUI
import FlipcashCore
import FlipcashStore
import os

private let logger = Logger(label: "flipcash.session")

protocol SessionDelegate: AnyObject {
    func didDetectUnlockedAccount()
}

/// Central state object for an authenticated user session.
///
/// Holds balances, transaction limits, user profile, and UI presentation
/// state (bill display, toasts, dialogs). Balances and limits auto-refresh
/// from the local database via ``Updateable`` whenever `.databaseDidChange`
/// is posted.
///
/// Inject via `@Environment(Session.self)`. Use `@Bindable` when bindings
/// are needed (e.g. `$session.dialogItem` for sheets).
@Observable
class Session {

    // MARK: - Database-Driven State -

    /// Current transaction limits, auto-refreshed from the database.
    var limits: Limits? {
        updateableLimits.value
    }

    // MARK: - UI Presentation State -

    /// The bill currently being displayed on the scan screen.
    var billState: BillState = .default()

    /// Controls bill slide-in/out animation.
    var presentationState: PresentationState = .hidden(.slide)

    /// Post-transaction amount display, shown as a sheet.
    var valuation: BillValuation? = nil

    /// A grabbed deposit on its way to the wallet, held from the moment the
    /// received bill is shown until the wallet has played its arrival.
    let walletDeposit = WalletDeposit()

    /// Times a Coinbase add-money purchase across the amount screen, the Coinbase webview and
    /// both USDC sweeps, which outlive any one screen.
    let addMoneyTimer = AddMoneyTimer()

    /// The currently visible balance-change toast, or `nil` when none is shown.
    /// Set by ``consumeToast()`` and cleared after a 3-second display window.
    var toast: Toast? = nil

    /// App-wide modal dialog (confirmations, errors). Presented by
    /// ``DialogWindow`` in a separate `UIWindow` above all sheets.
    var dialogItem: DialogItem?

    /// A held request to offer notifications after a transaction finished in place;
    /// presented by ``RootSheetHostModifier`` once the exiting sheet has dismissed.
    let transactionNotificationPrompt = TransactionNotificationPrompt()

    /// Shows `fallback` for a request that never reached the server, or a dialog naming the
    /// Cellular Data switch when that switch is what blocked the request.
    func showConnectionFailure(_ fallback: DialogItem) {
        dialogItem = .connectionFailure(fallback, path: container.networkPath.state)
    }

    /// Whether the standalone Bill Designer overlay is presented over
    /// the scan screen. Toggled by the Settings → Advanced Features row.
    var isShowingBillDesigner: Bool = false

    /// Whether the scanner camera surface is currently foreground. The app-root
    /// bill overlay suppresses its scrim while true, so a grabbed bill shows over
    /// the live camera (as it always has) rather than a dimmed backdrop; over any
    /// other surface (a wallet/chat push receiving a cash link) the scrim shows.
    var isScannerForeground: Bool = false

    // MARK: - User State -

    /// Server-fetched user profile.
    var profile: Profile?

    /// Feature flags for the current user.
    var userFlags: UserFlags?

    @ObservationIgnored private var grabStarts: [PublicKey: Date] = [:]

    @ObservationIgnored let keyAccount: KeyAccount
    @ObservationIgnored let owner: AccountCluster
    @ObservationIgnored let userID: UserID

    @ObservationIgnored private var hasLinkedPhoneForPayment = false
    @ObservationIgnored private var phoneLinkedEvent: PhoneLinkedEvent
    @ObservationIgnored private var hasFetchedUserFlags = false

    var ownerKeyPair: KeyPair {
        owner.authority.keyPair
    }
    
    /// Returns the server-provided send limit for the given currency, or `nil` if limits
    /// haven't been fetched yet. Callers pick the field appropriate for their flow:
    /// - Give: `nextTransaction` (remaining daily allowance, capped at `maxPerTransaction`)
    /// - Buy / WalletConnect / Onramp: `maxPerDay` (reused as per-transaction buy cap)
    func sendLimitFor(currency: CurrencyCode) -> SendLimit? {
        limits?.sendLimitFor(currency: currency)
    }
    
    var isShowingBill: Bool {
        billState.bill != nil
    }

    /// Called after any bill closes (Put in Wallet, swipe, scrim, backgrounding, a grab). Lets the
    /// open chat hand the keyboard back.
    @ObservationIgnored var onCashBillDismissed: (() -> Void)?

    /// Test seam replacing `client.transfer` in `submitDirect` so tests can inspect the exact
    /// transfer parameters (including `intentIDIsSensitive`) at the `Session` boundary.
    @ObservationIgnored var submitTransferOverride: ((
        _ exchangedFiat: ExchangedFiat,
        _ verifiedState: VerifiedState,
        _ owner: AccountCluster,
        _ destination: PublicKey,
        _ destinationOwner: PublicKey?,
        _ chatMetadata: ChatPaymentMetadata?,
        _ rendezvous: PublicKey,
        _ intentIDIsSensitive: Bool
    ) async throws -> Void)?

    /// Whether a `ScanCashOperation` is currently in flight. Used by
    /// `ScanViewModel` to prevent new codes from being registered while
    /// a grab is being processed, avoiding orphaned entries in the
    /// scanned-rendezvous set.
    var isProcessingScan: Bool {
        scanOperation != nil
    }
    
    var hasCoinbaseOnramp: Bool {
        Self.offersCoinbaseOnramp(coinbaseOverride: BetaFlags.shared.coinbaseOverride, userHasCoinbase: userFlags?.hasCoinbase == true)
    }

    /// Whether the Coinbase onramp is offered: the developer's Enable Coinbase override when set,
    /// else the account's Coinbase access.
    static func offersCoinbaseOnramp(coinbaseOverride: Bool?, userHasCoinbase: Bool) -> Bool {
        coinbaseOverride ?? userHasCoinbase
    }

    /// Whether the Coinbase onramp is on, off, or not yet known.
    enum OnrampEligibility: Equatable {
        /// The account's flags haven't been read this session and nothing else decides it, so the
        /// onramp may still turn on. Routing that depends on it waits.
        case loading
        case offered
        case off
    }

    /// The onramp's eligibility, telling "still loading" from "confirmed off". An override or an
    /// account grant already read decides at once; otherwise it's `.loading` until the account's
    /// flags have been fetched once this session.
    static func onrampEligibility(coinbaseOverride: Bool?, userHasCoinbase: Bool, flagsResolved: Bool) -> OnrampEligibility {
        if let coinbaseOverride { return coinbaseOverride ? .offered : .off }
        if userHasCoinbase { return .offered }
        return flagsResolved ? .off : .loading
    }

    var onrampEligibility: OnrampEligibility {
        Self.onrampEligibility(
            coinbaseOverride: BetaFlags.shared.coinbaseOverride,
            userHasCoinbase: userFlags?.hasCoinbase == true,
            flagsResolved: hasFetchedUserFlags
        )
    }

    /// Resolves a loading onramp by fetching the account's flags, as the poller does. Returns
    /// whether eligibility is now known; false when the fetch failed and it is still loading.
    func settleOnrampEligibility() async -> Bool {
        if onrampEligibility == .loading {
            do {
                try await updateUserFlags()
            } catch {
                ErrorReporting.captureError(error)
            }
        }
        return onrampEligibility != .loading
    }

    var hasPreferredOnrampProvider: Bool {
        userFlags?.hasPreferredOnrampProvider == true
    }
    
    /// The balance currency every amount is shown in, with the rates that restate others into it.
    var displayCurrency: DisplayCurrency {
        ratesController.displayCurrency
    }

    /// Every holding's worth added up, in the balance currency.
    ///
    /// Built from each balance's stored ``StoredBalance/usdf`` rather than from
    /// ``StoredBalance/computeExchangedValue(with:)``. The two agree — `usdf` is
    /// the same bonding-curve sell, floored to USDF's six decimals — but the
    /// stored one was computed once when the balance was decoded, while the
    /// computed one re-runs the curve on every read: a `BigDecimal` division at
    /// 50-digit precision and a string round trip across the shared-core bridge,
    /// per bonded token, per call. This property is read from a SwiftUI body
    /// (the chat gate), where that cost lands on the frame.
    var totalBalance: ExchangedFiat {
        let rate = ratesController.rateForBalanceCurrency()

        return updateableBalances.value
            .map { ExchangedFiat(nativeAmount: $0.usdf.converting(to: rate), rate: rate) }
            .total(rate: rate)
    }
    
    /// Every held balance in wallet card-stack order — see
    /// ``StoredBalance/walletOrder(_:_:)``.
    var balances: [StoredBalance] {
        updateableBalances.value.sorted(by: StoredBalance.walletOrder)
    }
    
    func balances(for rate: Rate) -> [ExchangedBalance] {
        balances.compactMap { stored in
            let exchangedFiat = stored.computeExchangedValue(with: rate)

            // Filter out balances with zero fiat value after conversion (except for USDC)
            guard stored.mint == .usdf || exchangedFiat.hasDisplayableValue() else {
                return nil
            }

            return ExchangedBalance(
                stored: stored,
                exchangedFiat: exchangedFiat
            )
        }
    }
    
    /// The holdings a conversion out of `sourceMint` can go into: every balance
    /// ``balances(for:)`` shows, minus the source itself.
    func convertDestinations(from sourceMint: PublicKey, rate: Rate) -> [ExchangedBalance] {
        balances(for: rate).filter { $0.stored.mint != sourceMint }
    }

    /// The balances the wallet shows a card for: every token it holds, and
    /// Dollars only once they are worth showing.
    static func walletCardBalances(from balances: [ExchangedBalance]) -> [ExchangedBalance] {
        balances.filter { $0.stored.mint != .usdf || $0.exchangedFiat.hasDisplayableValue() }
    }

    func balance(for mint: PublicKey) -> StoredBalance? {
        // Avoid the display-ordered sort in `balances` — this is called per
        // SwiftUI body re-eval from amount-entry computed props.
        updateableBalances.value.first { $0.mint == mint }
    }

    /// Whether the server has already listed a token account for `mint`. Balances are
    /// written from `fetchPrimaryAccounts` (zero-quark accounts included) and accounts
    /// are never removed, so a hit means the account exists; a miss only means "not
    /// seen yet" and falls back to the idempotent create-account intent.
    func hasAccount(for mint: PublicKey) -> Bool {
        Self.hasAccount(for: mint, knownMints: updateableBalances.value.map(\.mint))
    }

    nonisolated static func hasAccount(for mint: PublicKey, knownMints: [PublicKey]) -> Bool {
        knownMints.contains(mint)
    }

    /// Locally-cached metadata for any known mint, held or not. Nil when the mint
    /// has never been synced — a swap's counterpart currency may not be a balance.
    func storedMintMetadata(for mint: PublicKey) -> StoredMintMetadata? {
        try? database.getMintMetadata(mint: mint)
    }

    /// The newest `limit` activities across all tokens — the unified feed shown
    /// as the wallet's "Recent Activity" preview.
    func recentActivities(limit: Int) -> [Activity] {
        (try? database.getRecentActivities(limit: limit)) ?? []
    }

    /// The stored activity with this `id` as the feed last reported it, or `nil` when the store has none.
    func storedActivity(id: PublicKey) -> Activity? {
        try? database.getActivity(id: id)
    }

    /// Whether the caller has ever received money from outside their own
    /// holdings — a completed buy, deposit, tip received, or distribution. This
    /// is the wallet onboarding "add money" milestone.
    ///
    /// Money in hand settles it before history is consulted: a balance cannot
    /// exist without having arrived, and the history feed does not always carry
    /// the arrival that put it there — an account holding a balance against an
    /// empty activity table was being told to go add money. History still
    /// answers for the spent case, where the balance is gone but the milestone
    /// must stay met.
    func hasEverAddedMoney() -> Bool {
        if holdsBalance { return true }
        return (try? database.hasEverAddedMoney()) ?? false
    }

    /// Whether any token balance is non-zero. Unlike ``hasGiveableBalance(for:)``
    /// this asks only whether money is held, not whether it can be spent — dust
    /// too small to give away still proves money arrived.
    private var holdsBalance: Bool {
        updateableBalances.value.contains { $0.quarks > 0 }
    }

    /// The mint's bill-customization colors (the `#RRGGBB` palette users pick in
    /// the currency creator), used to paint its token card. Empty when the mint
    /// has no stored metadata or no customization.
    func billColors(for mint: PublicKey) -> [String] {
        guard
            let json = (try? database.getMintMetadata(mint: mint))?.billColors,
            let data = json.data(using: .utf8),
            let colors = try? JSONDecoder().decode([String].self, from: data)
        else {
            return []
        }
        return colors
    }

    /// True when the user has at least one balance with a displayable fiat
    /// value that a give, send, or tip can spend. Skips the sort + allocate that
    /// `balances(for:)` does, so callers gating a presentation pay only the
    /// early-exit predicate cost.
    func hasGiveableBalance(for rate: Rate) -> Bool {
        updateableBalances.value.contains { stored in
            stored.computeExchangedValue(with: rate).hasDisplayableValue()
        }
    }
    
    @ObservationIgnored private let container: Container
    @ObservationIgnored private let client: Client
    @ObservationIgnored private let flipClient: FlipClient
    @ObservationIgnored private let ratesController: RatesController
    @ObservationIgnored private let historyController: HistoryController
    @ObservationIgnored private let database: Database

    /// Cash links whose claim has settled on this device — see ``CashLinkClaimLog``. Held here
    /// because ``receiveCashLink`` is the only writer; a chat transcript reads it to re-ask for the
    /// card it is still drawing as claimable.
    @ObservationIgnored let cashLinkClaims = CashLinkClaimLog()

    @ObservationIgnored private var poller: Poller?

    /// Whether the balance, limits and flags poller is running.
    var isPolling: Bool { poller != nil }

    @ObservationIgnored private var scanOperation: ScanCashOperation?
    @ObservationIgnored private var sendOperation: SendCashOperation?

    /// Buffered toasts waiting to be displayed. Observation is ignored because
    /// the queue is an internal detail — only the published ``toast`` property
    /// drives UI updates.
    @ObservationIgnored private var toastQueue = ToastQueue()

    private var updateableBalances: Updateable<[StoredBalance]>!
    private var updateableLimits: Updateable<Limits?>!

    @ObservationIgnored private var balanceObserver: ((_ holdings: [(mint: PublicKey, quarks: UInt64)]) -> Void)?
    @ObservationIgnored private var serverBalanceObserver: ((_ startedAt: Date, _ holdings: [(mint: PublicKey, quarks: UInt64)]) -> Void)?

    /// Calls `observer` with every stored balance's mint and raw quarks, now and after every balance update.
    func observeBalances(_ observer: @escaping (_ holdings: [(mint: PublicKey, quarks: UInt64)]) -> Void) {
        balanceObserver = observer
        observer(storedHoldings)
    }

    /// Calls `observer` after each balance load from the server, with when the load began and the
    /// balances it read.
    func observeServerBalanceLoads(_ observer: @escaping (_ startedAt: Date, _ holdings: [(mint: PublicKey, quarks: UInt64)]) -> Void) {
        serverBalanceObserver = observer
    }

    private var storedHoldings: [(mint: PublicKey, quarks: UInt64)] {
        updateableBalances.value.map { (mint: $0.mint, quarks: $0.quarks) }
    }

    // MARK: - Init -

    /// `rebuiltUnits` are the store units this launch's open rebuilt empty.
    init(container: Container, historyController: HistoryController, ratesController: RatesController, database: Database, keyAccount: KeyAccount, owner: AccountCluster, userID: UserID, rebuiltUnits: Set<StoreUnit> = []) {
        self.phoneLinkedEvent  = PhoneLinkedEvent(profileRebuilt: rebuiltUnits.contains(.profile))
        self.container         = container
        self.client            = container.client
        self.flipClient        = container.flipClient
        self.ratesController   = ratesController
        self.historyController = historyController
        self.database          = database
        self.keyAccount        = keyAccount
        self.owner             = owner
        self.userID            = userID

        self.updateableBalances = Updateable { [weak self] in
            (try? self?.database.getBalances()) ?? []
        } didSet: { [weak self] in
            self?.ensureValidTokenSelection()
            self?.updateStreamingMints()
            if let self { self.balanceObserver?(self.storedHoldings) }
        }

        self.updateableLimits = Updateable { [weak self] in
            try? self?.database.getLimits()
        }

        ensureValidTokenSelection()

        registerPoller()
        startStreaming()

        profile   = try? database.getProfile()
        userFlags = try? database.getUserFlags()
        if let profile {
            container.accountManager.cacheProfile(profile, ownerPublicKey: keyAccount.ownerPublicKey)
        }

        // User flags are fetched by the poller (`fetchUserFlagsIfNeeded`).
        startInitialFetches()

        observeBalanceCurrencyChanges()
    }

    /// Skipped under unit tests, which would otherwise send these to mainnet.
    private func startInitialFetches() {
        guard !Container.isRunningUnitTests else { return }
        Task {
            do { try await updateProfile() }
            catch { logger.error("Failed to fetch profile", metadata: ["error": "\(error)"]) }
        }

        Task {
            await syncUserPreferences()
        }
    }

    /// Skipped under unit tests so seeded `VerifiedProtoService` data isn't
    /// raced by a live stream delivery.
    private func startStreaming() {
        guard !Container.isRunningUnitTests else { return }
        let mints = balances.filter { $0.quarks > 0 }.map { $0.mint }
        ratesController.startStreaming(mints: mints)
    }
    
    /// Whether ``prepareForLogout()`` has run, so work still holding this session must not send
    /// on its behalf.
    nonisolated var isLoggedOut: Bool { signedOut.withLock { $0 } }

    /// Never goes back to false: the same account signing in again gets another session. Behind a
    /// lock because a payment's callbacks read it off the main actor.
    @ObservationIgnored nonisolated private let signedOut = OSAllocatedUnfairLock(initialState: false)

    /// Whether a swap may still be funded, read right before each message that funds it. Always for a
    /// payment that goes on `evenAfterLogout`; otherwise only until ``prepareForLogout()``, so an
    /// account that signed out while its swap was created pays nothing.
    ///
    /// - Parameter mayFund: What else must allow it, or nil for nothing else. Asked last, since asking
    ///   can record that the funding may be signed.
    nonisolated private func fundingGate(evenAfterLogout: Bool, and mayFund: (@Sendable () -> Bool)? = nil) -> @Sendable () -> Bool {
        { [signedOut] in
            guard evenAfterLogout || !signedOut.withLock({ $0 }) else { return false }
            return mayFund?() ?? true
        }
    }

    /// Throws once the account signed out, so a Withdraw v2 read neither goes on nor stores what it
    /// read. `evenAfterLogout` keeps a refresh every screen shares as it was.
    nonisolated private func checkSignedIn(evenAfterLogout: Bool) throws {
        guard evenAfterLogout || !isLoggedOut else { throw WithdrawTransportError.signedOut }
    }

    func prepareForLogout() {
        signedOut.withLock { $0 = true }
        keptWithdrawal?.stop()
        keptWithdrawal = nil
        ratesController.prepareForLogout()
    }

    // MARK: - Withdraw v2 -

    @ObservationIgnored private var keptWithdrawal: WithdrawSubmissionCoordinator?

    /// The account's one Withdraw v2 coordinator. Kept here, not by its screens, so a withdrawal
    /// keeps running after they close, until ``prepareForLogout()``.
    var withdrawal: WithdrawSubmissionCoordinator {
        if let keptWithdrawal { return keptWithdrawal }
        let coordinator = SessionWithdrawTransport.coordinator(session: self, ratesController: ratesController, calls: withdrawCalls)
        if isLoggedOut {
            coordinator.stop()
        } else {
            keptWithdrawal = coordinator
        }
        return coordinator
    }
    
    // MARK: - Token Selection -
    
    /// Ensures that a valid token is selected in the TokenController
    /// If the currently selected token doesn't exist in balances or is nil,
    /// it will automatically select the highest balance token
    private func ensureValidTokenSelection() {
        let currentBalances = balances

        // If no balances, nothing to select
        guard !currentBalances.isEmpty else {
            return
        }

        // Check if current selection is valid
        if let selectedTokenMint = ratesController.selectedTokenMint {
            let isValid = currentBalances.contains { $0.mint == selectedTokenMint }
            if isValid {
                return // Current selection is valid
            }
        }

        // No valid selection, default to highest balance (first in sorted list)
        if let highestBalance = currentBalances.first {
            ratesController.selectToken(highestBalance.mint, source: .automatic)
        }
    }

    /// Updates the streaming subscription with the current balance mints
    private func updateStreamingMints() {
        let mints = balances.filter { $0.quarks > 0 }.map { $0.mint }
        ratesController.updateSubscribedMints(mints)
    }
    
    // MARK: - Info -
    
    /// The community of the currency launched as `mint`, with its ranked top-holder chats.
    func fetchCommunity(mint: PublicKey) async throws -> Community {
        try await flipClient.fetchCommunity(mint: mint, owner: ownerKeyPair)
    }

    func updateProfile() async throws {
        let fetched = try await Task.retry(
            maxAttempts: 3,
            delay: .milliseconds(500),
            shouldRetry: { (error: any Swift.Error) in (error as? ErrorFetchProfile)?.isRetryable == true }
        ) {
            try await flipClient.fetchProfile(userID: userID, owner: ownerKeyPair)
        }

        // A changed or removed phone number must be re-linked for payment, so drop
        // the per-session claim whenever the number differs from the one we linked.
        if profile?.phone?.e164 != fetched.phone?.e164 {
            hasLinkedPhoneForPayment = false
        }

        // Fires once when a number first appears on the persisted profile; the
        // DB-hydrated profile means a relaunch with the same number won't re-fire.
        let didLinkPhone = phoneLinkedEvent.shouldReport(fetched: fetched, stored: profile)

        profile = fetched
        try? database.insertProfile(fetched)
        container.accountManager.cacheProfile(fetched, ownerPublicKey: keyAccount.ownerPublicKey)
        Task { await linkPhoneForPaymentIfNeeded() }

        if didLinkPhone {
            Analytics.phoneNumberLinked()
        }
    }

    // MARK: - User Profile Cache -

    /// The cached profile for another user, or `nil` when it hasn't been fetched
    /// yet. The signed-in user's own profile is `self.profile`.
    func cachedUserProfile(for userID: UserID) -> Profile? {
        try? database.getUserProfile(userID: userID)
    }

    /// Cache another user's fetched profile for later reuse (best-effort, mirrors
    /// the own-profile persistence in `updateProfile()`).
    func cacheUserProfile(_ profile: Profile, for userID: UserID) {
        try? database.upsertUserProfile(profile, userID: userID)
    }

    func unlinkProfile() async throws {
        if let profile {
            if let email = profile.email {
                try await flipClient.unlinkEmail(
                    email: email,
                    owner: ownerKeyPair
                )
            }
            
            if let phone = profile.phone {
                try await flipClient.unlinkPhone(
                    phone: phone.e164,
                    owner: ownerKeyPair
                )
            }
        }
        
        try await updateProfile()
    }
    
    func updateUserFlags() async throws {
        try await refreshUserFlags(evenAfterLogout: true)
        hasFetchedUserFlags = true
        Task { await linkPhoneForPaymentIfNeeded() }
    }

    /// Fetches and stores the user flags, and returns them. Unlike ``updateUserFlags()`` it links no
    /// phone, so a payment can read the current fees without side effects.
    @discardableResult
    func refreshUserFlags() async throws -> UserFlags {
        try await refreshUserFlags(evenAfterLogout: false)
    }

    @discardableResult
    private func refreshUserFlags(evenAfterLogout: Bool) async throws -> UserFlags {
        let fetched = try await Task.retry(
            maxAttempts: 3,
            delay: .milliseconds(500),
            shouldRetry: { (error: any Swift.Error) in (error as? ErrorFetchUserFlags)?.isRetryable == true }
        ) {
            try checkSignedIn(evenAfterLogout: evenAfterLogout)
            return try await flipClient.fetchUserFlags(userID: userID, owner: ownerKeyPair)
        }
        try checkSignedIn(evenAfterLogout: evenAfterLogout)

        userFlags = fetched
        try? database.insertUserFlags(fetched)
        return fetched
    }

    /// Links an already-verified phone for payment once per session. Best-effort; server-idempotent.
    private func linkPhoneForPaymentIfNeeded() async {
        guard let phone = profile?.phone,
              !hasLinkedPhoneForPayment else { return }
        // Claim before the await so two concurrent callers can't double-fire; released on failure below.
        hasLinkedPhoneForPayment = true
        do {
            try await Task.retry(maxAttempts: 3, delay: .milliseconds(500)) {
                try await flipClient.linkForPayment(phone: phone.e164, owner: ownerKeyPair)
            }
        } catch is CancellationError {
            hasLinkedPhoneForPayment = false
        } catch {
            hasLinkedPhoneForPayment = false
            ErrorReporting.captureError(error)
        }
    }

    // MARK: - Settings Sync -

    /// Syncs user locale and region preferences to the server.
    /// Fire-and-forget — best-effort server hints.
    func syncUserPreferences() async {
        try? await flipClient.updateSettings(
            locale: Locale.current.identifier(.bcp47),
            region: ratesController.balanceCurrency.rawValue,
            owner: ownerKeyPair
        )
    }

    /// Observes `balanceCurrency` changes on `RatesController` and
    /// syncs the updated region to the server. Re-registers after
    /// each change since `withObservationTracking` is one-shot.
    private func observeBalanceCurrencyChanges() {
        withObservationTracking {
            _ = ratesController.balanceCurrency
        } onChange: { [weak self] in
            Task { @MainActor [weak self] in
                await self?.syncUserPreferences()
                self?.observeBalanceCurrencyChanges()
            }
        }
    }

    // MARK: - Login -
    
    func attemptLogin(with mnemonic: MnemonicPhrase, completion: @escaping () async throws -> Void) {
        dialogItem = .alert(
            title: "Log In?",
            subtitle: "You're already logged into an account. Please ensure you have saved your Access Key before proceeding. Would you like to logout and login with a new account?"
        ) {
            .destructive("Log Out & Log In") {
                Task {
                    try await completion()
                }
            };
            .cancel()
        }
    }
    
    // MARK: - Lifecycle -
    
    func didBecomeActive() {
        // Re-arm the poller `didEnterBackground` stopped. Guarded because scenePhase → active
        // fires repeatedly — including once at launch, after `init` has already registered it.
        if poller == nil {
            registerPoller()
        }

        ratesController.ensureStreamConnected()
        // Anything that landed while backgrounded — a tip received, a deposit
        // that settled — is only in the local DB once history is pulled, and
        // the balance poller does not pull it. Nothing else re-syncs on
        // foreground, so the activity feed would stay stale until the next
        // transaction of the user's own.
        historyController.sync()
    }

    func didEnterBackground() {
        // If the sendOperation is ignoring stream, it's likely
        // presenting a share sheet or in some way mid-process
        // so we don't want to dismiss the bill from under it
        if let sendOperation, !sendOperation.ignoresStream {
            dismissCashBill(style: .slide)
        }

        // Stop the poller before anything else gets a chance to start another tick. Every tick
        // writes the App Group store, and a write still in flight when iOS suspends us is a
        // `0xdead10cc` kill. This only stops new ticks; `drainPoller()` waits for the current one.
        poller?.cancel()

        // Drop the live rate/reserve stream — nothing consumes it in the
        // background and iOS suspends the socket anyway. `didBecomeActive`
        // re-establishes it on return, keeping the lifecycle symmetric and
        // avoiding reconnect churn during the grace window.
        ratesController.stopStreaming()
    }

    /// Waits for a poller tick that was already running when ``didEnterBackground()`` cancelled it.
    ///
    /// Call inside a background-task assertion, before closing the store: cancellation cannot
    /// interrupt the tick, because the limits fetch ignores it and no suspension point separates
    /// that fetch's return from the synchronous write that follows.
    func drainPoller() async {
        await poller?.waitUntilFinished()
        poller = nil
    }
    
    // MARK: - Balance -
    
    
    func hasSufficientFunds(for exchangedFiat: ExchangedFiat) -> SufficientFundsResult {
        guard exchangedFiat.onChainAmount.quarks > 0 else {
            return .insufficient(shortfall: nil)
        }

        guard let balance = balance(for: exchangedFiat.mint) else {
            return .insufficient(shortfall: nil)
        }

        // Value the balance at the REQUESTED amount's rate, not the live cache.
        // Pinned-rate callers (the buy confirmation) would otherwise compare —
        // and `subtracting` — across two different rates: a rule-4 violation
        // that trips ExchangedFiat's same-rate precondition when the live rate
        // drifts after the pin. Live-rate callers are unaffected (same rate).
        let exchangedBalance = balance.computeExchangedValue(with: exchangedFiat.currencyRate)

        if exchangedFiat.onChainAmount <= exchangedBalance.onChainAmount {
            // Sufficient funds - send the requested amount
            return .sufficient(amountToSend: exchangedFiat)
        } else {
            let deltaToBalanceInFiat = abs(exchangedBalance.nativeAmount.value - exchangedFiat.nativeAmount.value)

            // Calculate tolerance as half the smallest denomination for this currency
            // USD (2 decimals): 0.01 / 2 = 0.005 (half a penny)
            // JPY (0 decimals): 1.0 / 2 = 0.5 (half a yen)
            // BHD (3 decimals): 0.001 / 2 = 0.0005 (half a fils)
            let decimals = exchangedFiat.nativeAmount.currency.maximumFractionDigits
            let smallestDenomination = pow(10.0, -Double(decimals))
            let tolerance = smallestDenomination / 2.0

            // If the amount being sent is within half the smallest denomination,
            // we'll consider it sufficient. Only applies to max sends.
            // Return the balance amount so the caller sends the
            // actual balance instead of the requested amount.
            if deltaToBalanceInFiat <= Decimal(tolerance) {
                logger.info("Attempt max send, within error tolerance")
                return .sufficient(amountToSend: exchangedBalance)
            } else {
                return .insufficient(shortfall: exchangedFiat.subtracting(exchangedBalance))
            }
        }
    }
    
    // MARK: - Poller -

    /// Skipped under unit tests: every test `Session` is wired to real mainnet clients.
    private func registerPoller() {
        guard !Container.isRunningUnitTests else { return }
        poller = Poller(seconds: 10, fireImmediately: true) { [weak self] in
            guard let self else { return }
            // Each fetch is independent, so they run together and a failure doesn't hold up the
            // others. All three finish before the tick does, which `drainPoller()` relies on.
            async let flags: Void? = try? fetchUserFlagsIfNeeded()
            async let limits: Void? = try? fetchLimitsIfNeeded()
            async let balance: Void? = try? fetchBalance()
            _ = await (flags, limits, balance)
        }
    }

    /// Fetches user flags until the first success of the session, so flags that
    /// failed to load at launch — or hydrated stale from the database — self-heal
    /// on the poller cadence. Flags carry server-pinned launch/withdrawal fees;
    /// stale or missing values submit amounts the server rejects.
    private func fetchUserFlagsIfNeeded() async throws {
        guard !hasFetchedUserFlags else { return }
        try await updateUserFlags()
    }
    
    // MARK: - Limits -
    
    private func fetchLimitsIfNeeded() async throws {
        if limits == nil || limits?.isStale == true {
            if limits != nil {
                logger.info("Limits stale, refreshing")
            }
            try await fetchLimits()
        }
    }
    
    private func fetchLimits() async throws {
        let fetchedLimits = try await client.fetchTransactionLimits(
            owner: ownerKeyPair,
            since: .todayAtMidnight()
        )

        database.transaction { database in
            try? database.insertLimits(fetchedLimits)
        }

        if let usdLimit = fetchedLimits.sendLimitFor(currency: .usd) {
            logger.info("Limits updated", metadata: [
                "usd_max_per_tx": "\(usdLimit.maxPerTransaction.value)",
                "usd_next_tx": "\(usdLimit.nextTransaction.value)",
                "usd_max_per_day": "\(usdLimit.maxPerDay.value)",
            ])
        }
    }
    
    private func updateLimits() {
        Task {
            try await fetchLimits()
        }
    }
    
    // MARK: - Balance -
    
    /// Reads the primary accounts and their mints from the server and stores the balances.
    func fetchBalance() async throws {
        _ = try await fetchHoldings(evenAfterLogout: true)
    }

    /// Fetches and stores the balances as ``fetchBalance()`` does, and returns the quarks the server
    /// answered for each mint, so a caller can tell whether `balances` shows that same answer.
    /// Throws without storing them once the account signed out.
    func fetchHoldings() async throws -> [PublicKey: UInt64] {
        try await fetchHoldings(evenAfterLogout: false)
    }

    private func fetchHoldings(evenAfterLogout: Bool) async throws -> [PublicKey: UInt64] {
        let now = Date.now
        
        let accounts = try await client.fetchPrimaryAccounts(owner: ownerKeyPair)
        return try await storeHoldings(accounts, at: now, evenAfterLogout: evenAfterLogout)
    }

    /// Reads every primary account from the server without storing it, and throws when the server
    /// lists one that can't be read.
    func fetchEveryPrimaryAccount() async throws -> [AccountInfo] {
        try await client.fetchEveryPrimaryAccount(owner: ownerKeyPair)
    }

    /// Stores the mints and balances of `accounts`, which a read started at `now` answered, and
    /// returns the quarks answered for each mint. Throws without storing them once the account
    /// signed out.
    func storeHoldings(_ accounts: [AccountInfo], at now: Date) async throws -> [PublicKey: UInt64] {
        try await storeHoldings(accounts, at: now, evenAfterLogout: false)
    }

    private func storeHoldings(_ accounts: [AccountInfo], at now: Date, evenAfterLogout: Bool) async throws -> [PublicKey: UInt64] {
        try checkSignedIn(evenAfterLogout: evenAfterLogout)
        let mints        = Set(accounts.map { $0.mint })
        let mintMetadata = try await client.fetchMints(mints: Array(mints))
        try checkSignedIn(evenAfterLogout: evenAfterLogout)
        
        // Insert mints before balances, while the
        // insertion itself isn't order dependant,
        // fetching balanaces requires an up-to-date
        // mints table. No transaction necessary here
        // since balances will trigger any update.
        try database.insert(
            mints: mintMetadata.map { $0.value },
            date: now
        )

        storeBalances(accounts, at: now)
        serverBalanceObserver?(now, accounts.map { (mint: $0.mint, quarks: $0.quarks) })
        return Dictionary(accounts.map { ($0.mint, $0.quarks) }, uniquingKeysWith: { $1 })
    }

    /// Writes `accounts`' balances and reads them back, so `balances` shows them as soon as this
    /// returns.
    func storeBalances(_ accounts: [AccountInfo], at date: Date) {
        // Insert all the database in a single
        // atomic operation after the mints
        database.transaction { database in
            accounts.forEach { account in
                try? database.insertBalance(
                    quarks: account.quarks,
                    mint: account.mint,
                    costBasis: account.usdCostBasis,
                    date: date
                )
            }
        }
        // A caller that plans from `balances` right after a fetch would otherwise read the
        // previous values until the `.databaseDidChange` hop runs.
        updateableBalances.refresh()
    }
    
    func updateBalance() {
        Task {
            do {
                try await fetchBalance()
            } catch {
                logger.error("Balance fetch failed", metadata: ["error": "\(error)"])
            }
        }
    }

    func updatePostTransaction() {
        logger.info("Post-transaction update triggered")
        updateBalance()
        updateLimits()
        historyController.sync()
    }
    
    /// Polls a swap this session submitted until it is terminal or the budget is spent.
    func pollSwapState(swapId: SwapId, maxAttempts: Int, interval: Duration) async throws -> SwapMetadata {
        try await client.pollSwapState(swapId: swapId, owner: ownerKeyPair, maxAttempts: maxAttempts, pollInterval: interval)
    }

    /// The state of a swap this session submitted, or nil when the server has no swap under `swapId`.
    func swapState(swapId: SwapId) async throws -> SwapState? {
        try await swapMetadata(swapId: swapId)?.state
    }

    /// The server's record of a swap this session submitted, or nil when it has none under `swapId`.
    func swapMetadata(swapId: SwapId) async throws -> SwapMetadata? {
        do {
            return try await client.fetchSwapMetadata(swapId: swapId, owner: ownerKeyPair)
        } catch ErrorGetSwap.notFound {
            return nil
        }
    }

    /// The swaps this session's owner started that wait on their funding (GetPendingSwaps), without
    /// any that can't be read.
    func pendingSwaps() async throws -> [SwapMetadata] {
        try await client.fetchPendingSwaps(owner: ownerKeyPair)
    }

    /// Every swap this session's owner started that waits on its funding. Throws when any can't be
    /// read, so a caller never takes the list as clear of a swap it couldn't tell.
    func everyPendingSwap() async throws -> [SwapMetadata] {
        try await client.fetchEveryPendingSwap(owner: ownerKeyPair)
    }

    /// Funds a swap the server holds in CREATED, under the funding intent id the server recorded and
    /// for the `quarks` of `fromMint` it recorded (the swap amount plus its fee). StartSwap is not
    /// called again, so the swap can't pick up a second funding intent.
    func fundCreatedSwap(
        swapId: SwapId,
        fundingIntentID: PublicKey,
        quarks: UInt64,
        from fromMint: PublicKey,
        to toMint: PublicKey,
        verifiedState: VerifiedState
    ) async throws {
        try assertFresh(verifiedState, operation: "fundCreatedSwap", currency: verifiedState.rate.currency, mint: fromMint)

        guard fromMint == .usdf || verifiedState.supplyFromBonding != nil else {
            throw Error.missingSupply
        }

        // Priced from the recorded quarks, so the intent moves exactly what the swap expects.
        let amount = ExchangedFiat.compute(
            onChainAmount: TokenAmount(quarks: quarks, mint: fromMint),
            rate: verifiedState.rate,
            supplyQuarks: verifiedState.supplyFromBonding
        )
        try await fundCreated(
            swapId: swapId, fundingIntentID: fundingIntentID, amount: amount, to: toMint, verifiedState: verifiedState, through: client
        )
    }

    /// Funds a swap a Withdraw v2 attempt left in CREATED, as ``fundCreatedSwap(swapId:fundingIntentID:quarks:from:to:verifiedState:)``
    /// does, but at exactly `amount`: the one the withdrawal checked against what was approved.
    /// Pricing its quarks again here can give a value nobody checked.
    ///
    /// - Parameter amount: The recorded quarks at what they are worth under `verifiedState`.
    /// - Parameter mayFund: What else must allow the funding, read as in ``fundingGate(evenAfterLogout:and:)``.
    func fundCreatedWithdrawal(
        swapId: SwapId,
        fundingIntentID: PublicKey,
        amount: ExchangedFiat,
        to toMint: PublicKey,
        verifiedState: VerifiedState,
        mayFund: (@Sendable () -> Bool)? = nil
    ) async throws {
        try await fundCreatedWithdrawal(
            swapId: swapId, fundingIntentID: fundingIntentID, amount: amount, to: toMint, verifiedState: verifiedState,
            mayFund: mayFund, through: client
        )
    }

    /// ``fundCreatedWithdrawal(swapId:fundingIntentID:amount:to:verifiedState:mayFund:)`` with the client
    /// that signs and submits it given, so a test can read what the session hands over.
    func fundCreatedWithdrawal(
        swapId: SwapId,
        fundingIntentID: PublicKey,
        amount: ExchangedFiat,
        to toMint: PublicKey,
        verifiedState: VerifiedState,
        mayFund: (@Sendable () -> Bool)? = nil,
        through funder: some CreatedSwapFunder
    ) async throws {
        try assertFresh(verifiedState, operation: "fundCreatedWithdrawal", currency: amount.currencyRate.currency, mint: amount.mint)

        guard amount.mint == .usdf || verifiedState.supplyFromBonding != nil else {
            throw Error.missingSupply
        }
        // The amount and the proof sent with it must state the same rate.
        guard amount.currencyRate == verifiedState.rate, amount.onChainAmount.quarks > 0, amount.nativeAmount.value > 0 else {
            throw Error.invalidAmount
        }
        try await fundCreated(
            swapId: swapId, fundingIntentID: fundingIntentID, amount: amount, to: toMint, verifiedState: verifiedState,
            maxProofAge: WithdrawAuthorization.maxProofAge, mayFund: mayFund, through: funder
        )
    }

    /// Hands `funder` the funding of a created swap, at `amount` as given.
    ///
    /// - Parameter maxProofAge: The oldest `verifiedState` may be once the mints are read, or nil to
    ///   leave that to the caller. When given, signing out also stops the funding.
    /// - Parameter mayFund: What else must allow the funding, or nil for nothing else.
    private func fundCreated(
        swapId: SwapId,
        fundingIntentID: PublicKey,
        amount: ExchangedFiat,
        to toMint: PublicKey,
        verifiedState: VerifiedState,
        maxProofAge: TimeInterval? = nil,
        mayFund: (@Sendable () -> Bool)? = nil,
        through funder: some CreatedSwapFunder
    ) async throws {
        let fromMint = amount.mint

        // Dollars sides use the built-in USDF metadata, as `buy` and `sell` do. A
        // Withdraw v2 send swaps USDF to USDC, which also has built-in metadata.
        let fromToken: MintMetadata = fromMint == .usdf ? .usdf : try await fetchMintMetadata(mint: fromMint).metadata
        let toToken: MintMetadata
        switch toMint {
        case .usdf: toToken = .usdf
        case .usdc: toToken = .usdc
        default:    toToken = try await fetchMintMetadata(mint: toMint).metadata
        }

        let sourceCluster: AccountCluster
        if fromMint == .usdf {
            sourceCluster = owner
        } else {
            guard let vmAuthority = fromToken.vmMetadata?.authority else {
                throw Error.vmMetadataMissing
            }
            sourceCluster = owner.use(mint: fromMint, timeAuthority: vmAuthority)
        }
        if let maxProofAge {
            try checkAge(of: verifiedState, within: maxProofAge)
            // The account can sign out while the mint is read.
            guard !isLoggedOut else { throw WithdrawTransportError.signedOut }
        }

        logger.info("funding created swap", metadata: [
            "swapId": "\(swapId.publicKey.base58)",
            "fromSymbol": "\(fromToken.symbol)",
            "toSymbol": "\(toToken.symbol)"
        ])

        try await funder.fundSwap(
            swapId: swapId,
            fundingIntentID: fundingIntentID,
            amount: amount,
            verifiedState: verifiedState,
            fromMint: fromToken,
            toMint: toToken,
            sourceCluster: sourceCluster,
            mayFund: fundingGate(evenAfterLogout: maxProofAge == nil, and: mayFund)
        )
    }

    func fetchMintMetadata(mint: PublicKey) async throws -> StoredMintMetadata {
        if let metadata = try database.getMintMetadata(mint: mint) {
            return metadata
        } else {
            return try await refreshMintMetadata(mint: mint, evenAfterLogout: true)
        }
    }

    /// Fetches and stores `mint`'s metadata even when it is already stored, for terms a payment must
    /// not take from the cache. Throws without storing it once the account signed out.
    func refreshMintMetadata(mint: PublicKey) async throws -> StoredMintMetadata {
        try await refreshMintMetadata(mint: mint, evenAfterLogout: false)
    }

    private func refreshMintMetadata(mint: PublicKey, evenAfterLogout: Bool) async throws -> StoredMintMetadata {
        let mints = try await client.fetchMints(mints: [mint])
        try checkSignedIn(evenAfterLogout: evenAfterLogout)
        guard let mintMetadata = mints[mint] else {
            throw Error.mintNotFound
        }

        try database.insert(mints: [mintMetadata], date: .now)
        guard let stored = try database.getMintMetadata(mint: mint) else {
            throw Error.mintNotFound
        }
        return stored
    }
    
    // MARK: - Toast -

    /// Enqueues a toast and kicks off consumption if no toast is currently visible.
    private func show(toast: Toast) {
        enqueue(toast: toast)
        if self.toast == nil {
            consumeToast()
        }
    }

    /// Adds a toast to the queue without triggering consumption.
    ///
    /// Preferred over ``show(toast:)`` when consumption will be triggered
    /// externally (e.g. after a bill is dismissed via ``dismissCashBill``).
    private func enqueue(toast: Toast) {
        toastQueue.insert(toast)
    }

    /// Pops the next toast from the queue and displays it for 3 seconds.
    ///
    /// Consumption is deferred while a bill is on screen — ``dismissCashBill``
    /// calls this method once the bill is cleared so queued toasts resume.
    /// After each toast, a 1-second gap separates consecutive notifications.
    private func consumeToast() {
        guard toastQueue.hasToasts else {
            return
        }
        
        Task {
            // Wait for bill animation to finish
            // before showing the toast
            try await Task.delay(milliseconds: 500)
            
            // Ensure that there's no bills showing
            // otherwise we'll wait for dismissBill
            // to consume the toast
            guard !isShowingBill else {
                logger.debug("Bill showing, waiting for toasts to resume...")
                return
            }
            
            guard toastQueue.hasToasts else {
                return
            }
            
            toast = toastQueue.pop()
            
            try await Task.delay(seconds: 3)
            toast = nil
            
            if toastQueue.hasToasts {
                try await Task.delay(milliseconds: 1000)
                consumeToast()
            }
        }
    }
    
    // MARK: - Swaps -

    /// Buys `mint` from USDF reserves. `amount` is the net purchase; `feeAmount`,
    /// when non-nil, is the USDF fee added on top (the debit is `amount + feeAmount`)
    /// and split off on-chain to the server's fee destination.
    @discardableResult
    func buy(amount: ExchangedFiat, feeAmount: ExchangedFiat? = nil, verifiedState: VerifiedState, of mint: PublicKey) async throws -> SwapId {
        try await buy(amount: amount, feeAmount: feeAmount, verifiedState: verifiedState, of: mint, swapId: .generate())
    }

    /// Buys `mint` with Dollars under a swap id and funding intent id the caller chose, so a retry can
    /// look the swap up by its id and start it again under the same funding intent.
    func buy(amount: ExchangedFiat, feeAmount: ExchangedFiat?, verifiedState: VerifiedState, of mint: PublicKey, swapId: SwapId, fundingIntentID: PublicKey = KeyPair.generate()!.publicKey) async throws -> SwapId {
        try assertFresh(verifiedState, operation: "buy", currency: amount.nativeAmount.currency, mint: amount.mint)

        let token = try await fetchMintMetadata(mint: mint)

        logger.info("buying", metadata: [
            "amount": "\(amount.nativeAmount.formatted())",
            "feeAmount": "\(feeAmount?.nativeAmount.formatted() ?? "0")",
            "symbol": "\(token.symbol)"
        ])

        return try await client.buy(amount: amount, feeAmount: feeAmount, verifiedState: verifiedState, of: token.metadata, owner: owner, destinationAccountExists: hasAccount(for: mint), swapId: swapId, fundingIntentID: fundingIntentID)
    }

    /// Buys `mint` paying with another launchpad currency. `amount` is denominated
    /// in the payment token and is the gross debit — the payment pool's sell fee
    /// is implicit in the swap.
    @discardableResult
    func buy(amount: ExchangedFiat, with paymentMint: PublicKey, verifiedState: VerifiedState, of mint: PublicKey, swapId: SwapId = .generate(), fundingIntentID: PublicKey = KeyPair.generate()!.publicKey) async throws -> SwapId {
        try assertFresh(verifiedState, operation: "buyWithCurrency", currency: amount.nativeAmount.currency, mint: paymentMint)

        guard let supply = verifiedState.supplyFromBonding else {
            throw Error.missingSupply
        }

        let paymentToken = try await fetchMintMetadata(mint: paymentMint)
        let token = try await fetchMintMetadata(mint: mint)

        // Cap to the on-chain balance when rounding pushed quarks above it —
        // the confirmation gate should have prevented this (sell parity).
        let amountForIntent: ExchangedFiat
        if let balance = balance(for: paymentMint), amount.onChainAmount.quarks > balance.quarks {
            logger.error("Buy-with-currency workaround branch fired — gating should have prevented this", metadata: [
                "amountQuarks": "\(amount.onChainAmount.quarks)",
                "balanceQuarks": "\(balance.quarks)",
                "paymentMint": "\(paymentMint.base58)",
            ])
            amountForIntent = ExchangedFiat.compute(
                onChainAmount: TokenAmount(quarks: balance.quarks, mint: paymentMint),
                rate: verifiedState.rate,
                supplyQuarks: supply
            )
        } else {
            amountForIntent = amount
        }

        logger.info("buying with currency", metadata: [
            "amount": "\(amountForIntent.nativeAmount.formatted())",
            "paymentSymbol": "\(paymentToken.symbol)",
            "symbol": "\(token.symbol)"
        ])

        return try await client.buy(amount: amountForIntent, with: paymentToken.metadata, verifiedState: verifiedState, of: token.metadata, owner: owner, destinationAccountExists: hasAccount(for: mint), swapId: swapId, fundingIntentID: fundingIntentID)
    }

    @discardableResult
    func launchCurrency(
        name: String,
        description: String,
        billColors: [String],
        icon: Data,
        nameAttestation: ModerationAttestation,
        descriptionAttestation: ModerationAttestation,
        iconAttestation: ModerationAttestation
    ) async throws -> PublicKey {
        logger.info("Launching currency")

        let mint = try await client.launch(
            name: name,
            description: description,
            billColors: billColors,
            icon: icon,
            nameAttestation: nameAttestation,
            descriptionAttestation: descriptionAttestation,
            iconAttestation: iconAttestation,
            owner: ownerKeyPair
        )

        logger.info("Currency launched", metadata: ["mint": "\(mint.base58)"])
        return mint
    }

    @discardableResult
    func buyNewCurrency(
        amount: ExchangedFiat,
        feeAmount: ExchangedFiat,
        verifiedState: VerifiedState,
        mint: PublicKey,
        swapId: SwapId = .generate()
    ) async throws -> SwapId {
        // The server rejects a zero SwapAmount; reject it here so a missing-flags
        // $0 launch never reaches the wire.
        guard amount.onChainAmount.quarks > 0 else {
            throw Error.invalidAmount
        }

        try assertFresh(verifiedState, operation: "buyNewCurrency", currency: amount.nativeAmount.currency, mint: amount.mint)

        logger.info("Buying new currency", metadata: [
            "amount": "\(amount.nativeAmount.formatted())",
            "feeAmount": "\(feeAmount.nativeAmount.formatted())",
            "mint": "\(mint.base58)",
            "swapId": "\(swapId.publicKey.base58)"
        ])

        // Intentionally no fetchMintMetadata: a freshly-launched currency isn't
        // yet in the local DB, and in dry-run mode the server doesn't surface it
        // via fetchMints either. The new-currency swap path in SwapService skips
        // VM/launchpad metadata validation, and SwapInstructionBuilder derives
        // every account from the ReserveNewCurrencyServerParameter, so the mint
        // PublicKey is all we need.
        let metadata = try await client.buyNewCurrency(
            swapId: swapId,
            amount: amount,
            feeAmount: feeAmount,
            verifiedState: verifiedState,
            mint: mint,
            owner: owner
        )

        logger.info("New currency buy completed", metadata: [
            "swapId": "\(metadata.swapId.publicKey.base58)",
            "state": "\(metadata.state)"
        ])

        updatePostTransaction()
        return metadata.swapId
    }

    /// Buys the first tokens on a newly-launched currency paying with another
    /// launchpad currency, given the swap and fee legs in the payment token.
    @discardableResult
    func buyNewCurrency(
        amount: ExchangedFiat,
        feeAmount: ExchangedFiat,
        with paymentMint: PublicKey,
        verifiedState: VerifiedState,
        mint: PublicKey,
        swapId: SwapId = .generate()
    ) async throws -> SwapId {
        let fullAmount = amount.adding(feeAmount)
        guard fullAmount.onChainAmount.quarks > 0 else {
            throw Error.invalidAmount
        }

        try assertFresh(verifiedState, operation: "buyNewCurrencyWithCurrency",
                        currency: fullAmount.nativeAmount.currency, mint: paymentMint)

        // Defensive: the picker's eligibility gate should have prevented this.
        // Unlike buy(with:), don't silently recompute here — a recompute would
        // break the swap/fee split the server re-values; the split helper
        // already balance-caps the total.
        if let balance = balance(for: paymentMint), fullAmount.onChainAmount.quarks > balance.quarks {
            logger.error("New-currency currency buy exceeds balance — gating should have prevented this", metadata: [
                "fullQuarks": "\(fullAmount.onChainAmount.quarks)",
                "balanceQuarks": "\(balance.quarks)",
                "paymentMint": "\(paymentMint.base58)",
            ])
            throw Error.insufficientBalance
        }

        let paymentToken = try await fetchMintMetadata(mint: paymentMint)

        logger.info("Buying new currency with currency", metadata: [
            "amount": "\(amount.nativeAmount.formatted())",
            "feeAmount": "\(feeAmount.nativeAmount.formatted())",
            "paymentSymbol": "\(paymentToken.symbol)",
            "mint": "\(mint.base58)",
        ])

        let metadata = try await client.buyNewCurrency(
            swapId: swapId,
            amount: amount,
            feeAmount: feeAmount,
            verifiedState: verifiedState,
            paymentToken: paymentToken.metadata,
            mint: mint,
            owner: owner
        )

        updatePostTransaction()
        return metadata.swapId
    }

    /// Sells `amount` of `mint` for Dollars.
    ///
    /// - Parameter capsToBalance: Whether an amount above the balance sells the balance instead.
    ///   When false it throws ``Error/insufficientBalance``.
    /// - Parameter maxProofAge: The oldest `verifiedState` may be once the mint is read, or nil for
    ///   only the usual limit, checked before the read. When given, signing out also stops the sale
    ///   from being funded.
    /// - Parameter mayFund: What else must allow the funding, or nil for nothing else.
    @discardableResult
    func sell(amount: ExchangedFiat, verifiedState: VerifiedState, in mint: PublicKey, swapId: SwapId = .generate(), fundingIntentID: PublicKey = KeyPair.generate()!.publicKey, capsToBalance: Bool = true, maxProofAge: TimeInterval? = nil, mayFund: (@Sendable () -> Bool)? = nil) async throws -> SwapId {
        try assertFresh(verifiedState, operation: "sell", currency: amount.nativeAmount.currency, mint: mint)

        let token = try await fetchMintMetadata(mint: mint)
        if let maxProofAge {
            try checkAge(of: verifiedState, within: maxProofAge)
            // The account can sign out while the mint is read.
            guard !isLoggedOut else { throw WithdrawTransportError.signedOut }
        }

        guard let supply = verifiedState.supplyFromBonding else {
            throw Error.missingSupply
        }

        // Cap to the on-chain balance when rounding pushed quarks above it.
        // compute(fromEntered:) already round-trips through compute(onChainAmount:)
        // for server consistency, so we only need to recompute when capping.
        let amountForIntent: ExchangedFiat
        if let balance = balance(for: mint),
           amount.onChainAmount.quarks > balance.quarks,
           mint != .usdf {
            guard capsToBalance else { throw Error.insufficientBalance }
            logger.error("Sell workaround branch fired — pinning should have prevented this", metadata: [
                "currency": "\(amount.nativeAmount.currency.rawValue)",
                "mint": "\(mint.base58)",
                "enteredQuarks": "\(amount.onChainAmount.quarks)",
                "balanceQuarks": "\(balance.quarks)"
            ])
            // If the cap ever fires, the recompute MUST use the pinned rate
            // and supply — otherwise we replace one mismatch with another.
            amountForIntent = ExchangedFiat.compute(
                onChainAmount: TokenAmount(quarks: balance.quarks, mint: mint),
                rate: verifiedState.rate,
                supplyQuarks: supply
            )
        } else {
            amountForIntent = amount
        }

        logger.info("selling", metadata: ["amount": "\(amountForIntent.nativeAmount.formatted())", "symbol": "\(token.symbol)"])

        return try await client.sell(amount: amountForIntent, verifiedState: verifiedState, in: token.metadata, owner: owner, swapId: swapId, fundingIntentID: fundingIntentID,
                                     mayFund: fundingGate(evenAfterLogout: maxProofAge == nil, and: mayFund))
    }
    
    // MARK: - Withdrawals -

    /// Sends Dollars out as USDC under ids the caller kept before the call, so an
    /// interrupted send can be found again by its swap id (Withdraw v2, Q2/Q3).
    /// Returns once the funding intent is submitted; the caller polls the swap for
    /// finality. Signing out stops the swap from being funded, and so does `mayFund`.
    @discardableResult
    func withdrawAsUSDC(
        amount: ExchangedFiat,
        verifiedState: VerifiedState,
        destinationOwner: PublicKey,
        fee: TokenAmount,
        swapId: SwapId,
        fundingIntentID: PublicKey,
        mayFund: (@Sendable () -> Bool)? = nil
    ) async throws -> SwapId {
        try assertFresh(verifiedState, operation: "withdrawAsUSDC", currency: amount.nativeAmount.currency, mint: amount.mint)
        try checkAge(of: verifiedState, within: WithdrawAuthorization.maxProofAge)
        return try await client.withdrawAsUSDC(
            amount: amount,
            verifiedState: verifiedState,
            destinationOwner: destinationOwner,
            fee: fee,
            sourceCluster: owner,
            swapId: swapId,
            fundingIntentID: fundingIntentID,
            mayFund: fundingGate(evenAfterLogout: false, and: mayFund)
        )
    }

    /// Sends Dollars out as USDC for Dollars → More → Withdraw, under new ids, unless the server lists
    /// a withdrawal to `destinationOwner` as pending. Any amount and any swap id counts, one this
    /// device started included: a listed swap is neither funded nor taken over here, and nothing is
    /// sent once it clears until the user confirms again.
    ///
    /// The list isn't proof that nothing is on its way. It holds only swaps that wait on their client,
    /// so one already funded has left it, and it is read before the swap is created, so another device
    /// can start one in between.
    ///
    /// Throws before any swap is created when the list can't be read whole, or the account signed out.
    /// Signing out later stops the swap from being funded.
    func withdrawAsUSDCUnlessPending(
        amount: ExchangedFiat,
        verifiedState: VerifiedState,
        destinationOwner: PublicKey,
        fee: TokenAmount
    ) async throws {
        try checkSignedIn(evenAfterLogout: false)
        let pending: [PendingWithdrawSwap]
        do {
            pending = try await everyPendingSwap().map(PendingWithdrawSwap.init)
        } catch ErrorGetSwap.failedToParse {
            // Counts only: the entry can't be read, and nothing of it belongs in a log.
            logger.warning("A pending withdrawal entry can't be read")
            throw WithdrawTransportError.pendingUnreadable
        }
        try checkSignedIn(evenAfterLogout: false)
        if let other = pending.first(where: { $0.destinationOwner == destinationOwner }) {
            logger.warning("Another withdrawal to the same wallet is pending", metadata: ["swapId": "\(other.swapID)"])
            throw WithdrawTransportError.otherWithdrawalPending
        }
        try await client.withdrawAsUSDC(
            amount: amount,
            verifiedState: verifiedState,
            destinationOwner: destinationOwner,
            fee: fee,
            sourceCluster: owner,
            mayFund: fundingGate(evenAfterLogout: false)
        )
    }

    func withdraw(exchangedFiat: ExchangedFiat, verifiedState: VerifiedState, fee: TokenAmount, to destinationMetadata: DestinationMetadata) async throws {
        try assertFresh(verifiedState, operation: "withdraw", currency: exchangedFiat.nativeAmount.currency, mint: exchangedFiat.mint)

        let rendezvous = PublicKey.generate()!
        let mint = exchangedFiat.mint
        do {
            guard let vmAuthority = try database.getVMAuthority(mint: mint) else {
                throw Error.vmMetadataMissing
            }

            try await self.client.withdraw(
                exchangedFiat: exchangedFiat,
                verifiedState: verifiedState,
                fee: fee,
                owner: owner.use(
                    mint: mint,
                    timeAuthority: vmAuthority
                ),
                destinationMetadata: destinationMetadata
            )
            
            historyController.sync()
            
            Analytics.withdrawal(
                exchangedFiat: exchangedFiat,
                successful: true,
                error: nil
            )
            
        } catch {
            
            ErrorReporting.capturePayment(
                error: error,
                rendezvous: rendezvous,
                exchangedFiat: exchangedFiat,
                userFacing: true
            )

            Analytics.withdrawal(
                exchangedFiat: exchangedFiat,
                successful: false,
                error: error
            )
            
            throw error
        }
    }
    
    // MARK: - Send -

    /// Resolves a contact's E.164 phone to their payment-destination owner.
    /// Throws `ErrorResolve.notFound` when the contact isn't on Flipcash.
    func resolveContact(e164: String) async throws -> PublicKey {
        try await flipClient.resolvePhone(e164, owner: ownerKeyPair)
    }

    /// Resolves a user id to their payment-destination owner.
    /// Throws `ErrorResolve.notFound` when no such user exists.
    func resolveUserID(_ userID: UserID) async throws -> PublicKey {
        try await flipClient.resolveUserID(userID, owner: ownerKeyPair)
    }

    /// Submits a direct payment to a resolved recipient.
    /// The recipient's vault is derived from `recipientOwner` + mint +
    /// VM time-authority and carried alongside `recipientOwner` so the
    /// server recognises a Code-managed destination.
    func send(amount: ExchangedFiat, verifiedState: VerifiedState, to recipientOwner: PublicKey, chat: ChatPaymentMetadata?, intentID: PublicKey? = nil) async throws {
        try await submitDirect(amount: amount, verifiedState: verifiedState, to: recipientOwner, chat: chat, intentID: intentID, intentIDIsSensitive: false)
    }

    /// Pays the viewer's share of a payment request to its creator under the server-issued
    /// `intentID`, which is never logged or reported: anyone holding it before the share is paid
    /// can use it up.
    func payRequestShare(amount: ExchangedFiat, verifiedState: VerifiedState, to creatorOwner: PublicKey, chatID: ConversationID, paymentRequestID: PaymentRequestID, intentID: PublicKey) async throws {
        try await submitDirect(
            amount: amount,
            verifiedState: verifiedState,
            to: creatorOwner,
            chat: .requestedPayment(chatID: chatID, paymentRequestID: paymentRequestID),
            intentID: intentID,
            intentIDIsSensitive: true
        )
    }

    /// Returns the payment of cash message `messageID` in DM `chatID` to its sender, `senderOwner`, under
    /// the server-issued `intentID` from `getCashMessageReturnStatus`; never generate one for this flow.
    /// It is never logged or reported: anyone holding it before the return settles can use it up.
    func returnPayment(amount: ExchangedFiat, verifiedState: VerifiedState, to senderOwner: PublicKey, chatID: ConversationID, messageID: MessageID, intentID: PublicKey) async throws {
        try await submitDirect(
            amount: amount,
            verifiedState: verifiedState,
            to: senderOwner,
            chat: .returnPayment(chatID: chatID, messageID: messageID),
            intentID: intentID,
            intentIDIsSensitive: true
        )
    }

    /// Whether cash message `messageID` in `conversationID` can still be sent back, and the intent id
    /// to send it under. The intent id is never logged or reported.
    func cashMessageReturnStatus(conversationID: ConversationID, messageID: MessageID) async throws -> CashReturnStatus {
        try await flipClient.getCashMessageReturnStatus(owner: ownerKeyPair, conversationID: conversationID, messageID: messageID)
    }

    private func submitDirect(amount: ExchangedFiat, verifiedState: VerifiedState, to recipientOwner: PublicKey, chat: ChatPaymentMetadata?, intentID: PublicKey?, intentIDIsSensitive: Bool) async throws {
        try assertFresh(verifiedState, operation: "send", currency: amount.nativeAmount.currency, mint: amount.mint)

        let mint = amount.mint
        guard let vmAuthority = try database.getVMAuthority(mint: mint) else {
            throw Error.vmMetadataMissing
        }

        let recipientVault = TimelockDerivedAccounts(
            owner: recipientOwner,
            mint: mint,
            timeAuthority: vmAuthority
        ).vault.publicKey

        let rendezvous = intentID ?? PublicKey.generate()!
        let tracesRendezvous = !intentIDIsSensitive

        logger.info("Sending direct transfer", metadata: [
            "amount": "\(amount.nativeAmount.formatted())",
            "mint": "\(mint.base58)",
            "recipientOwner": "\(recipientOwner.base58)",
            "recipientVault": "\(recipientVault.base58)",
            "rendezvous": "\(Self.rendezvousLogValue(rendezvous, serverIssued: !tracesRendezvous))",
            "hasChatMetadata": "\(chat != nil)",
        ])

        do {
            if let submitTransferOverride {
                try await submitTransferOverride(
                    amount,
                    verifiedState,
                    owner.use(mint: mint, timeAuthority: vmAuthority),
                    recipientVault,
                    recipientOwner,
                    chat,
                    rendezvous,
                    intentIDIsSensitive
                )
            } else {
                try await client.transfer(
                    exchangedFiat: amount,
                    verifiedState: verifiedState,
                    owner: owner.use(mint: mint, timeAuthority: vmAuthority),
                    destination: recipientVault,
                    destinationOwner: recipientOwner,
                    chatMetadata: chat,
                    rendezvous: rendezvous,
                    intentIDIsSensitive: intentIDIsSensitive
                )
            }

            updatePostTransaction()

        } catch {
            guard !(error is CancellationError) else { throw error }
            logger.error("Send failed", metadata: [
                "recipientOwner": "\(recipientOwner.base58)",
                "rendezvous": "\(Self.rendezvousLogValue(rendezvous, serverIssued: !tracesRendezvous))",
                "amount": "\(amount.nativeAmount.formatted())",
                "error": "\(error)",
            ])
            if tracesRendezvous {
                ErrorReporting.capturePayment(
                    error: error,
                    rendezvous: rendezvous,
                    exchangedFiat: amount,
                    userFacing: true
                )
            } else {
                ErrorReporting.captureError(error, reason: Self.serverIssuedFailureReason(chat), userFacing: true)
            }
            throw error
        }
    }

    /// What the payment logs show for its rendezvous. A server-issued intent id is private to the
    /// payment, so it is never written out.
    nonisolated static func rendezvousLogValue(_ rendezvous: PublicKey, serverIssued: Bool) -> String {
        serverIssued ? "server-issued" : rendezvous.base58
    }

    /// What a failed payment under a server-issued intent id is reported as: a return of a DM's
    /// opening payment, or a payment request share.
    nonisolated static func serverIssuedFailureReason(_ chat: ChatPaymentMetadata?) -> String {
        if case .returnPayment = chat { return "Send back failed" }
        return "Requested payment failed"
    }

    /// `fiat` (in `pin.rate.currency`) priced in `mint` at `pin`, or nil when it can't be priced.
    /// The one pricing step every part of a multi-recipient payment goes through.
    func price(_ fiat: FiatAmount, mint: PublicKey, at pin: VerifiedState) -> ExchangedFiat? {
        if mint == .usdf {
            return ExchangedFiat(nativeAmount: fiat, rate: pin.rate)
        }
        let balance = balance(for: mint)
        guard let supply = pin.supplyFromBonding else { return nil }
        return ExchangedFiat.compute(
            fromEntered: fiat,
            rate: pin.rate,
            mint: mint,
            supplyQuarks: supply,
            balance: balance.map(\.usdf),
            tokenBalanceQuarks: balance?.quarks
        )
    }

    /// Pays two or more resolved recipients in one intent, every amount priced from `verifiedState`.
    func sendMultiple(_ payments: [(amount: ExchangedFiat, recipientOwner: PublicKey)], verifiedState: VerifiedState, chat: ChatPaymentMetadata?, intentID: PublicKey? = nil) async throws {
        guard let first = payments.first else { return }
        let mint = first.amount.mint
        try assertFresh(verifiedState, operation: "sendMultiple", currency: first.amount.nativeAmount.currency, mint: mint)

        guard let vmAuthority = try database.getVMAuthority(mint: mint) else {
            throw Error.vmMetadataMissing
        }

        let destinations = payments.map { payment in
            (
                destination: TimelockDerivedAccounts(owner: payment.recipientOwner, mint: mint, timeAuthority: vmAuthority).vault.publicKey,
                destinationOwner: payment.recipientOwner,
                exchangedFiat: payment.amount
            )
        }

        let rendezvous = intentID ?? PublicKey.generate()!

        logger.info("Sending multi-recipient transfer", metadata: [
            "recipients": "\(payments.count)",
            "mint": "\(mint.base58)",
            "rendezvous": "\(rendezvous.base58)",
            "hasChatMetadata": "\(chat != nil)",
        ])

        do {
            try await client.transferMultiple(
                payments: destinations,
                verifiedState: verifiedState,
                owner: owner.use(mint: mint, timeAuthority: vmAuthority),
                chatMetadata: chat,
                rendezvous: rendezvous
            )

            updatePostTransaction()

        } catch {
            guard !(error is CancellationError) else { throw error }
            logger.error("Multi-recipient send failed", metadata: [
                "recipients": "\(payments.count)",
                "rendezvous": "\(rendezvous.base58)",
                "error": "\(error)",
            ])
            ErrorReporting.capturePayment(
                error: error,
                rendezvous: rendezvous,
                exchangedFiat: first.amount,
                userFacing: true
            )
            throw error
        }
    }

    // MARK: - Cash -

    /// Completes a face-to-face bill grab after the camera scans a cash code.
    ///
    /// ## Device A (Sender)
    /// Displays a bill (`showCashBill` → `SendCashOperation`), encoding a
    /// rendezvous keypair and amount into a visual cash code.
    ///
    /// ## Device B (Receiver — this method)
    /// 1. **Scan** — Camera decodes the cash code payload (rendezvous + amount).
    /// 2. **Delegate to `ScanCashOperation`** — Handles the full grab handshake
    ///    (listen for mint, create accounts, grab, poll for settlement).
    /// 3. **Post-transaction** — Refresh balances and show a received-bill UI
    ///    via `showCashBill` with the `VerifiedState` from the sender's message.
    ///
    /// The received bill becomes a **live `SendCashOperation`** — other users
    /// can scan Device B's screen to continue the "quick give and grab" chain.
    func receiveCash(_ payload: CashCode.Payload, completion: @escaping (ReceiveCashResult) -> Void) {
        // Record the start date of when
        // we first saw the bill and match
        // it to the rendezvous
        grabStarts[payload.rendezvous.publicKey] = .now

        guard scanOperation == nil else {
            return
        }
        
        let operation = ScanCashOperation(
            client: client,
            flipClient: flipClient,
            database: database,
            owner: owner,
            payload: payload
        )
        
        scanOperation = operation
        Task {
            defer {
                scanOperation = nil
            }
            
            do {
                // Track grab initiation to measure the start-to-completion funnel
                Analytics.grabBillStarted()

                let metadata = try await operation.start()

                // Armed before the refresh below, which is what puts the
                // deposit into the balances — the figures the wallet rewinds to
                // are the ones showing right now. Scanned grabs only: a cash
                // link claimed from outside the app has no wallet to bring
                // forward, so it keeps the plain dismissal.
                armWalletDeposit(mint: metadata.exchangedFiat.mint)

                updatePostTransaction()

                showCashBill(.init(
                    exchangedFiat: metadata.exchangedFiat,
                    received: true,
                    verifiedState: metadata.verifiedState
                ))

                var grabTimeInSeconds: Double? = nil
                if let start = grabStarts[payload.rendezvous.publicKey] {
                    grabTimeInSeconds = Date.now.timeIntervalSince1970 - start.timeIntervalSince1970
                }

                Analytics.transfer(
                    event: .grabBill,
                    exchangedFiat: metadata.exchangedFiat,
                    grabTime: grabTimeInSeconds,
                    successful: true,
                    error: nil
                )
                completion(.success)
                
            } catch ScanCashOperation.Error.noOpenStreamForRendezvous {
                // The sender's stream is no longer open, so the
                // bill has expired or was dismissed.
                completion(.noStream)

            } catch ClientError.denied {
                // Another device grabbed this bill first. Stop polling
                // and silently reset so the scanner can pick up new codes.
                logger.warning("Scan denied (concurrent grab)", metadata: ["rendezvous": "\(payload.rendezvous.publicKey.base58)"])
                completion(.failed)

            } catch ClientError.pollLimitReached {
                // The intent was never fulfilled for this receiver.
                // The transfer didn't complete in time. Silently reset
                // so the user can retry by scanning again.
                completion(.failed)

            } catch MessagingWaitError.timedOut {
                // No advertisement arrived on the rendezvous stream within
                // the wait window — the bill is stale or the sender is gone.
                // Silently reset so the user can retry by scanning again.
                completion(.failed)

            } catch {
                ErrorReporting.capturePayment(
                    error: error,
                    rendezvous: payload.rendezvous.publicKey,
                    fiat: payload.fiat
                )

                Analytics.transfer(
                    event: .grabBill,
                    fiat: payload.fiat,
                    successful: false,
                    error: error
                )
                dialogItem = .error(title: "Something Went Wrong", subtitle: "Please try again later")
                completion(.failed)
            }
        }
    }
    
    func showCashBill(_ billDescription: BillDescription) {
        // Only inbound bills enqueue a "+$" deposit toast; sent bills don't. A chat bill opts out:
        // the payment is already a bubble in the open chat.
        if billDescription.received && billDescription.announcesDeposit {
            enqueue(toast: .init(
                amount: billDescription.exchangedFiat.nativeAmount,
                isDeposit: true
            ))
        }

        let operation = SendCashOperation(
            client: client,
            database: database,
            ratesController: ratesController,
            owner: owner,
            exchangedFiat: billDescription.exchangedFiat,
            verifiedState: billDescription.verifiedState
        )
        
        let payload = operation.payload
        
        var primaryAction: BillState.PrimaryAction? = .init(asset: .airplane, title: "Send as a Link") { [weak self, weak operation] in
            if let operation, let self {
                // Suppress grab-request processing on the rendezvous stream
                // while the share sheet is up (keeps the bill alive underneath).
                operation.ignoresStream = true

                let payload       = operation.payload
                let exchangedFiat = billDescription.exchangedFiat

                // Outgoing bills always carry the pin from `GiveViewModel.prepareSubmission`.
                // Re-fetching a fresh proof here would reintroduce the native-amount
                // mismatch that pinning prevents, so this is structurally unreachable —
                // crash debug builds and fail closed in release.
                guard let verifiedState = billDescription.verifiedState else {
                    logger.error("Missing verifiedState for outgoing cash link", metadata: [
                        "rendezvous": "\(payload.rendezvous.publicKey.base58)",
                        "mint": "\(exchangedFiat.mint.base58)",
                    ])
                    assertionFailure("Outgoing BillDescription must carry a pinned VerifiedState")
                    self.dialogItem = .error(title: "Something Went Wrong", subtitle: "Please try again later")
                    return
                }

                do {
                    let giftCard = try await self.createCashLink(
                        payload: payload,
                        exchangedFiat: exchangedFiat,
                        verifiedState: verifiedState
                    )

                    guard self.isShowingBill && self.sendOperation === operation else {
                        // The bill was dismissed (e.g. operation failed) OR a
                        // new bill was pulled while this link was being created.
                        // Either way this gift card belongs to a bill the user
                        // has moved on from — void it to return the funds.
                        do {
                            try await self.cancelCashLink(
                                giftCardVault: giftCard.cluster.vaultPublicKey
                            )
                        } catch {
                            ErrorReporting.capturePayment(
                                error: error,
                                rendezvous: payload.rendezvous.publicKey,
                                exchangedFiat: exchangedFiat,
                                reason: "Failed to void gift card after bill dismissed during cash link creation"
                            )
                        }
                        self.updatePostTransaction()
                        return
                    }

                    self.showCashLinkShareSheet(
                        giftCard: giftCard,
                        exchangedFiat: exchangedFiat
                    )

                } catch {
                    // Suppress late-arriving errors from stale/orphaned tasks
                    // (e.g. gRPC stream finally giving up minutes later) so they
                    // don't fire dialogs on unrelated bills the user has moved on to.
                    let willShowDialog = self.isShowingBill && self.sendOperation === operation
                    // `userFacing` only when a dialog actually shows — an orphaned-task
                    // transient stays suppressed (no dialog, no breadcrumb).
                    ErrorReporting.captureError(error, userFacing: willShowDialog)
                    if willShowDialog {
                        self.dialogItem = .error(title: "Something Went Wrong", subtitle: "Please try again later")
                    }
                }
            }
        }

        var secondaryAction: BillState.SecondaryAction? = .init(asset: .cancel, title: nil) { [weak self] in
            self?.dismissCashBill(style: .slide)
        }
        
        let storedMintMetadata = try? database.getMintMetadata(mint: billDescription.exchangedFiat.mint)

        if billDescription.received {
            Task {
                try await Task.delay(milliseconds: 750)
                valuation = BillValuation(
                    rendezvous: payload.rendezvous.publicKey,
                    exchangedFiat: billDescription.exchangedFiat,
                    mintMetadata: storedMintMetadata
                )
            }

            // Don't show actions for receives
            primaryAction   = nil
            secondaryAction = nil
        }

        // Dollars carries no server-provided bill colors; fall back to its
        // model-defined Dollars-card gradient so the give bill matches the card.
        let billColors = billDescription.exchangedFiat.mint == .usdf
            ? MintMetadata.usdf.billColors
            : (storedMintMetadata?.metadata.billColors ?? [])

        sendOperation     = operation
        presentationState = .visible(billDescription.received ? .pop : .slide)
        billState         = .init(
            bill: .cash(payload, mint: billDescription.exchangedFiat.mint, billColors: billColors),
            primaryAction: primaryAction,
            secondaryAction: secondaryAction,
        )
        
        // Track give initiation to measure the start-to-completion funnel.
        // Only for outgoing bills — received bills are displayed after a
        // successful grab and don't represent a new give action.
        if !billDescription.received {
            Analytics.giveBillStarted()
        }

        Task { [weak self] in
            do {
                try await operation.start()

                // Toast: someone grabbed the user's bill (-amount)
                self?.enqueue(toast: .init(
                    amount: billDescription.exchangedFiat.nativeAmount,
                    isDeposit: false
                ))

                self?.updatePostTransaction()

                self?.dismissCashBill(style: .pop)

                Analytics.transfer(
                    event: .giveBill,
                    exchangedFiat: billDescription.exchangedFiat,
                    grabTime: nil,
                    successful: true,
                    error: nil
                )
            } catch is CancellationError {
                // Cancelled by dismissCashBill — no error UI, no analytics.
                return
            } catch {
                // Diagnostics + ErrorReporting happen inside SendCashOperation.
                self?.dismissCashBill(style: .slide)
                self?.dialogItem = .error(title: "Something Went Wrong", subtitle: "The cash was returned to your wallet")

                Analytics.transfer(
                    event: .giveBill,
                    exchangedFiat: billDescription.exchangedFiat,
                    grabTime: nil,
                    successful: false,
                    error: error
                )
            }
        }
    }
    
    private func showCashLinkShareSheet(giftCard: GiftCardCluster, exchangedFiat: ExchangedFiat) {
        let item = ShareCashLinkItem(giftCard: giftCard, exchangedFiat: exchangedFiat)
        ShareSheet.present(activityItem: item) { [weak self] didShare in
            guard let self = self else { return }
            
            let hideBillActions = {
                self.billState.primaryAction = nil
                self.billState.secondaryAction = nil
            }
            
            let cancelSend = {
                self.dismissCashBill(style: .slide)
                Task {
                    do {
                        try await self.cancelCashLink(giftCardVault: giftCard.cluster.vaultPublicKey)
                    } catch {
                        ErrorReporting.captureError(error)
                    }
                }
            }
            
            let completeSend = {
                _ = Task {
                    try await Task.delay(milliseconds: 250)

                    // Toast: user confirmed sending a cash link (-amount)
                    self.enqueue(toast: .init(
                        amount: exchangedFiat.nativeAmount,
                        isDeposit: false
                    ))
                    
                    self.dismissCashBill(style: .pop)
                    self.updatePostTransaction()
                }
            }
            
            var confirmationDialog: DialogItem?
            
            confirmationDialog = .success(
                title: "Did You Send The Link?",
                subtitle: "Any cash that isn't collected within 7 days will be automatically returned to your balance"
            ) {
                .standard("Yes") {
                    hideBillActions()
                    completeSend()
                };
                .subtle("No, Cancel Send") {
                    self.dialogItem = .alert(
                        title: "Are You Sure?",
                        subtitle: "Anyone you sent the link to won't be able to collect the cash",
                        dismissable: false
                    ) {
                        .destructive("Yes") {
                            hideBillActions()
                            cancelSend()
                        };
                        .subtle("Nevermind") {
                            self.dialogItem = confirmationDialog
                        }
                    }
                }
            }
            
            self.dialogItem = confirmationDialog
        }
    }
    
    func dismissCashBill(style: PresentationState.Style) {
        sendOperation?.cancel()
        sendOperation = nil
        presentationState = .hidden(style)
        billState = .default()
        valuation = nil
        // A bill that went away without the user asking for the wallet has
        // nothing left to play there.
        walletDeposit.discard()

        // Consume toast after bill state is cleared
        // so isShowingBill returns false
        consumeToast()

        onCashBillDismissed?()
    }

    /// Records the wallet's current figures against an incoming deposit in `mint`.
    private func armWalletDeposit(mint: PublicKey) {
        let rate = ratesController.rateForBalanceCurrency()
        let balances = balances(for: rate)

        walletDeposit.arm(
            mint: mint,
            previousTotal: balances.map(\.exchangedFiat).total(rate: rate),
            previousMints: Set(Self.walletCardBalances(from: balances).map(\.stored.mint))
        )
    }

    // MARK: - Cash Links -
    
    private func createCashLink(payload: CashCode.Payload, exchangedFiat: ExchangedFiat, verifiedState: VerifiedState) async throws -> GiftCardCluster {
        try assertFresh(
            verifiedState,
            operation: "createCashLink",
            currency: exchangedFiat.nativeAmount.currency,
            mint: exchangedFiat.mint
        )

        do {
            var vmAuthority = PublicKey.usdcAuthority
            var owner = owner

            // Ensure that our outgoing (source) account mint
            // matches the mint of the funds being sent
            if owner.timelock.mint != exchangedFiat.mint {
                guard let authority = try? database.getVMAuthority(mint: exchangedFiat.mint) else {
                    throw Error.vmMetadataMissing
                }

                vmAuthority = authority
                owner = owner.use(
                    mint: exchangedFiat.mint,
                    timeAuthority: authority
                )
            }

            let giftCard = GiftCardCluster(
                mint: exchangedFiat.mint,
                timeAuthority: vmAuthority
            )

            try await client.sendCashLink(
                exchangedFiat: exchangedFiat,
                verifiedState: verifiedState,
                ownerCluster: owner,
                giftCard: giftCard,
                rendezvous: payload.rendezvous.publicKey
            )

            Analytics.transfer(
                event: .sendCashLink,
                exchangedFiat: exchangedFiat,
                grabTime: nil,
                successful: true,
                error: nil
            )

            return giftCard

        } catch {
            ErrorReporting.captureError(error)

            Analytics.transfer(
                event: .sendCashLink,
                exchangedFiat: exchangedFiat,
                grabTime: nil,
                successful: false,
                error: error
            )

            throw error
        }
    }
    
    /// Funds a cash link for `exchangedFiat` without a bill on screen, returning the gift card
    /// whose mnemonic is the link.
    func sendCashLink(exchangedFiat: ExchangedFiat, verifiedState: VerifiedState) async throws -> GiftCardCluster {
        let payload = CashCode.Payload(
            kind: .cashMulticurrency,
            fiat: exchangedFiat.nativeAmount,
            nonce: .nonce
        )
        let giftCard = try await createCashLink(
            payload: payload,
            exchangedFiat: exchangedFiat,
            verifiedState: verifiedState
        )
        updatePostTransaction()
        return giftCard
    }

    func cancelCashLink(giftCardVault: PublicKey) async throws {
        try await client.voidCashLink(giftCardVault: giftCardVault, owner: ownerKeyPair)
        updatePostTransaction()
    }
    
    /// Receives a Cash Link (gift card) opened via deep link.
    ///
    /// ## Device A (Sender)
    /// 1. Created the gift card via `createCashLink`, which funded a gift-card
    ///    account on-chain and generated a mnemonic-backed deep link URL.
    /// 2. Shared the link externally (iMessage, WhatsApp, etc.).
    ///
    /// ## Device B (Receiver — this method)
    /// 1. **Derive keys** — Reconstruct the gift card keypair from the mnemonic
    ///    embedded in the deep link.
    /// 2. **Fetch gift card info** — Query the server for the gift card account's
    ///    balance (`ExchangedFiat`), claim state, and mint.
    /// 3. **Fetch mint metadata** — Obtain the VM authority for the gift card's
    ///    mint so we can derive the correct account cluster.
    /// 4. **Subscribe to mint** — Add the mint to the live stream early so
    ///    verified state arrives while the blocking calls below execute.
    /// 5. **Create accounts** — Ensure Device B has token accounts for this mint
    ///    (no-op if they already exist).
    /// 6. **Deposit** — Call `receiveCashLink` to move funds from the gift card
    ///    vault into Device B's vault.
    /// 7. **Await verified state** — Wait for the exchange-rate and reserve-state
    ///    proofs to arrive from the stream. Required for launchpad currencies.
    /// 8. **Show bill** — Display the received bill with a `SendCashOperation`
    ///    so others can scan it from Device B's screen.
    func receiveCashLink(mnemonic: MnemonicPhrase, claimIfOwned: Bool = false) {
        let giftCardKeyPair = DerivedKey.derive(using: .solana, mnemonic: mnemonic).keyPair
        Task {
            do {
                let giftCardAccountInfo = try await Task.retry(
                    maxAttempts: 3,
                    delay: .milliseconds(500),
                    shouldRetry: { error in
                        guard let e = error as? ErrorFetchBalance else { return false }
                        // A just-funded gift card may not have propagated yet.
                        return e == .notFound || e.isRetryable
                    }
                ) {
                    try await client.fetchAccountInfo(
                        type: .giftCard,
                        owner: giftCardKeyPair,
                        requestingOwner: ownerKeyPair
                    )
                }

                guard let exchangedFiat = giftCardAccountInfo.exchangedFiat else {
                    logger.error("Gift card account info is missing ExchangeFiat.")
                    return
                }

                guard giftCardAccountInfo.claimState != .claimed && giftCardAccountInfo.claimState != .expired else {
                    logger.info("Cash link not available", metadata: [
                        "claimState": "\(giftCardAccountInfo.claimState)",
                        "giftCardAuthority": "\(giftCardKeyPair.publicKey.base58)",
                    ])
                    cashLinkClaims.record(entropy: mnemonic.base58EncodedEntropy, collected: false)
                    dialogItem = .error(title: "Cash Already Collected", subtitle: "This cash has already been collected, or was cancelled by the sender")
                    return
                }

                if giftCardAccountInfo.isGiftCardIssuer && !claimIfOwned {
                    logger.info("Cash link self-claim detected", metadata: [
                        "giftCardAuthority": "\(giftCardKeyPair.publicKey.base58)",
                        "currency": "\(exchangedFiat.currencyRate.currency.rawValue)",
                    ])
                    let giftCardAuthority = giftCardKeyPair.publicKey
                    dialogItem = .alert(
                        title: "Collect Your Own Cash?",
                        subtitle: "You tapped to collect the cash you sent. Are you sure you want to collect it yourself?",
                        dismissable: false
                    ) {
                        .destructive("Collect") { [weak self] in
                            logger.info("Cash link self-claim confirmed", metadata: [
                                "giftCardAuthority": "\(giftCardAuthority.base58)",
                            ])
                            self?.receiveCashLink(mnemonic: mnemonic, claimIfOwned: true)
                        };
                        .subtle("Don't Collect") {
                            logger.info("Cash link self-claim cancelled", metadata: [
                                "giftCardAuthority": "\(giftCardAuthority.base58)",
                            ])
                        }
                    }
                    return
                }

                // Resolve the mint metadata. We'll need it to create
                // the account cluster. Authority, address and duration
                // can all be different across VMs.
                // Prefer inline metadata from the account info response
                // to avoid an extra network round-trip.
                let vmMint = giftCardAccountInfo.mint
                let vmAuthority: PublicKey?
                if let inlineMint = giftCardAccountInfo.mintMetadata {
                    // Persist so SendCashOperation can find it
                    // for the quick give-and-grab chain.
                    try? database.insert(mints: [inlineMint], date: .now)
                    vmAuthority = inlineMint.vmMetadata?.authority
                } else {
                    let mintMetadata = try await fetchMintMetadata(mint: vmMint)
                    vmAuthority = mintMetadata.vmAuthority
                }

                guard let vmAuthority else {
                    throw Error.vmMetadataMissing
                }

                // Now that we have a mint from account infos,
                // we can create the account cluster
                let giftCard = GiftCardCluster(
                    mnemonic: mnemonic,
                    mint: vmMint,
                    timeAuthority: vmAuthority
                )

                let mintCurrencyCluster = AccountCluster(
                    authority: keyAccount.derivedKey,
                    mint: vmMint,
                    timeAuthority: vmAuthority
                )

                // Subscribe to this mint's live data early so the stream
                // has time to deliver verified state while we create
                // accounts and deposit the gift card below.
                ratesController.ensureMintSubscribed(vmMint)

                // We need to ensure the accounts for this mint
                // are created. This call is a no-op is the
                // account already exists
                try await client.createAccounts(
                    owner: ownerKeyPair,
                    mint: vmMint,
                    cluster: mintCurrencyCluster,
                    kind: .primary,
                    derivationIndex: 0
                )

                // Deposit the gift card
                do {
                    try await client.receiveCashLink(
                        usdf: exchangedFiat.onChainAmount,
                        ownerCluster: owner.use(
                            mint: vmMint,
                            timeAuthority: vmAuthority
                        ),
                        giftCard: giftCard
                    )
                } catch let error as ErrorSubmitIntent {
                    // The losing claim of a simultaneous pair fails in the server's commit as
                    // INTERNAL, not staleState. Route it to the already-claimed catch below.
                    if await CashLinkClaimRace.lostClaim(
                        error,
                        giftCard: giftCardKeyPair,
                        requestingOwner: ownerKeyPair,
                        reader: client
                    ) {
                        throw ErrorSubmitIntent.staleState([], kinds: [.alreadyClaimed])
                    }
                    throw error
                }

                // Wait for verified state — the stream was subscribed
                // above, so data should arrive during the blocking calls.
                // Required for launchpad currencies in the quick-give-and-grab chain.
                let verifiedState = await ratesController.awaitVerifiedState(
                    for: exchangedFiat.nativeAmount.currency,
                    mint: vmMint
                )

                updatePostTransaction()

                cashLinkClaims.record(entropy: mnemonic.base58EncodedEntropy, collected: true)

                showCashBill(
                    .init(
                        exchangedFiat: exchangedFiat,
                        received: true,
                        verifiedState: verifiedState
                    )
                )

                Analytics.transfer(
                    event: .receiveCashLink,
                    exchangedFiat: exchangedFiat,
                    grabTime: nil,
                    successful: true,
                    error: nil
                )

            } catch let ErrorSubmitIntent.staleState(reasons, kinds) where kinds.contains(.alreadyClaimed) {
                // Server-side race: another device claimed first.
                // Benign — surface the dialog without Bugsnag.
                logger.info("Cash link already claimed (server race)", metadata: [
                    "giftCardAuthority": "\(giftCardKeyPair.publicKey.base58)",
                ])
                cashLinkClaims.record(entropy: mnemonic.base58EncodedEntropy, collected: false)
                dialogItem = .error(title: "Cash Already Collected", subtitle: "This cash has already been collected, or was cancelled by the sender")
                Analytics.transfer(
                    event: .receiveCashLink,
                    exchangedFiat: nil,
                    grabTime: nil,
                    successful: false,
                    error: ErrorSubmitIntent.staleState(reasons, kinds: kinds)
                )

            } catch ErrorSubmitIntent.denied(let reasons, let messages) {
                // Server-side guard refusal (spam, AML, rate/policy).
                // Not a bug — surface the generic dialog without Bugsnag.
                logger.info("Cash link denied by guard", metadata: [
                    "giftCardAuthority": "\(giftCardKeyPair.publicKey.base58)",
                ])
                dialogItem = .error(title: "Something Went Wrong", subtitle: "Please try again later")
                Analytics.transfer(
                    event: .receiveCashLink,
                    exchangedFiat: nil,
                    grabTime: nil,
                    successful: false,
                    error: ErrorSubmitIntent.denied(reasons, messages: messages)
                )

            } catch {
                logger.error("Failed to receive cash link for gift card", metadata: [
                    "public_key": "\(giftCardKeyPair.publicKey)",
                ])
                ErrorReporting.captureError(error, userFacing: true)

                Analytics.transfer(
                    event: .receiveCashLink,
                    exchangedFiat: nil,
                    grabTime: nil,
                    successful: false,
                    error: error
                )

                if error is ErrorFetchBalance {
                    showConnectionFailure(.error(title: "Unable to Find Cash", subtitle: "Please check your connection and try again"))
                } else {
                    dialogItem = .error(title: "Something Went Wrong", subtitle: "Please try again later")
                }
            }
        }
    }
    
    // MARK: - Helpers -

    /// Throws `Error.verifiedStateStale` if the proof is past `clientMaxAge`.
    /// Logs at `.warning` because the canPerformAction gate in the VM should
    /// have prevented this — reaching here means the gate has a hole.
    private func assertFresh(
        _ verifiedState: VerifiedState,
        operation: String,
        currency: CurrencyCode,
        mint: PublicKey
    ) throws {
        guard verifiedState.isStale else { return }
        logger.warning("Rejected stale verifiedState", metadata: [
            "operation": "\(operation)",
            "currency": "\(currency.rawValue)",
            "mint": "\(mint.base58)",
            "ageSeconds": "\(verifiedState.age)",
            "clientMaxAge": "\(VerifiedState.clientMaxAge)"
        ])
        throw Error.verifiedStateStale
    }

    /// Throws `Error.verifiedStateStale` if the proof is older than `limit`.
    private func checkAge(of verifiedState: VerifiedState, within limit: TimeInterval) throws {
        guard verifiedState.age > limit else { return }
        logger.warning("Rejected a proof past the withdrawal's limit", metadata: [
            "ageSeconds": "\(verifiedState.age)",
            "limit": "\(limit)"
        ])
        throw Error.verifiedStateStale
    }
}

// MARK: - CreatedSwapFunder -

/// Signs and submits the funding of a swap the server holds in CREATED, while `mayFund` allows it.
protocol CreatedSwapFunder {
    @discardableResult
    func fundSwap(
        swapId: SwapId,
        fundingIntentID: PublicKey,
        amount: ExchangedFiat,
        verifiedState: VerifiedState,
        fromMint: MintMetadata,
        toMint: MintMetadata,
        sourceCluster: AccountCluster,
        mayFund: @Sendable @escaping () -> Bool
    ) async throws -> SwapId
}

extension Client: CreatedSwapFunder {}

// MARK: - Errors -

extension Session {
    enum Error: Swift.Error, Equatable {
        case cashLinkCreationFailed
        case vmMetadataMissing
        case mintNotFound
        case insufficientBalance
        case missingSupply
        case verifiedStateStale
        case invalidAmount
    }
}

extension Session.Error: ServerError {
    var reportingLevel: ErrorReportingLevel {
        switch self {
        // Expected outcome: a bill/share left open past VerifiedState.clientMaxAge
        // is rejected client-side by assertFresh. Visible for triage, not a defect.
        case .verifiedStateStale: .info
        case .cashLinkCreationFailed, .vmMetadataMissing, .mintNotFound, .insufficientBalance, .missingSupply, .invalidAmount: .error
        }
    }
}

// MARK: - SufficientFundsResult -

extension Session {
    enum SufficientFundsResult {
        /// User has sufficient funds to send
        /// - Parameter amountToSend: The amount to actually send (may be adjusted from requested amount due to tolerance)
        case sufficient(amountToSend: ExchangedFiat)

        /// User does not have sufficient funds
        /// - Parameter shortfall: The amount the user is short by (nil if no balance exists)
        case insufficient(shortfall: ExchangedFiat?)
    }
}

// MARK: - ReceiveCashResult -

extension Session {
    enum ReceiveCashResult {
        case success
        case noStream
        case failed
    }
}

// MARK: - BillDescription -

extension Session {
    struct BillDescription {
        let exchangedFiat: ExchangedFiat
        let received: Bool
        let verifiedState: VerifiedState?
        /// Whether a received bill enqueues the "+$X" deposit toast. Off for a payment that arrived
        /// in the open chat, where the cash bubble already says so.
        let announcesDeposit: Bool

        init(exchangedFiat: ExchangedFiat, received: Bool, verifiedState: VerifiedState? = nil, announcesDeposit: Bool = true) {
            self.exchangedFiat = exchangedFiat
            self.received = received
            self.verifiedState = verifiedState
            self.announcesDeposit = announcesDeposit
        }
    }
}

