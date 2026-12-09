//
//  BaseUITestCase.swift
//  FlipcashUITests
//

import XCTest

@MainActor
class BaseUITestCase: XCTestCase {

    let app = XCUIApplication()

    /// Whether this test case requires the user to be logged in.
    /// Override in subclasses that need authentication.
    var requiresAuthentication: Bool { false }

    /// Whether this test case requires login as the USDF-only-funded account.
    /// Override in subclasses that need to assert behavior specific to a
    /// wallet holding only USDF (no other currencies). Mutually exclusive
    /// with `requiresAuthentication`.
    var requiresUsdfOnlyAccount: Bool { false }

    /// Override to reset specific permissions before each test.
    /// Example: `[.photos, .camera]`
    var resetPermissions: [XCUIProtectedResource] { [] }

    /// Beta-flag option rawValues to enable for the test via `--beta-flags`.
    var enabledBetaFlags: [String] { [] }

    /// Launch arguments appended after the defaults, such as a text size.
    var additionalLaunchArguments: [String] { [] }

    override func setUp() async throws {
        try await super.setUp()
        continueAfterFailure = false

        app.launchArguments = ["--ui-testing", "-AppleLocale", "en_US", "-AppleLanguages", "(en)"]

        if !enabledBetaFlags.isEmpty {
            app.launchArguments.append("--beta-flags=\(enabledBetaFlags.joined(separator: ","))")
        }
        app.launchArguments += additionalLaunchArguments

        // The previous test's app instance can still be running here. The reset
        // API only promises that a running app "might" be terminated during the
        // reset, so stop it first and reset against a known-dead process.
        if !resetPermissions.isEmpty {
            app.terminate()
        }

        for permission in resetPermissions {
            app.resetAuthorizationStatus(for: permission)
        }

        // Always launch with `app.launch()` first so the configured
        // `launchArguments` (including `--ui-testing`) are applied and
        // `SessionAuthenticator.nukeForUITesting()` fires. `app.open(URL)`
        // alone uses URL-scheme dispatch and does NOT pass launchArguments,
        // which would leave the keychain in whatever state the previous run
        // left behind and let the auto-login path fire `createAccounts`.
        app.launch()

        if requiresAuthentication {
            try loginTestAccount()
        } else if requiresUsdfOnlyAccount {
            guard let accessKey = configuredAccessKey("UITestUsdfOnlyAccessKey") else {
                throw XCTSkip("FLIPCASH_UI_TEST_USDF_ONLY_ACCESS_KEY not set in secrets.local.xcconfig — skipping USDF-only UI test")
            }

            let loginURL = URL(string: "flipcash://login#e=\(accessKey.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? accessKey)")!
            app.open(loginURL)
        }
    }

    // MARK: - Helpers

    /// Logs into the funded test account via the login deeplink, skipping the
    /// test when no access key is configured. Callable mid-test after a
    /// relaunch as well as from `setUp`.
    func loginTestAccount() throws {
        guard let accessKey = configuredAccessKey("UITestAccessKey") else {
            throw XCTSkip("FLIPCASH_UI_TEST_ACCESS_KEY not set in secrets.local.xcconfig — skipping authenticated UI test")
        }

        let loginURL = URL(string: "flipcash://login#e=\(accessKey.addingPercentEncoding(withAllowedCharacters: .urlFragmentAllowed) ?? accessKey)")!
        app.open(loginURL)

        // Re-login resumes onboarding, which asks for push permission when it is
        // still undetermined on this simulator.
        allowPushNotificationsIfNeeded()
    }

    /// The access key under `infoKey`, or `nil` when it's unset or still the placeholder.
    private func configuredAccessKey(_ infoKey: String) -> String? {
        let accessKey = Bundle(for: Self.self).infoDictionary?[infoKey] as? String ?? ""
        // secrets.xcconfig, which CI builds with, ships `xxx` for both UI-test access keys.
        return accessKey.isEmpty || accessKey == "xxx" ? nil : accessKey
    }

    /// Registers a new account and walks onboarding to the main screen: Create registers
    /// the account, then phone, email and display name follow. The Access Key backup is
    /// no longer an onboarding step; it prompts once money arrives.
    func createFreshAccount() {
        completeOnboardingFromIntro()
        assertMainScreenReached()
    }

