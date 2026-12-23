//
//  AppDelegate.swift
//  Code
//
//  Created by Dima Bart on 2025-05-28.
//

import UIKit
import SwiftUI
import CoreSpotlight
import FlipcashUI
import FlipcashCore

private let logger = Logger(label: "flipcash.app-delegate")

class AppDelegate: UIResponder, UIApplicationDelegate {

    let container: Container

    private var sessionContainer: SessionContainer? {
        container.sessionAuthenticator.loggedInContainer
    }

    // MARK: - Init -

    override init() {
        // Bootstrap logging before constructing Container so every Logger
        // in the dependency tree binds to FlipcashLogHandler. Constructing
        // Container first would let early loggers (e.g. WalletConnection)
        // capture swift-log's default StreamLogHandler permanently.
        LogStore.bootstrap(middleware: [
            SensitiveKeyRedactor(),
            PatternRedactor(),
        ])
        // Started before Container() so the symbol table is built off main before the first rows format amounts.
        Task.detached(priority: .userInitiated) { CurrencyCode.prewarmSymbols() }
        #if DEBUG
        // Before Container(), whose clients read the scripted server's port, and before any RPC,
        // so a normal launch never sends one as an account a scripted run left behind.
        ScriptedMode.prepareLaunch()
        #endif
        self.container = Container()
        super.init()
    }

    // MARK: - Launch -

