//
//  BlockUnblockSmokeTests.swift
//  FlipcashUITests
//

import XCTest

/// End-to-end round-trip for the Blocking feature: block a user from their tip
/// DM, confirm the conversation disappears from the Chat tab, then unblock them
/// from My Profile and confirm the block is cleared.
///
/// **Fixture (non-mutating by design).** The Block affordance only exists on a
/// tip-DM conversation, so the test drives whatever tip DM the standing
/// `FLIPCASH_UI_TEST_ACCESS_KEY` account already has — it never sends a tip and
/// captures the counterpart's name dynamically. With no tip DM in the feed the
/// test skips rather than fabricating one. The block/unblock round-trip restores
/// the account's blocklist to its starting state; `tearDown` re-runs the unblock
/// best-effort if an assertion fails after the block lands, so a failed run never
/// leaves the shared account with a user blocked.
///
/// **Prerequisites:** the standing account needs a tip profile and at least one
/// tip DM in its Chat tab.
@MainActor
final class BlockUnblockSmokeTests: BaseUITestCase {

    override var requiresAuthentication: Bool { true }

    /// The counterpart blocked during the test, cleared once unblocked. Non-nil
    /// in `tearDown` means the round-trip failed after the block — clean it up.
    private var blockedName: String?

    override func setUp() async throws {
        try await super.setUp()
        // The full round-trip crosses several screens and two sheets.
        executionTimeAllowance = 600
    }

    /// Blocks the first tip-DM counterpart, asserts their chat leaves the Chat
    /// tab, then unblocks them from My Profile and asserts the block is gone.
    func testBlock_hidesTipConversation_thenUnblockRestores() throws {
        let tips = TipsUIScreen(app: app)
        let settings = SettingsUIScreen(app: app)
        let blocked = BlockedUsersUIScreen(app: app)

        assertMainScreenReached()

        // MARK: Reach a tip DM (skip when the account has none).
        tips.open(from: self)
        // The Chat tab lists groups too; only a tip DM has a counterpart to block.
        guard let row = tips.firstTipDMRow() else {
            throw XCTSkip("No tip DM in the standing account's Chat tab — skipping the block/unblock round-trip")
        }
        // The row label is the counterpart's display name, then ", <n> unread
        // messages" when unread and ", muted" when muted. Strip it to the bare
        // name, which the conversation title, the block dialog, and the
        // blocked-list row share.
        let name = row.label
            .replacingOccurrences(of: #", (\d+ )?unread messages?"#, with: "", options: .regularExpression)
            .replacingOccurrences(of: ", muted", with: "")
        XCTAssertFalse(name.isEmpty, "Expected the tip conversation row to carry the counterpart's name")
        row.tap()

        // MARK: Open the counterpart's profile from the conversation.
        // The tip DM already exists, so its bar leads with the attach menu — wait
        // for it so the transcript has loaded before reaching for the title.
        XCTAssertTrue(
            app.buttons["attach-menu-button"].waitForExistence(timeout: 30),
            "Expected the tip DM conversation to open with the attach menu"
        )
        // The nav-title item is a button (label = the name) only when blocking is
        // enabled and the tip counterpart resolves — both hold here.
        let titleButton = app.buttons[name].firstMatch
        XCTAssertTrue(
            titleButton.waitForExistence(timeout: 15),
            "Expected the conversation title to be a tappable profile button for '\(name)'"
        )
        titleButton.tap()

        // MARK: Block from the profile screen.
        waitAndTap(app.buttons["profile-overflow"], timeout: 30, "Expected the overflow menu on the profile screen")
        waitAndTap(app.buttons["Block"], timeout: 10, "Expected Block in the profile's overflow menu")
        let blockDialog = app.otherElements
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "Block "))
            .firstMatch
        XCTAssertTrue(blockDialog.waitForExistence(timeout: 10), "Expected the block confirmation dialog")
        blockDialog.buttons["Block"].tap()
        blockedName = name