    /// Taps "Create a New Account" and drives the steps after it, up to the push
    /// permission ask when it shows.
    func completeOnboardingFromIntro() {
        waitAndTap(app.buttons["Create a New Account"])
        // Registration runs behind the Create button before the phone step pushes in.
        allowPhoneVerificationIfNeeded(timeout: 30)
        enterEmailIfNeeded()
        enterDisplayNameIfNeeded()
        allowPushNotificationsIfNeeded()
    }

    /// Waits for an element to appear and taps it. Fails the test if the element doesn't appear within the timeout.
    func waitAndTap(_ element: XCUIElement, timeout: TimeInterval = 30, _ message: String? = nil) {
        let defaultMessage = "Expected \(element) to exist within \(timeout)s"
        XCTAssertTrue(element.waitForExistence(timeout: timeout), message ?? defaultMessage)
        element.tap()
    }

    /// Waits for an element to be hittable (on-screen, not obscured, done animating) and taps it.
    /// Use this for elements that may still be animating into position (e.g. system permission dialogs).
    func waitUntilHittableAndTap(_ element: XCUIElement, timeout: TimeInterval = 30, _ message: String? = nil) {
        let predicate = NSPredicate(format: "isHittable == true")
        let expectation = XCTNSPredicateExpectation(predicate: predicate, object: element)
        let result = XCTWaiter().wait(for: [expectation], timeout: timeout)
        let defaultMessage = "Expected \(element) to be hittable within \(timeout)s"
        XCTAssertEqual(result, .completed, message ?? defaultMessage)
        element.tap()
    }

    /// Waits for an element to exist, swipes `container` up until it is hittable,
    /// and taps it.
    ///
    /// Use for content that is in the hierarchy but below the fold — an
    /// off-screen element is never hittable, so `waitUntilHittableAndTap` just
    /// burns its whole timeout waiting for a scroll that nothing performs.
    func scrollUpToAndTap(
        _ element: XCUIElement,
        in container: XCUIElement,
        maxSwipes: Int = 8,
        _ message: String? = nil
    ) {
        XCTAssertTrue(
            element.waitForExistence(timeout: 30),
            message ?? "Expected \(element) to exist within 30s"
        )

        // `.slow` keeps the scroll from flinging: a fling is still decelerating
        // when the swipe call returns, so the element the query just found
        // hittable has moved by the time the tap lands.
        var swipes = 0
        while !element.isHittable, swipes < maxSwipes {
            container.swipeUp(velocity: .slow)
            swipes += 1
        }

        XCTAssertTrue(
            element.isHittable,
            message ?? "Expected \(element) to be hittable after \(maxSwipes) swipes"
        )

        waitForStableFrame(element)
        element.tap()
    }

    /// Blocks until `element`'s frame stops moving, so a tap can't land on
    /// whatever slid into its place. Content arriving asynchronously (balances,
    /// recent activity) reflows the page under a scroll that has already ended,
    /// which a settled scroll offset alone wouldn't catch.
    func waitForStableFrame(_ element: XCUIElement, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        var previous = element.frame
        while Date() < deadline {
            Thread.sleep(forTimeInterval: 0.2)
            let current = element.frame
            if current == previous { return }
            previous = current
        }
    }

    /// Asserts that the main screen has been reached by checking for the Money
    /// tab on the Groups and Money bar.
    ///
    /// The tab bar hides itself once a screen is pushed onto the active tab's
    /// stack, so this only holds at a tab root — which is what "main screen"
    /// means at every call site.
    func assertMainScreenReached(timeout: TimeInterval = 30, _ message: String = "Expected to reach the main screen") {
        XCTAssertTrue(
            app.buttons["Money"].waitForExistence(timeout: timeout),
            message
        )
    }

