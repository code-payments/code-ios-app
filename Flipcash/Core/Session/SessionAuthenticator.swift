//
//  SessionAuthenticator.swift
//  Flipcash
//
//  Created by Dima Bart on 2021-11-04.
//

import SwiftUI
import Intents
import UserNotifications
import FlipcashCore
import FlipcashStore
import FlipcashUI
import class SharedCore.DefaultChatCipher

private let logger = Logger(label: "flipcash.session-auth")

/// Manages authentication state, login flow, and session lifecycle.
///
/// Handles account creation, login, logout, and session migration.
/// Publishes the current ``AuthenticationState`` which drives the
/// top-level view hierarchy (intro → login → scan screen).
///
/// Inject via `@Environment(SessionAuthenticator.self)`.
@Observable
final class SessionAuthenticator {

    @ObservationIgnored let accountManager: AccountManager

    /// Current state of the login button (normal, loading, disabled).
    private(set) var loginButtonState: ButtonState = .normal

    /// Whether the user has been unlocked (biometrics/passcode verified).
    private(set) var isUnlocked: Bool = false

    /// An account that is signed in but has not finished onboarding. The logged-out
    /// screen picks it up and runs the remaining steps before calling ``completeLogin``.
    private(set) var pendingOnboarding: InitializedAccount?

    /// The top-level authentication state driving the view hierarchy.
    private(set) var state: AuthenticationState = .migrating

    /// Feature flags available before authentication (e.g. minimum build version).
    private(set) var unauthenticatedUserFlags: UnauthenticatedUserFlags?

    /// Whether any of the user's primary accounts has left the `locked`
    /// state, meaning the Access Key can no longer be used in Flipcash.
    /// Drives ``ForceLogoutScreen`` display. One-way latch for the lifetime
    /// of the login — reset on ``logout()``.
    private(set) var requiresForceLogout: Bool = false

    var isLoggedIn: Bool {
        loggedInContainer != nil
    }

    /// The logged-in session container, or `nil` in any other state.
    var loggedInContainer: SessionContainer? {
        switch state {
        case .loggedIn(let container): return container
        case .loggedOut, .migrating:   return nil
        }
    }

    var requiresUpgrade: Bool {
        #if DEBUG
        return false // Debug builds never show the forced-upgrade gate.
        #else
        guard let minBuildNumber = unauthenticatedUserFlags?.minBuildNumber, minBuildNumber > 0 else {
            return false // No minimum requirement or server didn't provide one
        }

        guard let currentBuild = UInt32(AppMeta.build) else {
            return false // Can't parse build number, default to allowing access
        }

        return currentBuild < minBuildNumber
        #endif
    }

    @ObservationIgnored private let container: Container
    @ObservationIgnored private let client: Client
    @ObservationIgnored private let flipClient: FlipClient
    @ObservationIgnored private var poller: Poller?

    /// The server calls behind a registration or login. A seam for tests; the default goes to
    /// ``flipClient`` and ``client``.
    @ObservationIgnored var remote: AccountRemote

    /// What logout clears from the system outside the app's own storage. A seam for tests.
    @ObservationIgnored var systemTraces: SystemTraces = .live

    /// Whether login and logout record that a user is signed in, which the next launch reads to
    /// sign back in. A seam for tests; false in a scripted launch, whose account lives only in
    /// process memory.
    @ObservationIgnored var recordsLoginState: Bool = !SessionAuthenticator.isScriptedLaunch

    private static var isScriptedLaunch: Bool {
        #if DEBUG
        ScriptedMode.isArmed
        #else
        false
        #endif
    }

    /// Whether the server-gate poller is running.
    var isPolling: Bool { poller != nil }
    
    // MARK: - Init -
    
    init(container: Container) {
        self.container      = container
        self.client         = container.client
        self.flipClient     = container.flipClient
        self.accountManager = container.accountManager
        self.remote         = .live(client: container.client, flipClient: container.flipClient)

        // Update launch state.
        // This is a fresh install.
        let isFreshInstall = UserDefaults.launchCount == nil
        if isFreshInstall {
            logger.debug("First launch...")
        }

        UserDefaults.launchCount = (UserDefaults.launchCount ?? 0) + 1
        logger.debug("Launch count", metadata: ["count": "\(UserDefaults.launchCount!)"])

        // Poll server-driven gates that can block app use
        // (forced upgrade, forced logout on timelock unlock).
        startPolling()

        // Both UI tests and hosted unit tests boot the full AppDelegate
        // chain. In either case, skip auto-login and reset the keychain so
        // leftover state from a previous run can't quietly fire
        // `login + createAccounts` and trip the OCP antispam guard.
        guard !Container.isRunningTests else {
            // A scripted launch's keychain is in process memory, but these defaults are the device's.
            accountManager.nukeForUITesting(clearsCurrencyDefaults: !Self.isScriptedLaunch)
            state = .loggedOut
            return
        }

        SharedKeychainMigration.migrateOwnerKeyIfNeeded()

        initializeState { userAccount in
            self.resolveLaunch(of: userAccount, isFreshInstall: isFreshInstall)
        } didFindRecentAccount: { [weak self] description in
            guard let self else { return }

            // A stored user ID is only ever written after `login` and `createAccounts` have
            // both succeeded, so it is proof the account exists on the server and its accounts
            // are created. Everything needed to build the session is already on the device,
            // and the tabs appear without waiting for a request. `refreshRecentAccount` redoes
            // the login afterwards; ``checkForUnusableAccount`` covers an account the server
            // has since disowned, both on login and every 30s.
            if let userID = description.userID {
                let account = InitializedAccount(
                    keyAccount: description.account,
                    userID: userID
                )

                accountManager.set(keyAccount: description.account, userID: userID)
                completeLogin(with: account)
                Analytics.autoLoginComplete()

                Task { await self.refreshRecentAccount(description.account) }
                return
            }

            // Entries written before the user ID was stored have no way back to a
            // ``UserAccount`` but the server, so they still wait for it. One successful
            // launch backfills the ID and this branch stops being reached.
            Task {
                do {
                    let account = try await self.initialize(using: description.account.mnemonic, isRegistration: false, interactive: false)
                    self.completeLogin(with: account)
                    Analytics.autoLoginComplete()
                } catch {
                    self.logout()
                }
            }
        }
    }
    
    /// Launch with a current account: goes home, or holds the account in ``pendingOnboarding``
    /// when the app was killed before its onboarding finished.
    private func resolveLaunch(of userAccount: UserAccount, isFreshInstall: Bool) {
        let account = InitializedAccount(
            keyAccount: userAccount.keyAccount,
            userID: userAccount.userID
        )

        switch OnboardingProgress.launchRoute(for: userAccount.keyAccount.ownerPublicKey, isFreshInstall: isFreshInstall) {
        case .home:
            completeLogin(with: account)
        case .resumeOnboarding:
            logger.info("Resuming onboarding", metadata: ["owner": "\(account.keyAccount.ownerPublicKey)"])
            pendingOnboarding = account
            state = .loggedOut
            Task { await checkForUnusableAccount() }
        }
    }

    /// Hands a freshly authenticated account to the onboarding flow instead of opening the
    /// session, so permissions and the display name are checked before home.
    func beginOnboarding(with initializedAccount: InitializedAccount) {
        pendingOnboarding = initializedAccount
        state = .loggedOut
        Task { await checkForUnusableAccount() }
    }

