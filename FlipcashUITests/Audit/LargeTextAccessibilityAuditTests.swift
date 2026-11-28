//
//  LargeTextAccessibilityAuditTests.swift
//  FlipcashUITests
//

import XCTest

/// Runs the system accessibility audit for Dynamic Type and clipped text over the app launched at AX5.
///
/// Opt-in: runs only when `FLIPCASH_AUDIT` is set (`TEST_RUNNER_FLIPCASH_AUDIT=1` through
/// xcodebuild), so its open findings don't fail an `AllTargets` run. The "Large text" workflow sets it.
@MainActor
class LargeTextAuditTestCase: BaseUITestCase {

    /// The audit checks that catch text that doesn't scale and text cut off by a fixed frame.
    static let auditTypes: XCUIAccessibilityAuditType = [.dynamicType, .textClipped]

    override var additionalLaunchArguments: [String] {
        ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
    }

    override func setUp() async throws {
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["FLIPCASH_AUDIT"] == nil,
            "Set TEST_RUNNER_FLIPCASH_AUDIT=1 to run the large-text accessibility audit"
        )
        try await super.setUp()
        // Each audit issue records its own failure; carry on so every screen is audited.
        continueAfterFailure = true
    }

    /// Audits what's on screen now, grouped under `screen` in the result bundle.
    func audit(_ screen: String) throws {
        try XCTContext.runActivity(named: "Audit \(screen) at AX5") { _ in
            try app.performAccessibilityAudit(for: Self.auditTypes)
        }
    }

    /// Relaunches the app with `arguments` added, for a DEBUG sandbox that needs no sign-in.
    func relaunch(adding arguments: [String]) {
        app.terminate()
        app.launchArguments += arguments
        app.launch()
    }
}

/// Screens that need no account, so they run on CI.
final class LargeTextAuditSignedOutTests: LargeTextAuditTestCase {

    func testIntro() throws {
        XCTAssertTrue(app.buttons["Log In"].waitForExistence(timeout: 30), "Expected the intro screen")
        try audit("Intro")
    }

    func testDecisionTray() throws {
        relaunch(adding: ["--tray-sandbox", "--tray-sandbox-open", "decision"])
        XCTAssertTrue(app.buttons["Don't Share"].waitForExistence(timeout: 30), "Expected the decision tray")
        waitForStableFrame(app.buttons["Don't Share"])
        try audit("Decision tray")
    }

    func testAmountTray() throws {
        relaunch(adding: ["--tray-sandbox", "--tray-sandbox-open", "amount"])
        let key = app.buttons["5"]
        XCTAssertTrue(key.waitForExistence(timeout: 30), "Expected the amount tray's keypad")
        waitForStableFrame(key)
        try audit("Amount tray")
    }

    func testSwipeToSend() throws {
        relaunch(adding: ["--swipe-sandbox"])
        let control = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Swipe to Send"))
            .firstMatch
        XCTAssertTrue(control.waitForExistence(timeout: 30), "Expected the swipe control")
        try audit("Swipe to send")
    }
}

/// The signed-in tabs and Settings. Skips without `FLIPCASH_UI_TEST_ACCESS_KEY`, which CI doesn't
/// have. Navigation only: nothing here sends or changes the account.
final class LargeTextAuditSignedInTests: LargeTextAuditTestCase {

    override var requiresAuthentication: Bool { true }

    func testTabsAndSettings() throws {
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 60), "Expected the tab bar after sign-in")

        // Not Scan, which needs a camera the simulator doesn't have, and not the search tab,
        // which opens the keyboard and collapses the bar.
        for tab in ["Chat", "Wallet", "You"] {
            let button = bar.buttons[tab].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10), "Expected the \(tab) tab")
            waitAndTap(button)
            XCTAssertTrue(button.wait(for: \.isSelected, toEqual: true, timeout: 10), "Expected \(tab) to be selected")
            try audit("\(tab) tab")
        }

        let settings = SettingsUIScreen(app: app)
        settings.open(from: self)
        XCTAssertTrue(settings.accessKeyRow.waitForExistence(timeout: 15), "Expected Settings")
        try audit("Settings")
    }
}

/// The redesign's Groups and Money tabs, with the Group Money shell turned on for this launch.
/// Skips without `FLIPCASH_UI_TEST_ACCESS_KEY`, like ``LargeTextAuditSignedInTests``.
final class LargeTextAuditGroupMoneyTests: LargeTextAuditTestCase {

    override var requiresAuthentication: Bool { true }

    override var enabledBetaFlags: [String] { ["groupMoneyUI"] }

    override var additionalLaunchArguments: [String] {
        super.additionalLaunchArguments + ["--beta-access-granted"]
    }

    func testGroupsAndMoney() throws {
        let bar = app.tabBars.firstMatch
        XCTAssertTrue(bar.waitForExistence(timeout: 60), "Expected the tab bar after sign-in")

        for tab in ["Groups", "Money"] {
            let button = bar.buttons[tab].firstMatch
            XCTAssertTrue(button.waitForExistence(timeout: 10), "Expected the \(tab) tab")
            waitAndTap(button)
            XCTAssertTrue(button.wait(for: \.isSelected, toEqual: true, timeout: 10), "Expected \(tab) to be selected")
            try audit("\(tab) tab")
        }
    }
}