    /// Navigates into the Give flow through a held currency's Send tile. Returns
    /// an `AmountEntryScreen` ready for amount entry; after Next, call
    /// `tapGiveAsCash()` to skip the recipient and show the bill.
    ///
    /// Picks the first non-USDF card, so the flow runs on a community currency.
    /// No balance retry: the Send tile is only drawn for a currency the account
    /// holds, so an unloaded balance shows up as a missing card, which
    /// `selectFirstCurrency` already waits out.
    ///
    /// The bill leaves the send screens pushed; `backOutOfGiveToCurrencyInfo()`
    /// returns to `CurrencyInfoScreen`.
    @discardableResult
    func navigateToGiveAmount() -> AmountEntryScreen {
        let wallet = WalletScreen(app: app)
        let currencyInfo = CurrencyInfoUIScreen(app: app)
        let amountEntry = AmountEntryScreen(app: app)

        wallet.open(from: self)
        wallet.selectFirstCurrency()
        currencyInfo.assertHeldTokenReached(timeout: 30)
        waitAndTap(currencyInfo.sendButton)

        XCTAssertTrue(
            amountEntry.keypadZero.waitForExistence(timeout: 30),
            "Expected the send keypad after tapping the currency's Send tile"
        )

        return amountEntry
    }

    /// Taps Or Give As Cash on Select Recipient, which turns the entered amount
    /// into a bill instead of a send to a chat.
    func tapGiveAsCash() {
        waitAndTap(app.buttons["Or Give As Cash"], timeout: 30, "Expected Or Give As Cash on Select Recipient")
    }

    /// Backs out of Select Recipient and the keypad to the currency's info
    /// screen. The bill leaves both pushed, so dismissing it reveals Select
    /// Recipient rather than `CurrencyInfoScreen`.
    func backOutOfGiveToCurrencyInfo() {
        let currencyInfo = CurrencyInfoUIScreen(app: app)
        for _ in 0..<2 where !currencyInfo.sendButton.waitForExistence(timeout: 3) {
            waitAndTap(app.buttons["BackButton"].firstMatch, timeout: 10, "Expected Back while leaving the give flow")
        }
    }

    /// Links an email on the onboarding email step. The address is saved without a
    /// verification code, so any well-formed one works. Returns when the step isn't shown.
    func enterEmailIfNeeded() {
        let emailField = app.textFields["Email"]
        guard emailField.waitForExistence(timeout: 15) else { return }
        emailField.tap()
        emailField.typeText("uitest@example.com")
        waitAndTap(app.buttons["onboarding-email-next-button"])
    }

    /// Enters a display name on the onboarding name step — the last mandatory
    /// step. Resilient to the screen not appearing (e.g. recovering an account
    /// that already has a name).
    func enterDisplayNameIfNeeded() {
        // OnboardingNameScreen signature: the "Your Name" text field.
        let nameField = app.textFields["Your Name"]
        guard nameField.waitForExistence(timeout: 15) else { return }
        nameField.tap()
        nameField.typeText("Test User")
        waitAndTap(app.buttons["onboarding-name-next-button"])
    }

    /// Drives the phone-verification flow using the backend mock phone
    /// (`+15005550000`), which auto-succeeds `SendVerificationCode` and
    /// `CheckVerificationCode` regardless of the typed code. Resilient to
    /// the case where the flow isn't presented (re-auth, prior verify).
    /// Detection uses per-screen elements rather than the navigation title
    /// because both EnterPhoneScreen and ConfirmPhoneScreen render under
    /// the same nav title.
    func allowPhoneVerificationIfNeeded(timeout: TimeInterval = 2) {
        // EnterPhoneScreen signature: the "Phone Number" text field.
        let phoneField = app.textFields["Phone Number"]
        guard phoneField.waitForExistence(timeout: timeout) else { return }
        phoneField.tap()
        // Enter the mock number in full international form, including the "+1"
        // country code. A valid number auto-advances to the code screen, so no
        // "Next" tap is needed.
        phoneField.typeText("+15005550000")

        // ConfirmPhoneScreen signature: the paragraph under the code boxes. The
        // button's title differs ("Confirm", or "Next" during onboarding), so the
        // paragraph, standard or onboarding copy, is the stable marker. The hidden
        // code field auto-focuses ~100ms after appear; six typed digits trigger
        // `confirmPhoneNumberCodeAction()` via the onChange hook.
        let codeExplanation = app.staticTexts.matching(NSPredicate(
            format: "label IN %@",
            [
                "An SMS message was sent to your phone number with a verification code. Please enter the verification code above.",
                "This confirms that this number belongs to you.",
            ]
        )).firstMatch
        XCTAssertTrue(
            codeExplanation.waitForExistence(timeout: 10),
            "Expected `ConfirmPhoneScreen` after submitting the mock phone number"
        )
        app.typeText("123456")

        // Success signal: the code screen's paragraph has gone away.
        let dismissed = NSPredicate(format: "exists == false")
        let expectation = XCTNSPredicateExpectation(predicate: dismissed, object: codeExplanation)
        let result = XCTWaiter().wait(for: [expectation], timeout: 15)
        XCTAssertEqual(
            result, .completed,
            "Phone verification did not advance past `ConfirmPhoneScreen` within 15s"
        )
    }

