//
//  ContainerNetworkTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
import UserNotifications
import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("Unit-test host network")
struct ContainerNetworkTests {

    @Test("The unit-test host builds its clients on the offline network")
    func container_unitTestHost_isOffline() {
        let container = Container()

        #expect(Container.network == .offline)
        #expect(container.client.network == .offline)
        #expect(container.flipClient.network == .offline)
    }

    @Test("The mock clients are on the offline network")
    func mocks_areOffline() {
        #expect(Client.mock.network == .offline)
        #expect(FlipClient.mock.network == .offline)
    }

    /// One launch per documented sandbox variant, and one no build defines yet.
    nonisolated static let sandboxLaunches: [[String]] = [
        ["Flipcash", "--withdraw-v2-sandbox"],
        ["Flipcash", "--withdraw-v2-sandbox-cad"],
        ["Flipcash", "--withdraw-v2-sandbox-54"],
        ["Flipcash", "--withdraw-v2-sandbox-review=ready"],
        ["Flipcash", "--withdraw-v2-sandbox-review-cad=dropped"],
        ["Flipcash", "--withdraw-v2-sandbox-activity"],
        ["Flipcash", "--withdraw-v2-sandbox-activity=settling"],
        ["Flipcash", "--ui-testing", "--withdraw-v2-sandbox-activity=arriving"],
        ["Flipcash", "--withdraw-v2-sandbox-unknown"],
    ]

    @Test("Every Withdraw v2 sandbox launches offline, without Firebase and off the device keychain", arguments: sandboxLaunches)
    func withdrawSandbox_isOffline(arguments: [String]) {
        var keychainMoves = 0
        ScriptedMode.prepareLaunch(arguments: arguments, useProcessMemoryKeychain: { keychainMoves += 1 })

        #expect(keychainMoves == 1)
        #expect(Container.network(arguments: arguments, isUnitTestHost: false) == .offline)
        #expect(!Container.shouldConfigureFirebase(arguments: arguments, environment: [:]))
        #expect(Container.isWithdrawSandbox(arguments: arguments))
    }

    @Test("A normal launch keeps mainnet, Firebase and the device keychain", arguments: [
        ["Flipcash"],
        ["Flipcash", "--ui-testing"],
        ["Flipcash", "--beta-flags=withdrawV2"],
        ["Flipcash", "--swipe-sandbox"],
    ])
    func normalLaunch_isUnchanged(arguments: [String]) {
        var keychainMoves = 0
        ScriptedMode.prepareLaunch(arguments: arguments, useProcessMemoryKeychain: { keychainMoves += 1 })

        #expect(keychainMoves == 0)
        #expect(Container.network(arguments: arguments, isUnitTestHost: false) == .mainNet)
        #expect(Container.shouldConfigureFirebase(arguments: arguments, environment: [:]))
        #expect(!Container.isWithdrawSandbox(arguments: arguments))
    }

    // MARK: - Sign-in launch

    @Test("Every Withdraw v2 sandbox stays logged out and starts none of the sign-in launch", arguments: sandboxLaunches)
    func withdrawSandbox_skipsSignInLaunch(arguments: [String]) {
        // The container builds the app's own authenticator, which counts a launch.
        let container = Container.mock
        let before = Self.launchDefaults

        let authenticator = SessionAuthenticator(
            container: container,
            isWithdrawSandbox: Container.isWithdrawSandbox(arguments: arguments)
        )

        // The launch count is the first thing a sign-in launch writes, ahead of polling, the keychain
        // migration and the stored account, none of which the unit-test host runs.
        #expect(Self.launchDefaults == before)
        #expect(!authenticator.isPolling)
        #expect(authenticator.state.intValue == SessionAuthenticator.AuthenticationState.loggedOut.intValue)
    }

    @Test("A launch without a sandbox still counts itself")
    func normalLaunch_countsItself() {
        let container = Container.mock
        let before = Self.launchDefaults

        _ = SessionAuthenticator(
            container: container,
            isWithdrawSandbox: Container.isWithdrawSandbox(arguments: ["Flipcash"])
        )

        #expect(Self.launchDefaults[.launchCount] != before[.launchCount])
    }

    /// The stored defaults a sign-in launch writes or clears.
    private static var launchDefaults: [DefaultsKey: Data] {
        let keys: [DefaultsKey] = [.launchCount, .wasLoggedIn, .balanceCurrency, .recentCurrencies, .localCurrencyAdded]
        return keys.reduce(into: [:]) { $0[$1] = UserDefaults.standard.data(forKey: $1.rawValue) }
    }

    // MARK: - Push

    @Test("The Withdraw v2 sandbox leaves the device's notifications alone, and a normal push controller takes them over")
    func withdrawSandbox_leavesNotificationsAlone() {
        let sandbox = WithdrawV2Sandbox(container: .mock)
        let center = UNUserNotificationCenter.current()
        let original = center.delegate
        let current = NotificationDelegateStub()
        center.delegate = current
        defer { center.delegate = original }

        let sessionContainer = sandbox.makeSessionContainer()
        #expect(center.delegate === current)

        let connected = PushController(owner: .mock, client: .mock)
        #expect(center.delegate !== current)

        withExtendedLifetime((sessionContainer, connected)) {}
    }

    private final class NotificationDelegateStub: NSObject, UNUserNotificationCenterDelegate {}

    @Test("Previews and the unit-test host still skip Firebase", arguments: [
        ["XCODE_RUNNING_FOR_PREVIEWS": "1"],
        ["XCTestConfigurationFilePath": "/tests.xctestconfiguration"],
    ])
    func testAndPreviewHosts_skipFirebase(environment: [String: String]) {
        #expect(!Container.shouldConfigureFirebase(arguments: ["Flipcash"], environment: environment))
    }
}