    private func initializeState(count: Int = 0, didAuthenticate: @escaping (UserAccount) -> Void, didFindRecentAccount: @escaping (AccountDescription) -> Void) {
        logger.info("initializeState called", metadata: ["count": "\(count)"])
        
        let userAccount = accountManager.fetchCurrentUserAccount()
        if let userAccount = userAccount {
            didAuthenticate(userAccount)
            
            // Inserting a new version of this key account
            // will update the `lastSeen` date and the
            // device name that is currently using it. Passing the user ID also backfills
            // it onto entries stored before it was kept, which is what moves an account
            // off the blocking branch below.
            accountManager.upsert(
                keyAccount: userAccount.keyAccount,
                userID: userAccount.userID
            )
            
        } else {
            // Auto-attempt historical login only when wasLoggedIn is true.
            // Otherwise the silent login + createAccounts chain fires against
            // whichever historical entry sits in the keychain and trips the
            // OCP antispam guard.
            let wasLoggedIn = UserDefaults.wasLoggedIn == true
            let recentAccount = wasLoggedIn
                ? accountManager.fetchActiveHistorical(sortBy: .lastSeen).first
                : nil

            if let recentAccount {
                didFindRecentAccount(recentAccount)
            } else {
                state = .loggedOut

                if wasLoggedIn {

                    // Try a total of 6 times, first attempt +
                    // 5 more retries after that
                    if count <= 5 {
                        
                        // It's possible the keychain credentials
                        // haven't been decoded yet and aren't
                        // available. We'll wait 1 second and
                        // retry a few times.
                        Task {
                            try await Task.delay(seconds: 1)
                            let nextCount = count + 1
                            initializeState(
                                count: nextCount,
                                didAuthenticate: didAuthenticate,
                                didFindRecentAccount: didFindRecentAccount
                            )
                        }
                    }
                }
            }
        }
    }
    
    // MARK: - Polling -

    /// Polls server-driven state that gates app use. Fires immediately and
    /// then every 30s for the lifetime of the authenticator, covering both
    /// ``requiresUpgrade`` (always) and ``requiresForceLogout`` (once
    /// logged in or held in onboarding).
    private func startPolling() {
        // Hosted unit tests would otherwise send these fetches to mainnet for the whole run.
        guard !Container.isRunningUnitTests else { return }
        poller = Poller(seconds: 30, fireImmediately: true) { [weak self] in
            await self?.fetchUnauthenticatedUserFlags()
            await self?.checkForUnusableAccount()
        }
    }

    private func fetchUnauthenticatedUserFlags() async {
        do {
            let flags = try await flipClient.fetchUnauthenticatedUserFlags()
            self.unauthenticatedUserFlags = flags
        } catch {
            logger.error("Failed to fetch unauthenticated user flags", metadata: ["error": "\(error)"])
        }
    }

    /// Checks whether any of the user's primary accounts is in an unusable
    /// management state and, if so, latches ``requiresForceLogout`` to
    /// `true`. Covers an account held in onboarding as well as a logged-in
    /// one. No-op if there is neither or if already latched. Failures are
    /// logged but leave the cached value unchanged so transient errors
    /// don't flip the user into the force-logout modal.
    private func checkForUnusableAccount() async {
        guard !requiresForceLogout else { return }
        let owner: KeyPair
        if case .loggedIn(let sessionContainer) = state {
            owner = sessionContainer.session.ownerKeyPair
        } else if let pendingOnboarding {
            owner = pendingOnboarding.owner.authority.keyPair
        } else {
            return
        }

        do {
            let accounts = try await client.fetchPrimaryAccounts(owner: owner)
            guard accounts.contains(where: { !$0.managementState.isUsable }) else { return }
            self.requiresForceLogout = true
        } catch {
            logger.error("Failed to check for unusable account", metadata: ["error": "\(error)"])
        }
    }

    // MARK: - Session -

    private func createSessionContainer(container: Container, initializedAccount: InitializedAccount) -> SessionContainer {
        let owner = initializedAccount.owner
        let ownerPublicKey = owner.authority.keyPair.publicKey
        
        let database = container.databaseStore.database(for: ownerPublicKey)
        let rebuiltUnits = container.databaseStore.takeRebuiltUnits(for: ownerPublicKey)

        let historyController = HistoryController(
            container: container,
            database: database,
            owner: owner
        )
        historyController.sync()

        let ratesController = RatesController(
            container: container,
            database: database,
            sharedDefaults: DisplayCurrency.appGroupDefaults
        )

        let pushController = PushController(
            owner: owner.authority.keyPair,
            client: container.flipClient
        )

        let contactSyncController = ContactSyncController(
            client: container.flipClient,
            database: database,
            owner: owner
        )

        // Activate at bootstrap only once a phone is already verified. A new
        // user who granted contacts during onboarding but hasn't verified a
        // phone yet must not sync — or fire the "already on Flipcash" dialog —
        // before completing the Send phone step. In-screen activation handles
        // the post-verify case. Contacts access is deliberately not checked
        // here: `runSync()` gates on live status every pass, so changes made
        // in Settings are honored without a second, drift-prone check.
        Task.detached { [contactSyncController, database] in
            let storedProfile = (try? database.getProfile()) ?? nil
            guard storedProfile?.isPhoneVerified == true else { return }
            await MainActor.run {
                contactSyncController.activate()
            }
        }

        let session = Session(
            container: container,
            historyController: historyController,
            ratesController: ratesController,
            database: database,
            keyAccount: initializedAccount.keyAccount,
            owner: owner,
            userID: initializedAccount.userID,
            rebuiltUnits: rebuiltUnits
        )

        let walletConnection = WalletConnection(owner: owner, preferredLiquidityPool: { [weak session] in
            session?.userFlags?.preferredOnrampUsdcLiquidityPool ?? .unknown
        })

        let sessionContainer = SessionContainer(
            session: session,
            database: database,
            client: container.client,
            walletConnection: walletConnection,
            ratesController: ratesController,
            historyController: historyController,
            pushController: pushController,
            contactSyncController: contactSyncController,
            flipClient: container.flipClient,
            rebuiltUnits: rebuiltUnits
        )
        wireReactionAlerts(on: sessionContainer, toasts: container.toasts)
        wireChatCashBills(on: sessionContainer)
        wirePhotoPrefetch(on: sessionContainer)
        wireAccessKeyBackup(on: sessionContainer)
        return sessionContainer
    }

    /// Feeds balance updates to the Access Key prompt, returns its dismissal to the Groups root, and
    /// asks for push after the first message the server accepts (spec A2, A6, B3).
    private func wireAccessKeyBackup(on sessionContainer: SessionContainer) {
        let accessKeyBackup = sessionContainer.accessKeyBackup
        let pushController = sessionContainer.pushController
        let treatsAsFunded = { BetaFlags.shared.hasEnabled(.treatAccessKeyBackupAsFunded) }
        accessKeyBackup.observeFundingOverride(treatsAsFunded)
        let session = sessionContainer.session
        let collectionFunding = sessionContainer.collectionFunding
        let paymentRequests = sessionContainer.paymentRequests
        let coinbase = sessionContainer.coinbaseService.coinbase
        accessKeyBackup.hasPendingTopUpRecord = { [weak collectionFunding, weak paymentRequests, weak accessKeyBackup] in
            collectionFunding?.hasInFlightTopUp(
                standing: { paymentRequests?.standing(of: $0, at: .now) ?? .ended },
                orderFailed: {
                    await SessionCollectionTopUpper.orderFailed(
                        orderID: $0, ordering: coinbase, timeout: SessionCollectionTopUpper.launchOrderLookupTimeout
                    )
                },
                onResolved: { accessKeyBackup?.topUpRecordDidResolve() }
            ) ?? false
        }
        accessKeyBackup.rereadTopUpRecord = { [weak collectionFunding] in collectionFunding?.rereadLeftovers() }
        accessKeyBackup.requestBalanceRefresh = { [weak session] in session?.updateBalance() }
        session.observeBalances { [weak accessKeyBackup] holdings in
            accessKeyBackup?.balanceDidChange(holdings: holdings.map { .init(mint: $0.mint, quarks: $0.quarks) })
        }
        session.observeServerBalanceLoads { [weak accessKeyBackup] startedAt, holdings in
            accessKeyBackup?.serverBalanceDidLoad(holdings: holdings.map { .init(mint: $0.mint, quarks: $0.quarks) }, startedAt: startedAt)
        }
        accessKeyBackup.onPromptFinished = { [weak router = sessionContainer.appRouter] in
            router?.showTab(.chat)
        }
        let firstMessageAsk = FirstMessagePushAsk()
        let mentionInvites = sessionContainer.mentionInviteLedger
        sessionContainer.conversationController.messageAccepted = { [weak accessKeyBackup, weak pushController] in
            guard let accessKeyBackup else { return }
            // The send's mention-invite pass starts on the main actor before the status lookup
            // returns, so the trays it opens are already counted when the ask waits on them.
            let asked = await firstMessageAsk.messageAccepted(
                allowsPushAsk: { accessKeyBackup.allowsPushAsk },
                ready: { await mentionInvites.traysClosed() }
            )
            if asked {
                await pushController?.refreshAuthorizationStatus()
            }
        }
    }