    /// Handles the push notification permission screen if it appears.
    /// The screen is skipped when notification permissions are already determined,
    /// so this helper is resilient to both states.
    func allowPushNotificationsIfNeeded(timeout: TimeInterval = 30) {
        let okButton = app.buttons["OK"]
        let deadline = Date().addingTimeInterval(timeout)

        // Account registration gates the screen, so after a fresh sign-up it can
        // take well over ten seconds to appear. The tab bar is the only other
        // outcome, and checking for it each round ends the wait immediately when
        // the screen was skipped.
        while !okButton.waitForExistence(timeout: 1) {
            if app.buttons["Money"].exists { return }
            if Date() >= deadline { return }
        }

        okButton.tap()

        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        waitUntilHittableAndTap(springboard.buttons["Allow"])
    }

    /// Taps the springboard "Allow" alert if it shows up, or returns as soon as
    /// `settled` reports the app moved on without one; fails when neither
    /// happens within `timeout`.
    func allowSystemAlertIfNeeded(timeout: TimeInterval = 60, orUntil settled: () -> Bool) {
        let springboard = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let allowButton = springboard.buttons["Allow"]
        let deadline = Date().addingTimeInterval(timeout)

        while Date() < deadline {
            if allowButton.exists, allowButton.isHittable {
                allowButton.tap()
                return
            }
            if settled() { return }
            Thread.sleep(forTimeInterval: 0.25)
        }

        XCTFail("Neither the system \"Allow\" alert nor the expected app state appeared within \(Int(timeout))s")
    }

    /// Everything legible on screen, for failure messages.
    func visibleText() -> String {
        app.staticTexts.allElementsBoundByIndex
            .prefix(15)
            .map(\.label)
            .filter { !$0.isEmpty }
            .joined(separator: " | ")
    }

    /// Handles the contacts permission flow if it appears. Resilient to:
    ///   - the determined-status case where the gate screen is skipped entirely
    ///   - the springboard "Continue" alert, which any iOS version may show
    ///     and which renders slowly on a loaded host
    ///   - the share picker, hosted in a dedicated XPC process on iOS 18+
    ///     (`com.apple.ContactsUI.LimitedAccessPromptView`) or by springboard
    /// One loop drives whichever system step is on screen and fails the test
    /// if the flow never completes — a swallowed miss leaves the alert
    /// covering the app and wedges every test that follows in the bundle.
    func allowContactsIfNeeded() {
        // The in-app priming button, targeted by identifier: a bare "Continue" label is ambiguous
        // (the scan screen's camera prompt behind the sheet carries the same label), and scoping to
        // `app` alone never matches the system alert's own "Continue" (`springboard`, tapped below).
        let appContinueButton = app.buttons["contacts-continue-button"]
        guard appContinueButton.waitForExistence(timeout: 5) else { return }
        appContinueButton.tap()

        let springboard   = XCUIApplication(bundleIdentifier: "com.apple.springboard")
        let limitedAccess = XCUIApplication(bundleIdentifier: "com.apple.ContactsUI.LimitedAccessPromptView")

        // Naming the bundle scopes each query without taking focus from the
        // picker (`.activate()` would launch the process fresh and steal
        // foreground). Queries against a non-running process return empty
        // hierarchies, so polling both hosts is safe.
        let sharePredicate = NSPredicate(format: "label BEGINSWITH[c] 'Share All'")
        let deadline = Date().addingTimeInterval(60)
        while Date() < deadline {
            for host in [limitedAccess, springboard] {
                let shareAll = host.buttons.matching(sharePredicate).firstMatch
                if shareAll.exists, shareAll.isHittable {
                    shareAll.tap()
                    return
                }
            }

            let continueButton = springboard.buttons["Continue"]
            if continueButton.exists, continueButton.isHittable {
                continueButton.tap()
            }

            Thread.sleep(forTimeInterval: 0.25)
        }

        XCTFail("Contacts permission flow did not complete within 60s — the system alert or share picker never became tappable")
    }

}
