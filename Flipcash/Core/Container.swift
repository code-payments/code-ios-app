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
    
    init(network: Network = Container.network) {
        Self.configureFirebase()
        
        // v2 transport construction is throwing, but it cannot fail for our fixed
        // DNS + TLS config (mirrors the v1 ClientConnection which never threw).
        self.client                 = try! Client(network: network)
        self.flipClient             = try! FlipClient(network: network)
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
        if shouldConfigureFirebase() {
            FirebaseApp.configure()
        }
    }

    /// False in previews, in the unit-test host and in every Withdraw v2 sandbox launch, none of which should reach Firebase.
    nonisolated static func shouldConfigureFirebase(
        arguments: [String] = CommandLine.arguments,
        environment: [String: String] = ProcessInfo.processInfo.environment
    ) -> Bool {
        environment["XCODE_RUNNING_FOR_PREVIEWS"] != "1"
            && environment["XCTestConfigurationFilePath"] == nil
            && !isWithdrawSandbox(arguments: arguments)
    }

    /// True when a DEBUG launch asked for any ``WithdrawV2Sandbox`` variant, and always false in a release build.
    nonisolated static func isWithdrawSandbox(arguments: [String] = CommandLine.arguments) -> Bool {
        #if DEBUG
        WithdrawV2Sandbox.isRequested(in: arguments)
        #else
        false
        #endif
    }

    /// Unit tests run the app inside the test runner process where
    /// `XCTestConfigurationFilePath` is set. UI tests run a separate app
    /// process that does not inherit that var, so this stays `false` there.
    nonisolated static var isRunningUnitTests: Bool {
        ProcessInfo.processInfo.environment["XCTestConfigurationFilePath"] != nil
    }

    /// The network the app's clients talk to: a ``ScriptedServer`` in a scripted UI-test launch, and
    /// ``network(arguments:isUnitTestHost:)`` otherwise.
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
        return network(arguments: CommandLine.arguments, isUnitTestHost: isRunningUnitTests)
    }

    /// The network for a launch with no scripted server: offline in the unit-test host and in every
    /// Withdraw v2 sandbox, so neither reaches a server, and mainnet everywhere else.
    nonisolated static func network(arguments: [String], isUnitTestHost: Bool) -> Network {
        isUnitTestHost || isWithdrawSandbox(arguments: arguments) ? .offline : .mainNet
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
