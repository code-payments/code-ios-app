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
        #expect(Container.network(isUnitTestHost: false) == .mainNet)
        #expect(Container.shouldConfigureFirebase(environment: [:]))
    }

    // MARK: - Sign-in launch

    @Test("The sign-in launch counts itself")
    func normalLaunch_countsItself() {
        let container = Container.mock
        let before = Self.launchDefaults

        _ = SessionAuthenticator(container: container)

        #expect(Self.launchDefaults[.launchCount] != before[.launchCount])
    }

    /// The stored defaults a sign-in launch writes or clears.
    private static var launchDefaults: [DefaultsKey: Data] {
        let keys: [DefaultsKey] = [.launchCount, .wasLoggedIn, .balanceCurrency, .recentCurrencies, .localCurrencyAdded]
        return keys.reduce(into: [:]) { $0[$1] = UserDefaults.standard.data(forKey: $1.rawValue) }
    }

    // MARK: - Push

    @Test("A push controller takes over the device's notifications")
    func pushController_takesOverNotifications() {
        let center = UNUserNotificationCenter.current()
        let original = center.delegate
        let current = NotificationDelegateStub()
        center.delegate = current
        defer { center.delegate = original }

        let connected = PushController(owner: .mock, client: .mock)
        #expect(center.delegate !== current)

        withExtendedLifetime(connected) {}
    }

    private final class NotificationDelegateStub: NSObject, UNUserNotificationCenterDelegate {}

    @Test("Previews and the unit-test host still skip Firebase", arguments: [
        ["XCODE_RUNNING_FOR_PREVIEWS": "1"],
        ["XCTestConfigurationFilePath": "/tests.xctestconfiguration"],
    ])
    func testAndPreviewHosts_skipFirebase(environment: [String: String]) {
        #expect(!Container.shouldConfigureFirebase(environment: environment))
    }
}