    /// Points the live-stream photo prefetch at this session's blob service, chat keys and network.
    private func wirePhotoPrefetch(on sessionContainer: SessionContainer) {
        let session = sessionContainer.session
        let conversations = sessionContainer.conversationController
        let networkPath = container.networkPath
        conversations.photoPrefetcher = ChatPhotoPrefetcher(
            selfUserID: session.userID,
            mint: { [flipClient = container.flipClient, owner = session.ownerKeyPair] blobID, conversationID in
                try await flipClient.blobDownloadLink(blobID: blobID, owner: owner, accessContext: .chatMessage(conversationID))
            },
            decrypt: { [weak conversations] conversationID in
                await conversations?.mediaBlobDecrypt(for: conversationID)
            },
            network: { [weak networkPath] in
                let state = networkPath?.state ?? .unknown
                return ChatPhotoPrefetchNetwork(
                    connected: state.status == .satisfied,
                    constrained: state.isConstrained,
                    expensive: state.isExpensive
                )
            },
            isMuted: { [weak conversations] conversationID in
                conversations?.isMuted(conversationID: conversationID) ?? false
            },
            screen: {
                // The width a chat's transcript lays out at: the window it fills.
                let window = UIApplication.shared.currentKeyWindow
                return ChatPhotoPrefetcher.Screen(
                    rowWidth: window?.bounds.width ?? UIScreen.main.bounds.width,
                    scale: window?.screen.scale ?? UIScreen.main.scale
                )
            }
        )
    }

    /// Points the received-bill-in-chat flow at this session's bill, router and rates.
    private func wireChatCashBills(on sessionContainer: SessionContainer) {
        let session = sessionContainer.session
        let conversations = sessionContainer.conversationController
        let router = sessionContainer.appRouter
        let ratesController = sessionContainer.ratesController
        let bills = ChatCashBillController(selfUserID: session.userID)
        bills.openConversationID = { [weak conversations] in conversations?.visibleConversationID }
        bills.somethingOnTop = { [weak session, weak router] in
            // A dialog draws in its own window. Any view controller presented from the root is a
            // sheet, the media viewer, or this chat's own sheet; the router's list catches a sheet
            // still on its way up.
            session?.dialogItem != nil
                || !(router?.presentedSheets.isEmpty ?? true)
                || UIApplication.shared.currentKeyWindow?.rootViewController?.presentedViewController != nil
        }
        bills.isBillShowing = { [weak session] in session?.isShowingBill ?? false }
        bills.verifiedState = { [weak ratesController] amount in
            guard let ratesController else { return nil }
            ratesController.ensureMintSubscribed(amount.mint)
            return await ratesController.awaitVerifiedState(for: amount.nativeAmount.currency, mint: amount.mint)
        }
        bills.present = { [weak session] description in session?.showCashBill(description) }
        session.onCashBillDismissed = { [weak bills] in bills?.billDidClose() }
        conversations.chatCashBills = bills
    }

    /// Points the in-app reaction pill at this session's chats, rates and router. The pill draws
    /// through the app's toast host; its tap opens the chat at the reacted message.
    private func wireReactionAlerts(on sessionContainer: SessionContainer, toasts: ToastController) {
        let alerts = ReactionAlertController(
            pill: toasts.alerts,
            selfUserID: sessionContainer.session.userID,
            conversations: sessionContainer.conversationController
        )
        alerts.canPresent = { [weak toasts] in toasts?.canPresentAlert ?? false }
        alerts.displayCurrency = { [weak ratesController = sessionContainer.ratesController] in
            ratesController?.displayCurrency ?? DisplayCurrency(currency: .usd, rates: [:])
        }
        alerts.knownName = { [weak knownAuthors = sessionContainer.knownAuthors] userID in
            guard let knownAuthors else { return nil }
            if knownAuthors.snapshot.membersByUserID[userID] == nil {
                await knownAuthors.resolve([userID])
            }
            return knownAuthors.snapshot.membersByUserID[userID]?.displayName
        }
        alerts.avatarData = { [weak sessionContainer] userID in
            guard let sessionContainer else { return nil }
            if let data = sessionContainer.profileAvatars.data(for: userID) { return data }
            let rosterMember = sessionContainer.conversationController.conversations
                .lazy
                .flatMap(\.members)
                .first { $0.userID == userID && $0.profilePicture != nil }
            guard let picture = (rosterMember ?? sessionContainer.knownAuthors.snapshot.membersByUserID[userID])?.profilePicture else {
                return nil
            }
            await sessionContainer.profileAvatars.load(userID: userID, picture: picture)
            return sessionContainer.profileAvatars.data(for: userID)
        }
        alerts.openMessage = { [weak sessionContainer] conversationID, messageID in
            guard let sessionContainer else { return }
            // The alert is only ever for a chat the user posted in, so it is a member's transcript.
            sessionContainer.appRouter.navigate(to: .chatMessage(conversationID, MessageLanding(messageID: messageID, returnTo: nil)))
        }
        sessionContainer.conversationController.reactionAlerts = alerts
    }
    
    // MARK: - Login -
    
    /// Registers or logs in. `interactive` is true when the user just asked for this login
    /// (seed entry, account picker, deep link) and false for a silent relaunch; interactive
    /// logins and registrations reopen the account's onboarding marker.
    func initialize(using mnemonic: MnemonicPhrase, isRegistration: Bool, interactive: Bool = true) async throws -> InitializedAccount {
        loginButtonState = .loading
        defer {
            loginButtonState = .normal
        }

        do {
            return try await authenticate(
                using: mnemonic,
                isRegistration: isRegistration,
                marksOnboardingIncomplete: isRegistration || interactive
            )
        } catch {
            ErrorReporting.captureError(
                error,
                reason: isRegistration ? "Failed to register" : "Failed to login"
            )
            throw error
        }
    }