    func application(_ application: UIApplication, didFinishLaunchingWithOptions launchOptions: [UIApplication.LaunchOptionsKey: Any]?) -> Bool {

        // Telemetry runs only in Release production launches; DEBUG and any
        // test process stay silent to avoid polluting production dashboards.
        #if !DEBUG
        if !Container.isRunningTests {
            Analytics.initialize()
            ErrorReporting.initialize()
        }
        #endif

        FontBook.registerApplicationFonts()
        setupAppearance()
        RemoteImageCache.install()

        if Container.isRunningUITests {
            UIView.setAnimationsEnabled(false)
            BetaFlags.shared.applyLaunchArgumentOverrides()
        } else if CommandLine.arguments.contains(where: { $0.hasPrefix("--beta-flags=") }) {
            // Developer-only, and deliberately not behind `--ui-testing`: that
            // flag also suppresses auto-login from the keychain, so a launch
            // that sets flags this way still has a session and an open
            // database. Setting the flags on a physical device otherwise means
            // tapping the toggles by hand — Maestro does not support physical
            // iOS devices, and devicectl cannot inject touches.
            BetaFlags.shared.applyLaunchArgumentOverrides()
        }

        // A Withdraw v2 sandbox has no Firebase and reaches no live service, so it asks for no push token.
        let allowsPushArguments = !Container.isWithdrawSandbox()

        if allowsPushArguments, CommandLine.arguments.contains("--request-push") {
            // Developer-only. The notification prompt is otherwise reachable
            // only from onboarding or a money flow (swap, currency launch, add
            // money), so a device that skipped onboarding has no way to reach
            // `.authorized` — and without it there is no APNs token, no FCM
            // token, and no way to send the extension a push at all. The user
            // still has to tap Allow; this only puts the prompt on screen.
            Task { @MainActor in
                _ = try? await PushController.authorizeAndRegister()
            }
        }

        if allowsPushArguments, CommandLine.arguments.contains("--copy-push-token") {
            // Developer-only. See PushController.copyTokenToPasteboard.
            Task { @MainActor in
                await PushController.copyTokenToPasteboard()
            }
        }

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDeepLinkNotification(_:)),
            name: .pushDeepLinkReceived,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDeepLinkNotification(_:)),
            name: .qrDeepLinkReceived,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDeepLinkNotification(_:)),
            name: .shortcutDeepLinkReceived,
            object: nil
        )

        NotificationCenter.default.addObserver(
            self,
            selector: #selector(handleDeepLinkNotification(_:)),
            name: .sceneDeepLinkReceived,
            object: nil
        )

        // Posted before the UI returns, unlike scenePhase `.active`, which lands once the app is
        // already visible.
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(applicationWillEnterForeground),
            name: UIApplication.willEnterForegroundNotification,
            object: nil
        )

        return true
    }

    /// Routes scene events to ``SceneDelegate``. SwiftUI's `App` lifecycle
    /// uses its own implicit scene delegate by default, swallowing
    /// `windowScene(_:performActionFor:)`; without this method, the
    /// `UISceneDelegateClassName` declared in `Info.plist` is not honored
    /// and quick actions are dropped.
    func application(_ application: UIApplication, configurationForConnecting connectingSceneSession: UISceneSession, options: UIScene.ConnectionOptions) -> UISceneConfiguration {
        let config = UISceneConfiguration(name: "Default Configuration", sessionRole: connectingSceneSession.role)
        config.delegateClass = SceneDelegate.self
        return config
    }

    // MARK: - Lifecycle -

    @objc private func applicationWillEnterForeground() {
        sessionContainer?.conversationController.prepareForForeground()
    }

    func scenePhaseChanged(_ phase: ScenePhase) {
        switch phase {
        case .background:
            logger.info("scenePhase → background")
            sessionContainer?.session.didEnterBackground()
            sessionContainer?.conversationController.handleBackground()
            container.preferences.appDidEnterBackground()
            container.updateAvailability.appDidEnterBackground()
            sessionContainer?.pushController.clearBadgeCount()
            sessionContainer?.depositCredit.pause()
            shutDownForBackground()
            flushLogsForBackground()
            stopTypingForBackground()
        case .active:
            logger.info("scenePhase → active")
            if !Container.isRunningUnitTests {
                container.client.warmUpChannel()
                container.flipClient.warmUpChannel()
            }
            container.updateAvailability.refresh()
            sessionContainer?.session.didBecomeActive()
            sessionContainer?.usdcSweepOperation.start()
            sessionContainer?.depositCredit.resume()
            sessionContainer?.contactSyncController.didBecomeActive()
            sessionContainer?.conversationController.ensureConnected()
            sessionContainer?.conversationController.handleForeground()
            Task { await sessionContainer?.blocklistController.refresh() }
            sessionContainer?.pushController.clearBadgeCount()
        case .inactive:
            break
        @unknown default:
            break
        }
    }

    private var backgroundTaskID: UIBackgroundTaskIdentifier = .invalid

    private func endBackgroundTask() {
        guard backgroundTaskID != .invalid else {
            return
        }

        UIApplication.shared.endBackgroundTask(backgroundTaskID)
        backgroundTaskID = .invalid
    }

    /// Drains in-flight session work and closes the store on the way to the background.
    ///
    /// `.active` has no counterpart on purpose: the connections reopen on the first
    /// read after the app comes back, so a return that never happens costs nothing and
    /// a close that lands at an awkward moment repairs itself.
    ///
    /// Lock safety does not depend on this: every store write holds its own assertion through
    /// `BackgroundStoreWriteGuard`, so a write landing after the close is protected too. The drain
    /// is what makes the checkpoint stick — the store reopens on next access, so a poller tick
    /// landing after the close re-dirties the WAL.
    private func shutDownForBackground() {
        guard let sessionContainer else {
            return
        }

        backgroundTaskID = UIApplication.shared.beginBackgroundTask(withName: "database.close") { [weak self] in
            MainActor.assumeIsolated { self?.endBackgroundTask() }
        }

        Task { @MainActor [weak self] in
            defer { self?.endBackgroundTask() }

            await sessionContainer.session.drainPoller()

            do {
                try sessionContainer.database.close()
            } catch {
                logger.error("Failed to close the database", metadata: ["error": "\(error)"])
            }
        }
    }

    private var logFlushTaskID: UIBackgroundTaskIdentifier = .invalid

    private func endLogFlushTask() {
        guard logFlushTaskID != .invalid else {
            return
        }

        UIApplication.shared.endBackgroundTask(logFlushTaskID)
        logFlushTaskID = .invalid
    }

    /// Writes buffered log lines to disk before suspension, logged in or not.
    ///
    /// Lines below `.warning` wait in memory for a full batch, so without this a kill while
    /// suspended loses the tail that led up to it.
    private func flushLogsForBackground() {
        logFlushTaskID = UIApplication.shared.beginBackgroundTask(withName: "logs.flush") { [weak self] in
            MainActor.assumeIsolated { self?.endLogFlushTask() }
        }

        Task { @MainActor [weak self] in
            defer { self?.endLogFlushTask() }

            await LogStore.shared.flush()
        }
    }

    private var typingStopTaskID: UIBackgroundTaskIdentifier = .invalid

    private func endTypingStopTask() {
        guard typingStopTaskID != .invalid else {
            return
        }

        UIApplication.shared.endBackgroundTask(typingStopTaskID)
        typingStopTaskID = .invalid
    }

    /// Sends the user's typing STOPPED before suspension.
    ///
    /// The idle timeout that would otherwise send it is a `Task.sleep`, which freezes with the
    /// app, and counterparts keep a typist on screen until a STOPPED arrives.
    private func stopTypingForBackground() {
        guard let conversationController = sessionContainer?.conversationController else {
            return
        }

        typingStopTaskID = UIApplication.shared.beginBackgroundTask(withName: "typing.stop") { [weak self] in
            MainActor.assumeIsolated { self?.endTypingStopTask() }
        }

        Task { @MainActor [weak self] in
            defer { self?.endTypingStopTask() }

            await conversationController.stopSelfTypingForBackground()
        }
    }

    // MARK: - Deep Links -

    func handleOpenURL(url: URL, origin: DeepLinkOrigin = .link) {
        container.deepLinkController.open(url, origin: origin)
    }

    @objc private func handleDeepLinkNotification(_ notification: Notification) {
        guard let url = notification.userInfo?["url"] as? URL else {
            return
        }

        let origin: DeepLinkOrigin = switch notification.name {
        case .qrDeepLinkReceived:       .qr
        case .pushDeepLinkReceived:     .push
        case .shortcutDeepLinkReceived: .shortcut
        default:                        .link
        }
        handleOpenURL(url: url, origin: origin)
    }

    /// Routes a continued `NSUserActivity` — a Spotlight chat tap or a Handoff /
    /// Siri-suggestion of an opened chat — into the deep-link pipeline by
    /// rebuilding the `flipcash://chat/{id}` URL the activity carries.
    func handleContinue(_ activity: NSUserActivity) {
        let chatID: String? = switch activity.activityType {
        case CSSearchableItemActionType:
            activity.userInfo?[CSSearchableItemActivityIdentifier] as? String
        case AppUserActivity.openChat:
            activity.userInfo?[AppUserActivity.chatIDKey] as? String
        default:
            nil
        }

        guard let chatID, let url = URL(string: "flipcash://chat/\(chatID)") else {
            logger.warning("User activity continuation missing chat id", metadata: ["type": "\(activity.activityType)"])
            return
        }

        handleOpenURL(url: url, origin: .activity)
    }

    // MARK: - Push Notifications -

    func application(_ application: UIApplication, didRegisterForRemoteNotificationsWithDeviceToken deviceToken: Data) {
        logger.info("Did register for remote notifications", metadata: ["token": "\(deviceToken.hexString())"])

        if let sessionContainer {
            sessionContainer.pushController.didReceiveRemoteNotificationToken(with: deviceToken)
        }
    }

    func application(_ application: UIApplication, didFailToRegisterForRemoteNotificationsWithError error: Error) {
        logger.error("Push notification registration failed", metadata: ["error": "\(error)"])

        // Before login there is no session to keep it for; the status page only exists after.
        sessionContainer?.pushController.didFailToRegisterForRemoteNotifications(with: error)
    }

}

