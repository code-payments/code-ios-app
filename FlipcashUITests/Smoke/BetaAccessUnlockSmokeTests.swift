//
//  BetaAccessUnlockSmokeTests.swift
//  FlipcashUITests
//

import XCTest

/// Ten taps on the My Profile version card reveal Switch Accounts in Account
/// and Contracts in Advanced.
///
/// **State.** Beta access is stored in the keychain and outlives a launch;
/// `nukeForUITesting` does not clear it. The starting state is therefore
/// whatever the last run left behind — including a run that failed halfway
/// through the toggle — so the test locks it first and locks it again at the
/// end.
///
/// **Prerequisites:** the `FLIPCASH_UI_TEST_ACCESS_KEY` account only needs to be
/// loggable in.
@MainActor
final class BetaAccessUnlockSmokeTests: BaseUITestCase {

    override var requiresAuthentication: Bool { true }

    func testVersionFooter_tenTapsRevealSwitchAccounts() {
        let settings = SettingsUIScreen(app: app)

        assertMainScreenReached()
        settings.openProfile(from: self)
        lockBetaAccessIfUnlocked(settings)

        settings.tapVersionFooter(10, from: self)
        XCTAssertTrue(
            settings.versionToast("You are now a developer!").waitForExistence(timeout: 5),
            "Expected the tenth tap to say beta access is unlocked"
        )

        settings.enterAccount(from: self)
        XCTAssertTrue(
            settings.switchAccountsRow.waitForExistence(timeout: 10),
            "Expected Switch Accounts in Account once beta access is unlocked"
        )

        settings.returnToProfile(from: self)
        settings.tapVersionFooter(10, from: self)
        XCTAssertTrue(
            settings.versionToast("Beta features are hidden again").waitForExistence(timeout: 5),
            "Expected ten more taps to lock beta access again"
        )

        settings.enterAccount(from: self)
        XCTAssertTrue(
            settings.accessKeyRow.waitForExistence(timeout: 10),
            "Expected Account to be on screen"
        )
        XCTAssertFalse(
            settings.switchAccountsRow.exists,
            "Expected Switch Accounts to go away with beta access"
        )
    }

    /// Advanced › Contracts opens the contract versions in Beta Features.
    func testBetaFeatures_showsContractVersionsAfterUnlock() throws {
        let settings = SettingsUIScreen(app: app)

        assertMainScreenReached()
        settings.openProfile(from: self)
        lockBetaAccessIfUnlocked(settings)

        settings.tapVersionFooter(10, from: self)
        XCTAssertTrue(
            settings.versionToast("You are now a developer!").waitForExistence(timeout: 5),
            "Expected the tenth tap to say beta access is unlocked"
        )

        settings.enterAdvanced(from: self)
        scrollUpToAndTap(settings.contractsRow, in: settings.scrollView)
        XCTAssertTrue(app.navigationBars["Beta Features"].waitForExistence(timeout: 10))

        // The rows sit below the flag toggles and the Account section, so they
        // only enter the accessibility tree once scrolled near the screen. Match
        // any element type: the row's combined element is not always a Button.
        let ocpRow = app.descendants(matching: .any)["contract-row-ocp"]
        let flipcash2Row = app.descendants(matching: .any)["contract-row-flipcash2"]

        var swipes = 0
        while !flipcash2Row.exists, swipes < 8 {
            settings.scrollView.swipeUp(velocity: .slow)
            swipes += 1
        }

        XCTAssertTrue(ocpRow.waitForExistence(timeout: 5))
        XCTAssertTrue(flipcash2Row.exists)

        waitAndTap(app.navigationBars["Beta Features"].buttons.firstMatch)
        XCTAssertTrue(settings.appearanceRow.waitForExistence(timeout: 10), "Expected Advanced")
        settings.returnToProfile(from: self)
        settings.tapVersionFooter(10, from: self)
        XCTAssertTrue(
            settings.versionToast("Beta features are hidden again").waitForExistence(timeout: 5),
            "Expected ten more taps to lock beta access again"
        )
    }

    /// Locks beta access when a previous run left it unlocked, so the taps the
    /// test makes always start from the locked state and unlock.
    ///
    /// Switch Accounts is the readable signal for the stored flag: the footer
    /// itself says nothing until it is tapped, and a tap is the thing under
    /// test.
    private func lockBetaAccessIfUnlocked(_ settings: SettingsUIScreen) {
        settings.enterAccount(from: self)
        let isUnlocked = settings.switchAccountsRow.waitForExistence(timeout: 5)
        settings.returnToProfile(from: self)
        guard isUnlocked else { return }

        settings.tapVersionFooter(10, from: self)
        XCTAssertTrue(
            settings.versionToast("Beta features are hidden again").waitForExistence(timeout: 5),
            "Expected to lock the beta access a previous run left behind"
        )
    }
}