    /// Registers or logs the owner in and makes sure its accounts exist, without touching
    /// ``loginButtonState`` or reporting the failure. ``initialize`` adds both for a login
    /// the user is watching; ``refreshRecentAccount`` wants neither.
    ///
    /// - Parameter marksOnboardingIncomplete: writes the account's onboarding marker as `false`
    ///   before the account becomes current, so a kill between the two relaunches into onboarding
    ///   instead of home. Written after instead, that window skips onboarding for good.
    private func authenticate(using mnemonic: MnemonicPhrase, isRegistration: Bool, marksOnboardingIncomplete: Bool) async throws -> InitializedAccount {
        let derivedKey: DerivedKey = .derive(
            using: .primary(),
            mnemonic: mnemonic
        )
        
        let keyAccount = KeyAccount(
            mnemonic: mnemonic,
            derivedKey: derivedKey
        )
        
        let cluster = AccountCluster(
            authority: derivedKey,
            mint: .usdf, // Initial account is always USDF
            timeAuthority: .usdcAuthority
        )
        
        let userID: UserID

        // Register/login first: the OCP antispam guard for createAccounts
        // requires the owner to already exist as a Flipcash user.
        if isRegistration {
            userID = try await remote.register(keyAccount.owner)
        } else {
            userID = try await remote.login(keyAccount.owner)
        }

        // No-op when accounts already exist.
        try await remote.createPrimaryAccounts(cluster)

        if marksOnboardingIncomplete {
            OnboardingProgress.setCompleted(false, owner: keyAccount.ownerPublicKey)
        }

        accountManager.set(
            keyAccount: keyAccount,
            userID: userID
        )

        logger.debug("Owner", metadata: ["owner": "\(keyAccount.ownerPublicKey)"])

        return InitializedAccount(
            keyAccount: keyAccount,
            userID: userID
        )
    }

    /// Redoes, once the tabs are already up, the login the fast launch path skipped: it
    /// refreshes the stored user ID and recreates accounts an interrupted launch left
    /// missing.
    ///
    /// Only a denied login ends the session. The blocking path this replaces logged out on
    /// any thrown error, which meant a returning user lost their session to a failed
    /// request; here that case is a warning and the next launch tries again.
    private func refreshRecentAccount(_ keyAccount: KeyAccount) async {
        do {
            _ = try await authenticate(using: keyAccount.mnemonic, isRegistration: false, marksOnboardingIncomplete: false)
        } catch ErrorLoginAccount.denied {
            logger.error(
                "Login denied for a stored account, logging out",
                metadata: ["owner": "\(keyAccount.ownerPublicKey)"]
            )
            logout()
        } catch {
            logger.warning(
                "Background account refresh failed",
                metadata: ["error": "\(error)"]
            )
        }
    }
    
    /// Builds the session for `initializedAccount` and shows the home screen on `HomeTab.initial`.
    func completeLogin(with initializedAccount: InitializedAccount) {
        logger.info("completeLogin", metadata: ["owner": "\(initializedAccount.keyAccount.ownerPublicKey)"])
        
        let session = createSessionContainer(
            container: container,
            initializedAccount: initializedAccount
        )
        
        pendingOnboarding = nil
        state = .loggedIn(session)
        session.quickActionsController.configure()
        if recordsLoginState {
            UserDefaults.wasLoggedIn = true
        }

        Analytics.setIdentity(initializedAccount.userID)

        // Mint metadata lives in the session's local cache, so the symbol lookup can
        // only be wired once a session exists. Weak: the resolver outlives a logout,
        // and a stale session must not be kept alive by an analytics closure.
        let sessionModel = session.session
        Analytics.tokenSymbolResolver = { [weak sessionModel] base58 in
            guard let mint = try? PublicKey(base58: base58) else { return nil }
            return sessionModel?.storedMintMetadata(for: mint)?.symbol
        }

        Task { await checkForUnusableAccount() }
    }
    
    func switchAccount(to mnemonic: MnemonicPhrase) {
        Task {
            loginButtonState = .loading
            // State is changed back to .normal
            // within initialize()
            
            logout()
            try await Task.delay(seconds: 1)
        
            beginOnboarding(
                with: try await initialize(
                    using: mnemonic,
                    isRegistration: false
                )
            )
        }
    }
    
    func deleteAndLogout() {
        if let container = loggedInContainer {
            accountManager.setDeleted(
                ownerPublicKey: container.session.owner.authorityPublicKey,
                deleted: true
            )
            logout()
        }
    }
    
    #if DEBUG
    /// Installs a local session for logout tests without starting login or account sync.
    convenience init(container: Container, loggedIn session: SessionContainer) {
        self.init(container: container)
        state = .loggedIn(session)
    }
    #endif

    func logout() {
        if let container = loggedInContainer {
            container.paymentRequests.prepareForLogout()
            container.session.prepareForLogout()
            container.pushController.prepareForLogout()
            container.usdcSweepOperation.cancel()
            container.depositCredit.stop()
            container.conversationController.stop()
            container.chatSpotlightIndexer.stop()
            QuickActionsController.clear()
        }

        accountManager.resetForLogout()

        // A developer's Coinbase override belongs to the account they were testing with.
        BetaFlags.shared.clearCoinbaseOverride()

        // Drop cached notification previews — they hold chat text in cleartext in the App Group.
        NotificationPreviewCache.clear()

        // The same text sits in the pushes still in Notification Center, and the chats donated to
        // Siri and the Share sheet keep naming the account's contacts and groups.
        systemTraces.removeDeliveredNotifications()
        systemTraces.deleteDonatedInteractions()

        // Drop every cached blob for the same reason: other people's photographs, unencrypted, in a
        // container the next account on the device reads from.
        BlobCache.clearAll()
        ChatMediaImageSource.clearCaches()
        // Photo downloads also land in the URL caches, as the responses that carried them.
        URLCache.shared.removeAllCachedResponses()
        RemoteImageCache.clear()
        ChatRowHeightCache.shared.removeAll()

        // Drop the locally collected onramp email — it must not leak into
        // another account's Coinbase orders.
        CoinbaseOrderEmail.unverifiedEmail = nil

        AccessKeyRefusedTapMarker.clear()

        pendingOnboarding = nil
        state = .loggedOut
        requiresForceLogout = false
        if recordsLoginState {
            UserDefaults.wasLoggedIn = false
        }

        logger.debug("Logged out")
    }
}

// MARK: - SessionContainer -

@Observable
final class SessionContainer {

