#if DEBUG
import XCTest
import notify

/// Drives the production Withdraw v2 flow against the strict in-process server. Each scenario gets
/// its own class, because the scenario is a launch argument.
class ScriptedWithdrawTestCase: BaseUITestCase {

    /// The scenario to launch with.
    var scenario: String { "" }

    override var additionalLaunchArguments: [String] { ["--e2e-scenario", scenario] }

    private static let address = "9Rue1JwJedqLRxVNnBa9xQMopvGMjBNJPwbfdnV3b36d"

    var receiptTitle: XCUIElement { app.staticTexts["withdraw-receipt-title"] }
    var swipe: XCUIElement { app.buttons["Swipe to Withdraw"] }

    var money: WalletScreen { WalletScreen(app: app) }

    /// Signs in and opens the Money tab, ending once Withdraw takes taps.
    func openMoney() throws {
        try requireScriptedLaunch(scenario)
        app.open(Self.loginTriggerURL)
        allowPushNotificationsIfNeeded()
        assertMainScreenReached()
        money.open(from: self)
        assertOnMoney()
    }

    /// Asserts Money shows with nothing over it and its Withdraw takes taps.
    func assertOnMoney() {
        let ready = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "isHittable == true AND enabled == true"),
            object: money.withdrawButton
        )
        XCTAssertEqual(XCTWaiter().wait(for: [ready], timeout: 30), .completed, visibleText())
        XCTAssertFalse(AmountEntryScreen(app: app).keypadZero.exists)
    }

    /// Taps Money's Withdraw, which lands on amount entry with no picker, intro or question first.
    func openAmount() {
        waitUntilHittableAndTap(money.withdrawButton)
        XCTAssertTrue(AmountEntryScreen(app: app).keypadZero.waitForExistence(timeout: 30), visibleText())
        XCTAssertFalse(app.staticTexts["Select Currency"].exists)
        XCTAssertFalse(app.staticTexts["Are You Sure?"].exists)
    }

    /// Signs in, opens the flow from Money and enters `digits` and the scenario's address, ending on
    /// Review.
    func openReview(digits: String) throws {
        try openMoney()
        capture("money")
        reachReview(digits: digits)
    }

    /// Opens the flow from Money and enters `digits` and the scenario's address, ending on Review.
    /// `visit` sets a later visit's captures apart.
    func reachReview(digits: String, visit: String = "") {
        openAmount()
        enterWithdrawal(digits: digits, visit: visit)
    }

    /// Enters the amount and scripted address from either opening page, stopping on Review.
    func enterWithdrawal(digits: String, visit: String = "") {
        let amount = AmountEntryScreen(app: app)
        for digit in digits {
            waitUntilHittableAndTap(amount.keypadButton(String(digit)))
        }
        capture("amount\(visit)")
        waitUntilHittableAndTap(amount.nextButton)

        let field = app.textFields["withdraw-address-field"]
        waitUntilHittableAndTap(field)
        // Return ends editing, which is when a typed address is checked.
        field.typeText(Self.address + "\n")
        XCTAssertTrue(app.staticTexts["Valid Solana address"].waitForExistence(timeout: 15), visibleText())
        capture("address\(visit)")
        waitUntilHittableAndTap(app.buttons["withdraw-address-next"])

        XCTAssertTrue(app.staticTexts["withdraw-warning"].waitForExistence(timeout: 30), visibleText())
        capture("review\(visit)")
    }

    /// Drags the swipe control's thumb to the end.
    func swipeToWithdraw() {
        XCTAssertEqual(app.state, .runningForeground)
        XCTAssertTrue(swipe.waitForExistence(timeout: 10), visibleText())
        let enabled = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: swipe)
        XCTAssertEqual(XCTWaiter().wait(for: [enabled], timeout: 20), .completed)
        let knob = swipe.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5))
        knob.press(forDuration: 0.1, thenDragTo: swipe.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)))
    }

    /// Asserts the swipe was refused in place with the retry line, without blaming the balance or
    /// asking to accept a new amount, and that it re-arms on `receive`.
    func assertSwipeAgain(receive: String) {
        let notice = app.staticTexts["withdraw-retry-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 30), visibleText())
        XCTAssertEqual(notice.label, "Swipe didn't go through. Swipe again to retry.")
        capture("swipe-failed")

        let landed = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label == %@", receive),
            object: app.staticTexts["withdraw-review-receive"]
        )
        let armed = XCTNSPredicateExpectation(predicate: NSPredicate(format: "enabled == true"), object: swipe)
        XCTAssertEqual(XCTWaiter().wait(for: [landed, armed], timeout: 20), .completed, visibleText())
        capture("review-new-terms")

        XCTAssertTrue(notice.exists)
        XCTAssertFalse(app.staticTexts["Insufficient Balance"].exists)
        XCTAssertFalse(app.buttons["withdraw-review-accept"].exists)
        XCTAssertFalse(receiptTitle.exists)
    }

    /// Applies the scenario's `release` event. Not named `release`, which would override NSObject's.
    func postScriptedRelease() {
        XCTAssertEqual(notify_post("com.flipcash.scripted.release"), UInt32(NOTIFY_STATUS_OK))
    }

    /// Checks the scripted amount and destination before closing the receipt.
    func assertReceiptAndTapDone(amount: String) {
        XCTAssertTrue(receiptTitle.waitForExistence(timeout: 30), visibleText())
        XCTAssertEqual(receiptTitle.label, "Withdrawal Sent")
        XCTAssertEqual(app.staticTexts["withdraw-receipt-amount"].label, amount)
        XCTAssertEqual(app.staticTexts["withdraw-receipt-destination"].label, "Sent on Solana to \(Self.address)")
        XCTAssertFalse(swipe.exists)
        capture("receipt")
        waitUntilHittableAndTap(app.buttons["withdraw-receipt-done"])
        XCTAssertTrue(receiptTitle.waitForNonExistence(timeout: 10))
    }

    /// Finishes a withdrawal opened from Money.
    func assertReceiptAndFinish(amount: String) {
        assertReceiptAndTapDone(amount: amount)
        assertOnMoney()
        capture("money-done")
    }

    /// Keeps a screenshot named after the scenario and `state` in the result bundle.
    func capture(_ state: String) {
        let attachment = XCTAttachment(screenshot: app.screenshot())
        attachment.name = "\(scenario)-\(state)"
        attachment.lifetime = .keepAlways
        add(attachment)
    }
}

