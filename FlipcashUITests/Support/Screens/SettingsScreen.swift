//
//  SettingsScreen.swift
//  FlipcashUITests
//

import XCTest

/// My Profile and its settings categories, reached from the Money avatar.
@MainActor
struct SettingsUIScreen {

    private let app: XCUIApplication

    init(app: XCUIApplication) {
        self.app = app
    }

    // MARK: - Elements

    /// The Settings list's scrolling content, the container the rows are scrolled in.
    var scrollView: XCUIElement { app.scrollViews.firstMatch }

    var accountRow: XCUIElement { app.buttons["you-settings-account"] }
    var privacyRow: XCUIElement { app.buttons["you-settings-privacy"] }
    var advancedRow: XCUIElement { app.buttons["you-settings-advanced"] }
    var logOutRow: XCUIElement { app.buttons["settings-log-out-row"] }
    var contractsRow: XCUIElement { app.buttons["settings-contracts-row"] }

    var accessKeyRow: XCUIElement { app.buttons["Access Key"] }
    var applicationLogsRow: XCUIElement { app.buttons["Application Logs"] }

    /// The My Profile button that opens Edit Profile.
    var editProfileButton: XCUIElement { app.buttons["you-edit-profile"] }

    /// Edit Profile's row that opens the display-name editor.
    var displayNameRow: XCUIElement { app.buttons["edit-profile-name"] }

    /// The Advanced-section row that opens the Appearance tray.
    var appearanceRow: XCUIElement { app.buttons["settings-appearance-row"] }

    /// The Appearance tray's segmented control: System, Light and Dark.
    var appearancePicker: XCUIElement {
        app.descendants(matching: .any).matching(identifier: "appearance-theme-picker").firstMatch
    }

    /// The Appearance tray's Save button.
    var appearanceSave: XCUIElement { app.buttons["Save"] }

    /// The Privacy row that opens the Blocked list.
    var blockedRow: XCUIElement { app.buttons["settings-blocked-row"] }

    /// The Account row that opens the account switcher — drawn only once the
    /// version footer has unlocked beta access.
    var switchAccountsRow: XCUIElement { app.buttons["account-switch-accounts-row"] }

    /// The version card at the foot of My Profile, which doubles as the
    /// beta-access easter egg. A tap-gesture container rather than a button, so
    /// it is matched on identifier alone.
    var versionFooter: XCUIElement {
        app.descendants(matching: .any).matching(identifier: "you-version-footer").firstMatch
    }

    /// The toast the version footer raises, matched on the message it carries.
    ///
    /// Identifier and label are matched in one predicate because the toast
    /// clears itself two seconds after it appears: finding the element first
    /// and reading its label second races that timer.
    func versionToast(_ message: String) -> XCUIElement {
        app.staticTexts
            .matching(
                NSPredicate(
                    format: "identifier == %@ AND label == %@",
                    "you-version-toast",
                    message
                )
            )
            .firstMatch
    }

    // MARK: - Actions

    func openProfile(from testCase: BaseUITestCase) {
        testCase.waitAndTap(app.tabBars.buttons["Money"].firstMatch)
        testCase.waitAndTap(app.buttons["money-profile-button"])
        assertProfileLoaded()
    }

    func assertProfileLoaded() {
        XCTAssertTrue(accountRow.waitForExistence(timeout: 15), "Expected My Profile")
    }

    func enterAccount(from testCase: BaseUITestCase) {
        // Returning from Advanced or tapping the version footer can leave Account above the fold.
        if !accountRow.isHittable && accountRow.frame.minY < scrollView.frame.minY {
            scrollView.swipeDown()
        }
        testCase.scrollUpToAndTap(accountRow, in: scrollView)
        XCTAssertTrue(logOutRow.waitForExistence(timeout: 15), "Expected Account")
        XCTAssertTrue(accessKeyRow.waitForExistence(timeout: 15), "Expected Access Key in Account")
    }

    func enterPrivacy(from testCase: BaseUITestCase) {
        testCase.scrollUpToAndTap(privacyRow, in: scrollView)
        XCTAssertTrue(blockedRow.waitForExistence(timeout: 15), "Expected Privacy")
    }

    func enterAdvanced(from testCase: BaseUITestCase) {
        testCase.scrollUpToAndTap(advancedRow, in: scrollView)
        XCTAssertTrue(appearanceRow.waitForExistence(timeout: 15), "Expected Advanced")
    }

    func returnToProfile(from testCase: BaseUITestCase) {
        testCase.waitAndTap(app.navigationBars.buttons.firstMatch)
        assertProfileLoaded()
    }

    /// Taps the version footer `times` times, scrolling it into view first.
    /// Ten taps toggle beta access.
    func tapVersionFooter(_ times: Int, from testCase: BaseUITestCase) {
        testCase.scrollUpToAndTap(versionFooter, in: scrollView)
        for _ in 1..<times {
            versionFooter.tap()
        }
    }
}