    let session: Session
    let database: Database
    let walletConnection: WalletConnection
    let ratesController: RatesController
    let historyController: HistoryController
    let pushController: PushController
    let contactSyncController: ContactSyncController
    let flipClient: FlipClient
    let onrampDeeplinkInbox: OnrampDeeplinkInbox
    let verificationCoordinator: VerificationCoordinator
    let coinbaseService: CoinbaseService
    let appRouter: AppRouter
    let usdcSweepOperation: UsdcSweepOperation
    /// The USDC deposit the user is waiting on, and its "You deposited" bill.
    let depositWait: DepositWait
    /// Refreshes the balance until a swept deposit's credit shows, so the bill follows the credit.
    let depositCredit: DepositCreditObserver
    let quickActionsController: QuickActionsController
    let conversationController: ConversationController
    let blocklistController: BlocklistController
    /// Answers the mention picker's searches in group chats.
    let rosterSearch: any RosterSearchSource
    let chatSpotlightIndexer: ChatSpotlightIndexer
    let profileAvatars: ProfileAvatarStore
    /// Identities for chat senders the chat's own roster leaves out — see ``KnownAuthorDirectory``.
    let knownAuthors: KnownAuthorDirectory
    /// The in-progress profile setup, shared by every stack that can push its screens.
    let profileCreationState = ProfileCreationState()
    /// Fills cash link cards in for chat transcripts. Container-scoped so a link shared into two
    /// conversations is looked up once, and holding a `GiftCardAccountReading` rather than the
    /// `Client` it was built from — rendering a card must never reach a path that claims it.
    let linkCardResolver: LinkCardResolver
    /// What the resolver has already answered, on the main actor — see ``LinkCardMemo``. Scoped
    /// beside the resolver because it remembers the same answers; a transcript seeds its first
    /// paint from this so a chat opened again does not flash an unresolved card it already knows.
    let linkCardMemo: LinkCardMemo
    /// Fetches a linked page's head for the preview a sent message carries, through the pinned client.
    let linkMetadataSource: any LinkMetadataSource = PinnedLinkMetadataSource()
    /// What a link card in a transcript asks for its contents — see ``LinkCardFeed``. Lazy so it
    /// can read the resolver and memo built alongside it; container-scoped for the same reason they
    /// are, so a card recycled mid-lookup does not take the answer with it.
    @ObservationIgnored private(set) lazy var linkCardFeed = LinkCardFeed(
        resolver: linkCardResolver,
        memo: linkCardMemo,
        claims: session.cashLinkClaims,
        groups: GroupLinkPresenter(avatars: profileAvatars, storedRules: { [conversationController] id in
            conversationController.conversation(withID: id)?.rules
        }),
        users: UserLinkPresenter(avatars: profileAvatars),
        messagePhotos: { [flipClient, owner = session.ownerKeyPair, conversationController] photo, chatID in
            guard let blobID = photo.blobID,
                  let url = try? await flipClient.blobDownloadURL(blobID: blobID, owner: owner, accessContext: .chatMessage(chatID))
            else { return nil }
            guard let sealed = photo.sealed else { return ChatMediaLocation(url: url, caches: .shared) }
            guard let decrypt = await conversationController.mediaBlobDecrypt(for: chatID) else { return nil }
            return ChatMediaLocation(url: url, caches: .shared) { try decrypt($0, blobID, sealed) }
        },
        chatAvatars: { [profileAvatars, conversationController] chatID in
            guard let conversation = conversationController.conversation(withID: chatID) else { return nil }
            let avatar = conversation.avatar(excluding: conversationController.selfUserID)
            await profileAvatars.load(avatar.subject, picture: avatar.picture)
            return profileAvatars.data(for: avatar.subject)
        },
        cachedChatAvatars: { [profileAvatars, conversationController] chatID in
            guard let conversation = conversationController.conversation(withID: chatID) else { return nil }
            return profileAvatars.data(for: conversation.avatar(excluding: conversationController.selfUserID).subject)
        },
        displayCurrency: { [weak ratesController] in ratesController?.balanceCurrency }
    )

    /// Lazy so it can capture the container it reads its dependencies from;
    /// observation-ignored because `TipFlow` is itself observable and the
    /// reference never changes.
    @ObservationIgnored private(set) lazy var tipFlow = TipFlow(sessionContainer: self)

    /// The in-progress currency the creation wizard is editing. Session-scoped
    /// rather than owned by the wizard's navigation destination, which is
    /// destroyed by any pop — an edge swipe out of the wizard used to discard
    /// the name, icon and description with it. `CurrencyCreationSummaryScreen`
    /// resets it when a new creation starts.
    let currencyCreation = CurrencyCreationState()

    /// Every chat's half-written message. Session-scoped for the same reason `currencyCreation`
    /// is — `ConversationScreen`'s `@State` dies with any pop — and disk-backed on top, because a
    /// background app killed under memory pressure is indistinguishable from walking out and back.
    ///
    /// Owner-scoped on disk, so logout leaves it alone: the next account cannot read this one's
    /// file, and coming back to this one is meant to find its drafts where the database is.
    let chatDrafts: ChatDraftStore

    /// The chats the user has archived. In the App Group container, unlike `chatDrafts`, because the
    /// NotificationService extension reads it to decide whether a push may interrupt.
    let chatArchive: ChatArchiveStore

    /// The chats the user has marked unread, on this device only. Kept per account: logout leaves
    /// the file, so signing back in to the same account shows its marks again.
    let chatMarkedUnread: any ChatMarkedUnreadStore

    /// The signed-in user's private-group chat keys, in memory and reopened from the stored envelope or the server.
    let groupKeys: GroupKeyEnvelopes

    /// The private groups the signed-in user has asked to join.
    let lobbyRequests: LobbyRequests
    let hostedLobbies: HostedLobbies

    /// The members of the private groups the signed-in user has opened, kept live from the stream.
    let groupRosters: GroupRosters

    /// Who is restricted in the groups the signed-in user moderates, for the Members swipe and member tray.
    let groupRestrictions: GroupRestrictions

    /// Reads, makes and revokes a hosted private group's invite links, for ``GroupInviteLinks``.
    let inviteLinks: GroupInviteLinks.Service
    /// The one ``GroupInviteLinks`` per hosted group, shared by the create flow, the group-ready card and Manage Invites.
    let groupInviteLinks: GroupInviteLinksRegistry
    /// Which hosted groups' link cards show the plain link (Approve New Members), on this device.
    let approveNewMembers: ApproveNewMembers
    /// Who this run's mention invites have offered, and who no paid invite may charge again.
    let mentionInviteLedger = MentionInviteLedger()
    let inviteLanding: GroupInviteLanding

    /// The group payment requests the signed-in user's private chats carry, refetched by the chat screen.
    let paymentRequests: PaymentRequests

    /// The emoji the signed-in user reacts with most, for the reaction strip and picker.
    let recentReactions: RecentReactionsStore

    /// The public groups the signed-in user features on their profile.
    let featuredGroups: FeaturedGroups

    /// The chats the signed-in user opened from Chats Search, for its Recent row.
    let chatSearchRecents: ChatSearchRecents

    /// The currencies `Discover` last returned, which Chats Search filters by name.
    let discoveredCurrencies: DiscoveredCurrencies

    /// When the blocking Access Key backup prompt presents, and whether push asks may show.
    let accessKeyBackup: AccessKeyBackupCoordinator

    /// What collection payments and their Access Key holds remember across launches, per user.
    let collectionFunding: CollectionFundingStore