        // MARK: The chat leaves the Chat tab.
        // Block returns to the Chat tab's root; the reconcile hides the
        // conversation, so assert the row's absence rather than an empty state —
        // the account may still hold other tip DMs.
        let hiddenRow = app.buttons.matching(NSPredicate(format: "label BEGINSWITH %@", name)).firstMatch
        XCTAssertTrue(
            hiddenRow.waitForNonExistence(timeout: 20),
            "Expected '\(name)' tip conversation to disappear from the Chat tab after blocking"
        )

        // MARK: Unblock from My Profile › Privacy › Blocked.
        settings.openProfile(from: self)
        settings.enterPrivacy(from: self)
        scrollUpToAndTap(settings.blockedRow, in: settings.scrollView)
        blocked.assertLoaded(from: self)

        let blockedRow = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        XCTAssertTrue(
            blockedRow.waitForExistence(timeout: 20),
            "Expected '\(name)' to appear in the Blocked list"
        )
        blockedRow.tap()

        let unblockDialog = app.otherElements
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "Unblock "))
            .firstMatch
        XCTAssertTrue(unblockDialog.waitForExistence(timeout: 10), "Expected the unblock confirmation dialog")
        unblockDialog.buttons["Unblock"].tap()

        // MARK: The block is cleared.
        // A bare `blockedRow` query would also match this person's rows still in the
        // tree under the Money tab (recent activity), so the check is scoped to the
        // Blocked screen: its empty state, or its list without the row.
        let deadline = Date().addingTimeInterval(20)
        var cleared = false
        while Date() < deadline, !cleared {
            cleared = blocked.emptyStateHeading.exists
                || (blocked.navigationBar.exists
                    && blocked.list.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).count == 0)
            if !cleared { Thread.sleep(forTimeInterval: 0.25) }
        }
        XCTAssertTrue(cleared, "Expected '\(name)' to leave the Blocked list after unblocking")
        blockedName = nil
    }

    override func tearDown() async throws {
        // A block that landed but wasn't undone (an assertion failed mid-flow)
        // would leave the shared account dirty. Relaunch clean and remove it
        // best-effort; never assert, so teardown can't mask the real failure.
        if let name = blockedName {
            blockedName = nil
            app.launch()
            try? loginTestAccount()
            bestEffortUnblock(named: name)
        }
        try await super.tearDown()
    }

    /// Navigates My Profile › Privacy › Blocked and unblocks `name` if present,
    /// tolerating every step so a failed test's teardown stays quiet. It cannot
    /// reuse `SettingsUIScreen`'s navigation helpers: those assert, and a
    /// teardown assertion would mask the failure that brought us here.
    private func bestEffortUnblock(named name: String) {
        let settings = SettingsUIScreen(app: app)
        let money = app.tabBars.buttons["Money"].firstMatch
        guard money.waitForExistence(timeout: 30) else { return }
        money.tap()
        let profile = app.buttons["money-profile-button"]
        guard profile.waitForExistence(timeout: 30) else { return }
        profile.tap()
        guard settings.privacyRow.waitForExistence(timeout: 30),
              scrollTo(settings.privacyRow, in: settings.scrollView) else { return }
        settings.privacyRow.tap()
        guard scrollTo(settings.blockedRow, in: settings.scrollView) else { return }
        settings.blockedRow.tap()

        let row = app.buttons.matching(NSPredicate(format: "label CONTAINS %@", name)).firstMatch
        guard row.waitForExistence(timeout: 15) else { return }
        row.tap()
        let dialog = app.otherElements
            .matching(NSPredicate(format: "identifier BEGINSWITH %@", "Unblock "))
            .firstMatch
        guard dialog.waitForExistence(timeout: 10) else { return }
        dialog.buttons["Unblock"].tap()
    }

    /// Swipes `container` until `element` is hittable, reporting whether it got
    /// there. The non-asserting counterpart of `scrollUpToAndTap`, for teardown.
    private func scrollTo(_ element: XCUIElement, in container: XCUIElement, maxSwipes: Int = 6) -> Bool {
        guard element.waitForExistence(timeout: 10) else { return false }
        var swipes = 0
        while !element.isHittable && swipes < maxSwipes {
            container.swipeUp(velocity: .slow)
            swipes += 1
        }
        return element.isHittable
    }
}
