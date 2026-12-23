//
//  ContainerNetworkTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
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

    @Test("Previews and the unit-test host still skip Firebase", arguments: [
        ["XCODE_RUNNING_FOR_PREVIEWS": "1"],
        ["XCTestConfigurationFilePath": "/tests.xctestconfiguration"],
    ])
    func testAndPreviewHosts_skipFirebase(environment: [String: String]) {
        #expect(!Container.shouldConfigureFirebase(arguments: ["Flipcash"], environment: environment))
    }
}