// MARK: - Appearance -

private extension AppDelegate {

    func setupAppearance() {
        // No font: the bar's own large (34 pt bold) and inline (17 pt semibold) titles are the
        // intended ones, and only the bar's defaults follow a text-size change live.
        let largeAttributes: [NSAttributedString.Key: Any] = [
            .foregroundColor: UIColor(.textMain),
        ]

        let titleAttributes: [NSAttributedString.Key: Any] = [
            .foregroundColor: UIColor(.textMain),
        ]

        let buttonAttributes: [NSAttributedString.Key: Any] = [
            // Set once at launch; bar buttons keep their size and rely on the large content viewer.
            .font: AppFont.appBarButton.fixedUIFont,
            .foregroundColor: UIColor(.textMain),
        ]

        let buttonAppearance = UIBarButtonItemAppearance()
        buttonAppearance.normal.titleTextAttributes = buttonAttributes

        let bar = UINavigationBar.appearance()
        let backArrow = Self.backIndicator()

        bar.largeTitleTextAttributes = largeAttributes
        bar.titleTextAttributes = titleAttributes

        if #available(iOS 26, *) {
            // iOS 26: use the system's default (Liquid Glass) bar background and
            // only override the title colour. A *transparent* background removes
            // the bar's glass material, so the buttons have no stable bar-glass
            // to composite against and the system repaints their glass during
            // the push transition — that's the flicker as screens push/settle.
            // The buttons are also left to the system (no `backButtonAppearance`)
            // for the same reason.
            let barAppearance = UINavigationBarAppearance()
            barAppearance.configureWithDefaultBackground()
            barAppearance.titleTextAttributes = titleAttributes
            barAppearance.largeTitleTextAttributes = largeAttributes
            barAppearance.setBackIndicatorImage(backArrow, transitionMaskImage: backArrow)

            bar.standardAppearance = barAppearance
            bar.scrollEdgeAppearance = barAppearance
        } else {
            // iOS < 26: Use custom background
            let background = Self.barBackground()
            let barAppearance = UINavigationBarAppearance()
            barAppearance.configureWithOpaqueBackground()
            barAppearance.backgroundImage = background
            barAppearance.shadowImage = background
            barAppearance.titleTextAttributes = titleAttributes
            barAppearance.largeTitleTextAttributes = largeAttributes
            barAppearance.backButtonAppearance = buttonAppearance
            barAppearance.setBackIndicatorImage(backArrow, transitionMaskImage: backArrow)

            bar.standardAppearance = barAppearance
            bar.scrollEdgeAppearance = barAppearance
            bar.isTranslucent = true
            bar.barStyle = .default
            bar.setBackgroundImage(background, for: .any, barMetrics: .default)
            bar.shadowImage = background
        }

    }

    /// The opaque bar's `backgroundMain` fill, one bitmap per appearance so the bar follows a switch.
    static func barBackground() -> UIImage {
        let asset = UIImageAsset()
        let styles: [UIUserInterfaceStyle] = [.light, .dark]
        for style in styles {
            let traits = UITraitCollection(userInterfaceStyle: style)
            asset.register(.solid(color: UIColor(.backgroundMain).resolvedColor(with: traits)), with: traits)
        }
        return asset.image(with: UITraitCollection(userInterfaceStyle: .dark))
    }

    /// The navigation back glyph: Central's left arrow at the 22 pt the app's own back buttons use.
    static func backIndicator() -> UIImage {
        let size = CGSize(width: 22, height: 22)
        let arrow = UIImage.icon(.arrowLeft)
        return UIGraphicsImageRenderer(size: size).image { _ in
            arrow.draw(in: CGRect(origin: .zero, size: size))
        }
        .withRenderingMode(.alwaysTemplate)
    }
}

// MARK: - UINavigationController -

extension UINavigationController {
    /// Force every pushed screen's back button to the chevron-only (`.minimal`)
    /// display mode. On iOS 26 the default mode carries the previous screen's
    /// title as a back label that re-resolves during the push transition, which
    /// flickers the back arrow as the route settles. Guarded so it only writes
    /// when the value actually changes — `viewWillLayoutSubviews` runs on every
    /// layout pass, and re-setting it each time would itself churn the bar.
    open override func viewWillLayoutSubviews() {
        for viewController in viewControllers
        where viewController.navigationItem.backButtonDisplayMode != .minimal {
            viewController.navigationItem.backButtonDisplayMode = .minimal
        }
    }
}
