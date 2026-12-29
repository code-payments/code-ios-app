//
//  LargeTextAccessibilityAuditTests.swift
//  FlipcashUITests
//

import XCTest

/// Runs the system accessibility audit for Dynamic Type and clipped text over the app launched at AX5.
///
/// Opt-in: runs only when `FLIPCASH_AUDIT` is set (`TEST_RUNNER_FLIPCASH_AUDIT=1` through
/// xcodebuild), so its open findings don't fail an `AllTargets` run. The "Large text" workflow sets it.
///
/// A finding listed in `LargeTextAuditBaseline.tsv` passes. A finding missing from it fails, and so
/// does an entry that no finding matched, so the list shrinks as fixes land.
@MainActor
class LargeTextAuditTestCase: BaseUITestCase {

    /// The audit checks that catch text that doesn't scale and text cut off by a fixed frame.
    static let auditTypes: XCUIAccessibilityAuditType = [.dynamicType, .textClipped]

    /// Whether a finding names an element without an identifier by its label. Off where the screen
    /// shows account data: a finding's name reaches the public CI log.
    class var namesElementsByLabel: Bool { false }

    override var additionalLaunchArguments: [String] {
        ["-UIPreferredContentSizeCategoryName", "UICTContentSizeCategoryAccessibilityXXXL"]
    }

    override func setUp() async throws {
        try XCTSkipIf(
            ProcessInfo.processInfo.environment["FLIPCASH_AUDIT"] == nil,
            "Set TEST_RUNNER_FLIPCASH_AUDIT=1 to run the large-text accessibility audit"
        )
        try await super.setUp()
        // Each finding records its own failure; carry on so every screen is audited.
        continueAfterFailure = true
    }

    /// Audits what's on screen now, grouped under `screen` in the result bundle, against the baseline.
    func audit(_ screen: String) throws {
        var expected = try LargeTextAuditBaseline.load().keys(for: screen)
        var findings: [LargeTextAuditFinding] = []

        try XCTContext.runActivity(named: "Audit \(screen) at AX5") { _ in
            try app.performAccessibilityAudit(for: Self.auditTypes) { issue in
                var finding = LargeTextAuditFinding(screen: screen, issue: issue, namingByLabel: Self.namesElementsByLabel)
                if let index = expected.firstIndex(of: finding.key) {
                    expected.remove(at: index)
                    finding.isKnown = true
                }
                findings.append(finding)
                // An unknown finding also records XCTest's own failure, with its screenshot.
                return finding.isKnown
            }
        }

        // Kept on a passing run too, for Scripts/audit-issues.sh.
        let lines = findings.map(\.record) + expected.map { "\($0)\t-\tGONE" }
        let attachment = XCTAttachment(string: lines.joined(separator: "\n"))
        attachment.name = "\(LargeTextAuditFinding.attachmentPrefix) \(screen)"
        attachment.lifetime = .keepAlways
        add(attachment)

        for finding in findings where !finding.isKnown {
            XCTFail("Not in LargeTextAuditBaseline.tsv, fix it or add: \(finding.key)\t<owner>")
        }
        for key in expected {
            XCTFail("No longer found, remove from LargeTextAuditBaseline.tsv: \(key)")
        }
    }

    /// Relaunches the app with `arguments` added, for a DEBUG sandbox that needs no sign-in.
    func relaunch(adding arguments: [String]) {
        app.terminate()
        app.launchArguments += arguments
        app.launch()
    }
}

/// Screens that need no account.
final class LargeTextAuditSignedOutTests: LargeTextAuditTestCase {

    override class var namesElementsByLabel: Bool { true }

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

    func testMentionInviteFreeTray() throws {
        relaunch(adding: ["--mention-invite-sandbox", "--mention-invite-sandbox-open", "free"])
        XCTAssertTrue(app.buttons["Send Invite"].waitForExistence(timeout: 30), "Expected the free mention-invite tray")
        waitForStableFrame(app.buttons["Send Invite"])
        try audit("Mention invite free tray")
    }

    func testMentionInvitePaidTray() throws {
        relaunch(adding: ["--mention-invite-sandbox", "--mention-invite-sandbox-open", "paid"])
        let control = app.descendants(matching: .any)
            .matching(NSPredicate(format: "label BEGINSWITH %@", "Swipe to Invite"))
            .firstMatch
        XCTAssertTrue(control.waitForExistence(timeout: 30), "Expected the paid mention-invite tray")
        waitForStableFrame(control)
        try audit("Mention invite paid tray")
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

/// The signed-in Groups and Money tabs, My Profile and settings. Skips without `FLIPCASH_UI_TEST_ACCESS_KEY`.
/// Navigation only: nothing here sends or changes the account.
final class LargeTextAuditGroupMoneyTests: LargeTextAuditTestCase {

    override var requiresAuthentication: Bool { true }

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

        let settings = SettingsUIScreen(app: app)
        settings.openProfile(from: self)
        try audit("My Profile")

        settings.enterAccount(from: self)
        try audit("Account")
        settings.returnToProfile(from: self)

        settings.enterPrivacy(from: self)
        try audit("Privacy")
        settings.returnToProfile(from: self)

        settings.enterAdvanced(from: self)
        try audit("Advanced")
    }
}