    init(
        session: Session,
        database: Database,
        client: Client,
        walletConnection: WalletConnection,
        ratesController: RatesController,
        historyController: HistoryController,
        pushController: PushController,
        contactSyncController: ContactSyncController,
        flipClient: FlipClient,
        rebuiltUnits: Set<StoreUnit> = [],
        fundingDefaults: UserDefaults = .standard
    ) {
        self.session = session
        self.database = database
        let collectionFunding = CollectionFundingStore(userID: session.userID, defaults: fundingDefaults)
        self.collectionFunding = collectionFunding
        self.accessKeyBackup = AccessKeyBackupCoordinator(
            owner: session.keyAccount.ownerPublicKey,
            startedInGroupMoney: OnboardingProgress.startedInGroupMoney(owner: session.keyAccount.ownerPublicKey)
        )
        self.walletConnection = walletConnection
        self.ratesController = ratesController
        self.historyController = historyController
        self.pushController = pushController
        self.contactSyncController = contactSyncController
        self.flipClient = flipClient
        let deeplinkInbox = OnrampDeeplinkInbox()
        self.onrampDeeplinkInbox = deeplinkInbox
        self.verificationCoordinator = VerificationCoordinator(
            session: session,
            flipClient: flipClient,
            deeplinkInbox: deeplinkInbox
        )

        // Construct the Coinbase CDP API client with a bearer-token provider
        // that mints a fresh JWT (URI-bound to method+path) on each call via
        // `flipClient.fetchCoinbaseOnrampJWT`.
        let coinbaseApiKey = (try? InfoPlist.value(for: "coinbase").value(for: "apiKey").string()) ?? ""
        let owner = session.ownerKeyPair

        self.linkCardMemo = LinkCardMemo()
        let coinbase = Coinbase(configuration: .init(bearerTokenProvider: { [weak flipClient] method, path in
            guard let flipClient, !coinbaseApiKey.isEmpty else {
                throw MissingCoinbaseApiKey()
            }
            return try await flipClient.fetchCoinbaseOnrampJWT(
                apiKey: coinbaseApiKey,
                owner: owner,
                method: method,
                path: path
            )
        }))
        self.coinbaseService = CoinbaseService(coinbase: coinbase)

        self.appRouter = AppRouter()

        // External USDC deposits land in the user's plain USDC ATA; this
        // operation sweeps them into USDF on every app-active transition.
        // Wired into AppDelegate.scenePhaseChanged(.active).
        let depositWait = DepositWait()
        self.depositWait = depositWait
        // The bill waits for the credit: the observer refreshes the balance until the Dollars
        // rise above what they were before the sweep. A session restored in the background starts
        // paused; the next scene activation resumes it.
        let depositCredit = DepositCreditObserver(
            wait: depositWait,
            owner: owner.publicKey,
            refresh: { [weak session] in try await session?.fetchBalance() },
            dollarsBalance: { [weak session] in session?.balance(for: .usdf)?.quarks },
            paused: UIApplication.shared.applicationState == .background
        )
        self.depositCredit = depositCredit
        self.usdcSweepOperation = UsdcSweepOperation(
            accountFetcher: client,
            swapper: client,
            ownerKeyPair: owner,
            timer: session.addMoneyTimer,
            // Fetched from the server, not the cached balance: the credit is a rise above it.
            dollarsBalance: { [weak session] in
                guard let session else { return nil }
                return await UsdcSweepOperation.dollarsAfterRefresh(
                    refresh: { try await session.fetchBalance() },
                    read: { await session.balance(for: .usdf)?.quarks }
                )
            },
            onSweepCompleted: { [weak session] report in
                await session?.updatePostTransaction()
                await depositWait.sweepLanded(report)
                await depositCredit.start()
            }
        )

        self.quickActionsController = QuickActionsController()

        let chatDrafts = ChatDraftStore(
            directory: .applicationSupportDirectory,
            owner: owner.publicKey
        )
        self.chatDrafts = chatDrafts

        let chatArchive = ChatArchiveStore(
            directory: ChatArchiveFile.appGroupDirectory ?? .applicationSupportDirectory,
            owner: owner.publicKey
        )
        self.chatArchive = chatArchive

        let chatMarkedUnread = LocalChatMarkedUnreadStore(
            directory: .applicationSupportDirectory,
            owner: owner.publicKey
        )
        self.chatMarkedUnread = chatMarkedUnread

        let groupKeys = GroupKeyEnvelopes(
            sealer: SharedCoreGroupKeySealer(),
            owner: session.ownerKeyPair,
            selfUserID: session.userID,
            setEnvelope: { [flipClient, owner = session.ownerKeyPair] conversationID, envelope in
                try await flipClient.setKeyEnvelope(owner: owner, conversationID: conversationID, keyEnvelope: envelope)
            },
            getEnvelope: { [flipClient, owner = session.ownerKeyPair] conversationID in
                try await flipClient.getKeyEnvelope(owner: owner, conversationID: conversationID)
            },
            resolveKey: { [flipClient, owner = session.ownerKeyPair] userID in
                try await flipClient.resolveUserID(userID, owner: owner)
            },
            envelopeStore: database
        )
        self.groupKeys = groupKeys

        self.lobbyRequests = LobbyRequests(
            owner: owner.publicKey,
            enterLobby: { [flipClient, owner = session.ownerKeyPair] conversationID in
                try await flipClient.enterLobby(owner: owner, conversationID: conversationID)
            },
            leaveLobby: { [flipClient, owner = session.ownerKeyPair] conversationID in
                try await flipClient.leaveLobby(owner: owner, conversationID: conversationID)
            }
        )

        let chatClient = EncryptedChatClient(
            client: flipClient,
            storedConversation: { [database] conversationID in
                try? database.conversation(withID: conversationID)
            },
            keyring: ChatKeyring(
                owner: session.ownerKeyPair,
                selfUserID: session.userID,
                resolveKey: { [flipClient, owner = session.ownerKeyPair] userID in
                    try await flipClient.resolveUserID(userID, owner: owner)
                },
                groupKey: { [groupKeys] conversationID, creator in
                    try await groupKeys.groupKey(for: conversationID, creator: creator)
                }
            )
        )
        #if DEBUG
        // The client itself unless the process was launched with `--typing-benchmark`.
        let streaming = ChatTypingBenchmark.streaming(wrapping: chatClient)
        #else
        let streaming: any ConversationEventStreaming = chatClient
        #endif
        let conversationController = ConversationController(
            fetching: chatClient,
            membership: flipClient,
            viewerSettings: chatClient,
            messaging: chatClient,
            streaming: streaming,
            contactNaming: contactSyncController,
            database: database,
            owner: session.ownerKeyPair,
            selfUserID: session.userID
        )
        // Chat cash arrives in the sender's native currency; the counters are USD.
        // Wired before `start()` so the first delivered message already normalises.
        conversationController.receipts.usdRate = { [weak ratesController] currency in
            ratesController?.rate(for: currency)
        }
        // A group chat's listener rules gate reading, so a chat the user doesn't qualify for has
        // nothing to fetch — `GetMessages`, `GetDelta` and `AdvancePointer` all answer `DENIED`.
        // Evaluating the gate here keeps those round trips, and the reports they'd produce, off the
        // wire. Wired before `start()` so the cache-seeded feed is already gated.
        conversationController.gateConversation = { [weak session, weak ratesController] conversation in
            guard let session else { return .open }
            return conversationGate(
                session: session,
                rules: conversation.rules,
                creator: conversation.creator,
                rates: ratesController?.cachedRates ?? [:]
            )
        }
        // Wired before `start()`: leaving or blocking a chat drops its draft, and a send that fails
        // puts its text back — none of which the controller can do before it has the store.
        conversationController.chatDrafts = chatDrafts
        conversationController.chatArchive = chatArchive
        conversationController.chatMarkedUnread = chatMarkedUnread
        conversationController.lobbyRequests = lobbyRequests
        // Same owner-scoped placement as the drafts; a photo whose send a kill interrupted comes back
        // through `start()`, which needs the uploader to finish it.
        conversationController.pendingMedia = PendingMediaStore(
            directory: .applicationSupportDirectory,
            owner: owner.publicKey
        )
        conversationController.restoredPhotoUploader = { [weak conversationController, session, flipClient] conversationID in
            var uploader = ChatMediaUploader(blob: SessionChatMediaBlobStore(session: session, flipClient: flipClient))
            uploader.seal = { try await conversationController?.photoSeal(for: conversationID) }
            return uploader
        }
        let recentReactions = RecentReactionsStore(owner: owner.publicKey)
        self.recentReactions = recentReactions
        self.chatSearchRecents = ChatSearchRecents(owner: owner.publicKey)
        self.approveNewMembers = ApproveNewMembers(owner: owner.publicKey)
        self.discoveredCurrencies = DiscoveredCurrencies(discover: { client.discoverCurrencies(category: $0) })
        self.featuredGroups = FeaturedGroups(fetching: { [weak flipClient] username in
            guard let flipClient else { return [] }
            return try await flipClient.getFeaturedGroups(owner: owner, username: username)
        }, fillingCovers: { [weak conversationController] groups in
            await conversationController?.fullConversations(for: groups) ?? [:]
        })
        conversationController.reactions.recents = recentReactions
        conversationController.start()
        self.conversationController = conversationController

        let knownAuthors = KnownAuthorDirectory(database: database, flipClient: flipClient, owner: session.ownerKeyPair)
        self.knownAuthors = knownAuthors
        let viewerAmount: @Sendable (ExchangedFiat) async -> FiatAmount = { [weak ratesController] fiat in
            await MainActor.run { ratesController?.displayCurrency.amount(fiat) } ?? fiat.nativeAmount
        }
        self.linkCardResolver = LinkCardResolver(
            cashLookup: LinkCardResolver.giftCardLookup(reader: client, viewer: owner, viewerAmount: viewerAmount),
            mintLookup: LinkCardResolver.mintLookup(reader: client),
            groupLookup: LinkCardResolver.groupLookup(chats: flipClient, mints: client, viewer: owner),
            inviteLookup: LinkCardResolver.inviteLookup(invites: flipClient, mints: client, viewer: owner),
            userLookup: LinkCardResolver.userLookup(profiles: flipClient, viewer: owner, viewerID: session.userID),
            messageLookup: LinkCardResolver.messageLookup(
                chats: flipClient,
                messages: chatClient,
                mints: client,
                owner: owner,
                viewer: MessageLinkViewer(controller: conversationController, knownAuthors: knownAuthors, userID: session.userID, viewerAmount: viewerAmount),
                cashLinks: LinkCardResolver.giftCardLookup(reader: client, viewer: owner, viewerAmount: viewerAmount)
            )
        )

        let blocklistController = BlocklistController(
            fetching: FlipBlocklisting(flipClient: flipClient, owner: owner),
            database: database
        )
        self.blocklistController = blocklistController
        let mentionSearch = ServerMentionSearch(
            fetching: flipClient,
            owner: owner,
            blockedUserIDs: { [weak blocklistController] in
                Set(blocklistController?.blockedUsers.map(\.userID) ?? [])
            },
            cache: ServerMentionSearch.profileCache(in: database)
        )
        conversationController.mentionSearch = mentionSearch

        let hostedLobbies = HostedLobbies(
            getMembers: { [flipClient, owner = session.ownerKeyPair] conversationID in
                let members = try await flipClient.getLobbyMembers(owner: owner, conversationID: conversationID)
                #if DEBUG
                if members.isEmpty, let stub = HostedLobbies.stubbedMembers() { return stub }
                #endif
                return members
            },
            wrapKey: { [groupKeys = self.groupKeys] recipient, conversationID in
                try await groupKeys.wrap(for: recipient, in: conversationID)
            },
            admitMember: { [flipClient, owner = session.ownerKeyPair] conversationID, userID, envelope in
                try await flipClient.admitLobbyMember(owner: owner, conversationID: conversationID, userID: userID, keyEnvelope: envelope)
            },
            denyMember: { [flipClient, owner = session.ownerKeyPair] conversationID, userID in
                try await flipClient.denyLobbyMember(owner: owner, conversationID: conversationID, userID: userID)
            }
        )
        conversationController.hostedLobbies = hostedLobbies
        self.hostedLobbies = hostedLobbies

        let groupRosters = GroupRosters(
            getRoster: { [flipClient, owner = session.ownerKeyPair] conversationID in
                let page = try await flipClient.getRoster(owner: owner, conversationID: conversationID)
                return GroupRosters.RosterRead(members: page.members, version: page.rosterSummary.version)
            }
        )
        conversationController.groupRosters = groupRosters
        self.groupRosters = groupRosters
        // A pending DM's first photos go only while the same checks the pending DM ran still pass,
        // including after a relaunch, when the screen that sent them is gone.
        conversationController.sealedDMSendMayGo = { [weak conversationController, weak blocklistController, weak groupRosters, session, flipClient] sealed, chatID in
            guard let conversationController, let blocklistController, let groupRosters,
                  let recipient = sealed.recipient else { return false }
            let opener = PendingDMOpener(
                session: session,
                conversationController: conversationController,
                blocklist: blocklistController,
                rosters: groupRosters,
                starter: SessionDMStarter(session: session, flipClient: flipClient)
            )
            return opener.photoMayGo(into: chatID, recipient: recipient, startedWith: sealed.startedWith, owner: conversationController.selfUserID)
        }
        conversationController.sealedDMProofLoad = { [weak conversationController, weak blocklistController, weak groupRosters, session, flipClient] sealed, _ in
            guard let conversationController, let blocklistController, let groupRosters,
                  let recipient = sealed.recipient else { return }
            let opener = PendingDMOpener(
                session: session,
                conversationController: conversationController,
                blocklist: blocklistController,
                rosters: groupRosters,
                starter: SessionDMStarter(session: session, flipClient: flipClient)
            )
            await opener.loadPhotoProof(recipient: recipient, startedWith: sealed.startedWith)
        }

        self.groupRestrictions = GroupRestrictions(
            getRestrictedUsers: { [flipClient, owner = session.ownerKeyPair] conversationID in
                try await flipClient.getRestrictedUsers(owner: owner, conversationID: conversationID)
            }
        )

        self.inviteLanding = GroupInviteLanding(service: .init(
            owner: session.ownerKeyPair,
            selfUserID: session.userID,
            getInvite: { [flipClient, owner = session.ownerKeyPair] token in
                try await flipClient.getInvite(owner: owner, token: token)
            },
            getRoster: { [flipClient, owner = session.ownerKeyPair] conversationID, token in
                try await flipClient.getRoster(owner: owner, conversationID: conversationID, inviteToken: token)
            },
            join: { [conversationController] conversationID, invite in
                try await conversationController.join(conversationID: conversationID, invite: invite)
            },
            isMember: { [conversationController] conversationID in
                conversationController.conversation(withID: conversationID).map { conversationController.isMember(of: $0) } ?? false
            }
        ))

        let inviteSealer = SharedCoreInviteSealer()
        self.inviteLinks = GroupInviteLinks.Service(
            selfUserID: session.userID,
            list: { [flipClient, owner = session.ownerKeyPair] conversationID in
                try await flipClient.getChatInvites(owner: owner, conversationID: conversationID)
            },
            create: { [flipClient, groupKeys, conversationController, owner = session.ownerKeyPair] conversationID, secret, maxUses, expiresAt in
                let creator = conversationController.conversation(withID: conversationID)?.creator
                let groupKey = try await groupKeys.groupKey(for: conversationID, creator: creator)
                let mint = try inviteSealer.mint(secret: secret, owner: owner, conversationID: conversationID, groupKey: groupKey)
                return try await flipClient.createInvite(
                    owner: owner,
                    conversationID: conversationID,
                    token: mint.token,
                    keyEnvelope: mint.keyEnvelope,
                    secretEnvelope: mint.secretEnvelope,
                    maxUses: maxUses,
                    expiresAt: expiresAt
                )
            },
            revoke: { [flipClient, owner = session.ownerKeyPair] conversationID, inviteID in
                try await flipClient.revokeInvite(owner: owner, conversationID: conversationID, inviteID: inviteID)
            },
            secret: { [owner = session.ownerKeyPair] invite in
                inviteSealer.secret(of: invite, owner: owner)
            },
            link: { secret in
                try? inviteSealer.link(secret: secret)
            },
            newSecret: {
                inviteSealer.newSecret()
            }
        )
        self.groupInviteLinks = GroupInviteLinksRegistry(service: self.inviteLinks)
        self.paymentRequests = PaymentRequests(
            getChatPage: { [flipClient, owner = session.ownerKeyPair] conversationID, section, pageSize in
                try await flipClient.getChatPaymentRequestsPage(
                    owner: owner,
                    conversationID: conversationID,
                    section: section,
                    pageSize: pageSize,
                    pagingToken: nil
                ).requests
            },
            getRequest: { [flipClient, owner = session.ownerKeyPair] id in
                let fetched = try await flipClient.getPaymentRequest(owner: owner, id: id)
                return (fetched.request, fetched.paymentIntentID, fetched.callerPayer)
            },
            openingSeal: { [conversationController] conversationID in
                await conversationController.openingSeal(for: conversationID)
            },
            storedSeal: { [groupKeys, selfUserID = session.userID] conversationID in
                // Built as ChatKeyring builds a group's seal.
                groupKeys.storedKey(for: conversationID).map {
                    ChatSeal(cipher: DefaultChatCipher.shared, groupKey: $0, conversationID: conversationID, selfUserID: selfUserID)
                }
            },
            create: { [flipClient, owner = session.ownerKeyPair] key, conversationID, split in
                try await flipClient.createPaymentRequest(owner: owner, idempotencyKey: key, chatID: conversationID, split: split)
            },
            createCollection: { [flipClient, owner = session.ownerKeyPair] key, kind, conversationID, collection in
                try await flipClient.createPaymentRequest(owner: owner, idempotencyKey: key, kind: kind, chatID: conversationID, collection: collection)
            },
            getPaymentIntentID: { [flipClient, owner = session.ownerKeyPair] id in
                try await flipClient.getPaymentIntentID(owner: owner, id: id)
            },
            getPaidPayers: { [flipClient, owner = session.ownerKeyPair] id, pageSize in
                let page = try await flipClient.getPayersPage(owner: owner, id: id, section: .paid, pageSize: pageSize, pagingToken: nil)
                return (page.payers, page.version)
            },
            close: { [flipClient, owner = session.ownerKeyPair] id in
                try await flipClient.closePaymentRequest(owner: owner, id: id)
            },
            markPaid: { [flipClient, owner = session.ownerKeyPair] id, userID in
                try await flipClient.markPaid(owner: owner, id: id, userID: userID)
            },
            getPage: { [flipClient, owner = session.ownerKeyPair] conversationID, section, pageSize, pagingToken in
                try await flipClient.getChatPaymentRequestsPage(
                    owner: owner,
                    conversationID: conversationID,
                    section: section,
                    pageSize: pageSize,
                    pagingToken: pagingToken
                )
            },
            database: database
        )
        conversationController.paymentRequests = self.paymentRequests
        self.rosterSearch = mentionSearch

        conversationController.followBlocklist(blocklistController, blocklistRebuilt: rebuiltUnits.contains(.blocklist))
        Task { await blocklistController.refresh() }

        // Suppress foreground chat pushes for the conversation that's currently
        // on screen — the user is already reading it.
        pushController.isViewingConversation = { [weak conversationController] conversationID in
            conversationController?.visibleConversationID == conversationID
        }
        pushController.isArchived = { [weak conversationController] conversationID in
            conversationController?.isArchived(conversationID) == true
        }
        conversationController.clearDeliveredNotifications = { [weak pushController] conversationIDs in
            Task { await pushController?.clearDeliveredNotifications(for: conversationIDs) }
        }

        let chatSpotlightIndexer = ChatSpotlightIndexer(
            controller: conversationController,
            contactSyncController: contactSyncController,
            displayCurrency: { [weak ratesController] in ratesController?.displayCurrency }
        )
        chatSpotlightIndexer.start()
        self.chatSpotlightIndexer = chatSpotlightIndexer

        self.profileAvatars = ProfileAvatarStore(flipClient: flipClient, owner: session.ownerKeyPair)
        knownAuthors.preload()
    }