/// A Dollars-only send that stays unsettled past 30 s, then confirms by itself once it settles.
final class ScriptedWithdrawPendingSmokeTests: ScriptedWithdrawTestCase {
    override var scenario: String { "withdraw-pending" }

    func testStillProcessingThenReceipt() throws {
        try openReview(digits: "10")
        swipeToWithdraw()

        XCTAssertTrue(app.staticTexts["withdraw-submitting"].waitForExistence(timeout: 10), visibleText())
        capture("submitting")
        XCTAssertFalse(app.staticTexts["Still Processing"].exists)

        XCTAssertTrue(app.staticTexts["Still Processing"].waitForExistence(timeout: 45), visibleText())
        XCTAssertFalse(app.staticTexts["withdraw-submitting"].exists)
        capture("still-processing")

        // Still unsettled: Check Status polls and the tray stays.
        waitUntilHittableAndTap(app.buttons["Check Status"])
        XCTAssertTrue(app.staticTexts["Still Processing"].exists)
        XCTAssertFalse(receiptTitle.exists)

        postScriptedRelease()
        assertReceiptAndFinish(amount: "$9.75 USDC")
    }

    /// Leaves for Money while Check Status is still asking. Money shows the send Processing and takes
    /// no second one until the server settles it. The same amount then needs its own Review and
    /// swipe. The call log holds the one send.
    func testLeavingForMoneyNeverSendsTwice() throws {
        try openReview(digits: "10")
        swipeToWithdraw()
        XCTAssertTrue(app.staticTexts["Still Processing"].waitForExistence(timeout: 45), visibleText())
        waitUntilHittableAndTap(app.buttons["Check Status"])
        waitUntilHittableAndTap(app.buttons["Done"])

        // Nothing is tapped here, so Money shows only if Done landed on it.
        assertMoneyProcessing()
        capture("money-processing")
        XCTAssertFalse(money.withdrawButton.isEnabled)
        XCTAssertEqual(processingRows.count, 1, visibleText())

        postScriptedRelease()
        assertOnMoney()
        XCTAssertEqual(processingRows.count, 0, visibleText())
        XCTAssertFalse(receiptTitle.exists)
        capture("money-settled")

        // The earlier send's success is not this visit's: Review waits for a swipe of its own.
        reachReview(digits: "10", visit: "-again")
        XCTAssertTrue(swipe.waitForExistence(timeout: 10), visibleText())
        XCTAssertFalse(receiptTitle.exists)
        XCTAssertFalse(app.staticTexts["Insufficient Balance"].exists)
        XCTAssertFalse(app.staticTexts["Still Processing"].exists)
    }

    private var processingRows: XCUIElementQuery {
        app.descendants(matching: .any).matching(
            NSPredicate(format: "identifier == %@ AND label CONTAINS %@", "recent-activity-row", "Processing")
        )
    }

