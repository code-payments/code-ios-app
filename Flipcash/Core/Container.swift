//
//  Container.swift
//  Code
//
//  Created by Dima Bart on 2025-04-01.
//

import SwiftUI
import FlipcashUI
import FlipcashCore
import Firebase

@Observable
class Container {

    let client: Client
    let flipClient: FlipClient
    let accountManager: AccountManager
    let betaFlags: BetaFlags
    let preferences: Preferences
    let trustedWebsites: TrustedWebsites
    let notificationController: NotificationController
    let databaseStore: DatabaseStore
    let toasts: ToastController
    let networkPath: NetworkPathMonitor
    let updateAvailability: UpdateAvailability
    let appearance: AppearanceController

    @ObservationIgnored lazy var sessionAuthenticator = SessionAuthenticator(container: self)
    @ObservationIgnored lazy var deepLinkController   = DeepLinkController(sessionAuthenticator: sessionAuthenticator)
    
    let cameraSession = CameraSession<CodeExtractor>()
    
    // MARK: - Init -
    
    init() {
        Self.configureFirebase()
        
        // v2 transport construction is throwing, but it cannot fail for our fixed
        // DNS + TLS config (mirrors the v1 ClientConnection which never threw).
        self.client                 = try! Client(network: Self.network)
        self.flipClient             = try! FlipClient(network: Self.network)
        self.accountManager         = AccountManager()
        self.betaFlags              = BetaFlags.shared
        self.preferences            = Preferences()
        self.trustedWebsites        = TrustedWebsites()
        self.notificationController = NotificationController()
        self.databaseStore          = DatabaseStore()
        self.toasts                 = ToastController()
        self.networkPath            = NetworkPathMonitor()
        self.updateAvailability     = UpdateAvailability()
        self.appearance             = AppearanceController.shared
        
        _ = sessionAuthenticator
    }
    
    fileprivate func injectingEnvironment<SomeView>(into view: SomeView) -> some View where SomeView: View {
        view
            .environment(self)
            .environmentObject(client)
            .environmentObject(flipClient)
            .environment(sessionAuthenticator)
            .environment(betaFlags)
            .environment(preferences)
            .environment(trustedWebsites)
            .environment(notificationController)
            .environment(toasts)
            .environment(networkPath)
            .environment(updateAvailability)
            .environment(appearance)
    }
    
    static func configureFirebase() {
        let isRunningPreviews = ProcessInfo.processInfo.environment["XCODE_RUNNING_FOR_PREVIEWS"] == "1"
        if !isRunningPreviews && !isRunningUnitTests {
            FirebaseApp.configure()
        }
    }

    /// Unit tests run the app inside the test runner process where
    /// `XCTestConfigurationFilePath` is set. UI tests run a separate app
    /// process that does not inherit that var, so this stays `false` there.
    nonisolated static var isRunningUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    /// The network the app's clients talk to: offline in the unit-test host, so no test reaches a server,
    /// a ``ScriptedServer`` in a scripted UI-test launch, and mainnet everywhere else.
    static var network: Network {
        #if DEBUG
        if let server = ScriptedMode.server {
            // The throwaway account must never reach the device keychain or iCloud.
            guard Keychain.usesProcessMemory else {
                fatalError("Scripted server running with the device keychain")
            }
            return .scripted(port: server.port)
        }
        #endif
        return isRunningUnitTests ? .offline : .mainNet
    }

    /// UI tests launch the app with `--ui-testing` so the host process can
    /// suppress animations, telemetry, and other production-only side effects.
    static var isRunningUITests: Bool {
        CommandLine.arguments.contains("--ui-testing")
    }

    /// True when the host process is either a hosted unit-test run or a UI
    /// test run. Used to suppress production-only side effects (telemetry,
    /// auto-login from a stale keychain) at startup.
    static var isRunningTests: Bool {
        isRunningUITests || isRunningUnitTests
    }
}

extension View {
    func injectingEnvironment(from container: Container) -> some View {
        container.injectingEnvironment(into: self)
    }
}

extension Container {
    static let mock = Container()
}