    fileprivate func injectingEnvironment<SomeView>(into view: SomeView) -> some View where SomeView: View {
        view
            .environment(self)
            .environment(appRouter)
            .environment(session)
            .environment(ratesController)
            .environment(historyController)
            .environment(pushController)
            .environment(contactSyncController)
            .environment(walletConnection)
            .environment(verificationCoordinator)
            .environment(coinbaseService)
            .environment(onrampDeeplinkInbox)
            .environment(conversationController)
            .environment(blocklistController)
            .environment(profileCreationState)
            .environment(accessKeyBackup)
    }
}

extension View {
    func injectingEnvironment(from sessionContainer: SessionContainer) -> some View {
        sessionContainer.injectingEnvironment(into: self)
    }
}

/// Thrown by the bearer-token provider when the Coinbase API key is missing
/// from the build's Info.plist. Indicates a build-config bug, not user error;
/// propagates as a transport failure through Coinbase and ultimately surfaces
/// as `DepositError.externalRejected` to the caller.
private struct MissingCoinbaseApiKey: Error {}

// MARK: - UserDefaults -

extension UserDefaults {

    @Defaults(.launchCount)
    fileprivate static var launchCount: Int?

    @Defaults(.wasLoggedIn)
    fileprivate static var wasLoggedIn: Bool?
}