    /// Asserts Money shows with nothing over it, a withdrawal Processing and Withdraw taking no taps.
    private func assertMoneyProcessing() {
        let blocked = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "exists == true AND enabled == false"),
            object: money.withdrawButton
        )
        XCTAssertEqual(XCTWaiter().wait(for: [blocked], timeout: 15), .completed, "Money's Withdraw takes taps: \(visibleText())")
        XCTAssertTrue(processingRows.firstMatch.waitForExistence(timeout: 5), "No Processing row: \(visibleText())")
        XCTAssertTrue(processingRows.firstMatch.isHittable)
        XCTAssertFalse(app.staticTexts["Still Processing"].exists)
        XCTAssertFalse(app.staticTexts["Insufficient Balance"].exists)
        XCTAssertFalse(receiptTitle.exists)
    }
}

/// A Dollars-only send that confirms in place.
final class ScriptedWithdrawDollarsSmokeTests: ScriptedWithdrawTestCase {
    override var scenario: String { "withdraw-dollars" }

    func testSendsOnce() throws {
        try openReview(digits: "10")
        swipeToWithdraw()
        assertReceiptAndFinish(amount: "$9.75 USDC")
    }
}

/// The flat fee can't be read at the swipe, so nothing is sent and the swipe re-arms.
final class ScriptedWithdrawFeeUnavailableSmokeTests: ScriptedWithdrawTestCase {
    override var scenario: String { "withdraw-flat-fee-unavailable" }

    func testSwipeIsRefused() throws {
        try openReview(digits: "10")
        postScriptedRelease()
        swipeToWithdraw()

        let notice = app.staticTexts["withdraw-retry-notice"]
        XCTAssertTrue(notice.waitForExistence(timeout: 30), visibleText())
        capture("swipe-failed")
        XCTAssertEqual(notice.label, "Swipe didn't go through. Swipe again to retry.")
        XCTAssertTrue(swipe.waitForExistence(timeout: 5), visibleText())
        XCTAssertFalse(receiptTitle.exists)
    }
}

/// The flat fee doubles before the swipe, so nothing is sent until the new fee is reviewed.
final class ScriptedWithdrawFeeChangedSmokeTests: ScriptedWithdrawTestCase {
    override var scenario: String { "withdraw-flat-fee-changed" }

    func testChangedFeeIsReviewedAgain() throws {
        try openReview(digits: "10")
        XCTAssertEqual(app.staticTexts["withdraw-review-receive"].label, "$9.75 USDC")
        postScriptedRelease()
        swipeToWithdraw()

        assertSwipeAgain(receive: "$9.50 USDC")
        XCTAssertFalse(app.descendants(matching: .any)["withdraw-review-pill"].exists)
    }
}

/// The pool's sell fee rises before the swipe, so nothing is sold or sent.
final class ScriptedWithdrawPoolFeeChangedSmokeTests: ScriptedWithdrawTestCase {
    override var scenario: String { "withdraw-pool-fee-changed" }

    func testSwipeIsRefused() throws {
        try openReview(digits: "10")
        postScriptedRelease()
        swipeToWithdraw()

        assertSwipeAgain(receive: "$9.75 USDC")
    }
}

/// The CAD rate moves on Review, so the new amount has to be accepted before the swipe.
final class ScriptedWithdrawChangedTermsSmokeTests: ScriptedWithdrawTestCase {
    override var scenario: String { "withdraw-changed-terms" }

    func testNewAmountIsAcceptedThenSent() throws {
        try openReview(digits: "14")
        postScriptedRelease()

        let accept = app.buttons["withdraw-review-accept"]
        XCTAssertTrue(accept.waitForExistence(timeout: 40), visibleText())
        XCTAssertFalse(swipe.exists)
        capture("receive-amount-changed")
        waitUntilHittableAndTap(accept)

        swipeToWithdraw()
        assertReceiptAndFinish(amount: "$8.45 USDC")
    }
}

/// One sale into Dollars, then one send.
final class ScriptedWithdrawMixedSmokeTests: ScriptedWithdrawTestCase {
    override var scenario: String { "withdraw-mixed" }

    func testSellsThenSends() throws {
        try openReview(digits: "10")
        swipeToWithdraw()
        assertReceiptAndFinish(amount: "$9.69 USDC")
    }
}

/// Two sales into Dollars, then one send.
final class ScriptedWithdrawTwoSalesSmokeTests: ScriptedWithdrawTestCase {
    override var scenario: String { "withdraw-two-sales" }

    func testSellsBothThenSends() throws {
        try openReview(digits: "10")
        swipeToWithdraw()
        assertReceiptAndFinish(amount: "$9.65 USDC")
    }
}
#endif