// MARK: - SessionDelegate -

extension SessionAuthenticator: SessionDelegate {
    func didDetectUnlockedAccount() {
        if !isUnlocked {
            isUnlocked = true
        }
    }
}

// MARK: - AuthenticationState -

extension SessionAuthenticator {
    enum AuthenticationState {
        case loggedOut
        case migrating
        case loggedIn(SessionContainer)

        var intValue: Int {
            switch self {
            case .loggedOut: return 0
            case .migrating: return 1
            case .loggedIn:  return 3
            }
        }
    }
}

// MARK: - InitializedAccount -

struct InitializedAccount {
    
    let keyAccount: KeyAccount
    let owner: AccountCluster
    let userID: UserID
    
    init(keyAccount: KeyAccount, userID: UserID) {
        self.keyAccount = keyAccount
        self.owner = .init(
            authority: .derive(using: .primary(), mnemonic: keyAccount.mnemonic),
            mint: .usdf, // Initial account is always USDF
            timeAuthority: .usdcAuthority
        )
        self.userID = userID
    }
}

// MARK: - Mock -

extension SessionAuthenticator {
    static let mock: SessionAuthenticator = SessionAuthenticator(container: .mock)
}

// MARK: - SystemTraces -

/// What the system keeps of a signed-in account outside the app's own storage: the pushes still in
/// Notification Center, and the chats the app and its notification extension donated to Siri and
/// the Share sheet. Tests replace it to observe a logout without touching the system.
struct SystemTraces {
    var removeDeliveredNotifications: () -> Void
    var deleteDonatedInteractions: () -> Void

    static let live = SystemTraces(
        removeDeliveredNotifications: {
            UNUserNotificationCenter.current().removeAllDeliveredNotifications()
        },
        deleteDonatedInteractions: {
            Task { @MainActor in
                do {
                    try await INInteraction.deleteAll()
                } catch {
                    logger.error("Failed to delete donated chat interactions", metadata: ["error": "\(error)"])
                }
            }
        }
    )
}

// MARK: - AccountRemote -

/// The server calls ``SessionAuthenticator`` makes to register or log in an owner and create its
/// primary accounts. Tests replace it to run a registration without a server.
struct AccountRemote {
    var register: (KeyPair) async throws -> UserID
    var login: (KeyPair) async throws -> UserID
    /// Creates the owner's primary USDF accounts; a no-op when they already exist.
    var createPrimaryAccounts: (AccountCluster) async throws -> Void

    static func live(client: Client, flipClient: FlipClient) -> AccountRemote {
        AccountRemote(
            register: { owner in try await flipClient.register(owner: owner) },
            login: { owner in try await flipClient.login(owner: owner) },
            createPrimaryAccounts: { cluster in
                try await client.createAccounts(
                    owner: cluster.authority.keyPair,
                    mint: .usdf, // USDF is the foundation mint
                    cluster: cluster,
                    kind: .primary,
                    derivationIndex: 0
                )
            }
        )
    }
}
