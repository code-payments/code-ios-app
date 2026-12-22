#if DEBUG
import XCTest
import notify

/// Pays Sam's request from the scripted wallet and checks the updated ticket.
final class ScriptedRequestPaySmokeTests: BaseUITestCase {
    override var additionalLaunchArguments: [String] {
        ["--e2e-scenario", "request-pay"]
    }

    func testOpenRequestAndPay() throws {
        try requireScriptedLaunch("request-pay")
        app.open(Self.loginTriggerURL)
        allowPushNotificationsIfNeeded()
        assertMainScreenReached()

        let wallet = WalletScreen(app: app)
        wallet.open(from: self)
        let funded = XCTNSPredicateExpectation(
            predicate: NSPredicate(format: "label CONTAINS %@", "$25.00"), object: wallet.balanceHeader
        )
        XCTAssertEqual(XCTWaiter().wait(for: [funded], timeout: 30), .completed)

        TipsUIScreen(app: app).open(from: self)
        let group = app.buttons.matching(identifier: "chat-row-group").firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: 30))
        XCTAssertTrue(group.label.contains("Scripted Group"))
        group.tap()

        let ticket = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND label CONTAINS %@", "From Sam", "$10.00 each"
        )).firstMatch
        waitUntilHittableAndTap(ticket)
        let pay = app.buttons["payment-request-pay-button"]
        waitUntilHittableAndTap(pay)
        XCTAssertTrue(app.staticTexts["Pay Sam"].waitForExistence(timeout: 10))
        let swipe = app.descendants(matching: .any).matching(NSPredicate(
            format: "label BEGINSWITH %@", "Pay Sam 10 dollars in "
        )).firstMatch
        XCTAssertTrue(swipe.waitForExistence(timeout: 30))
        let knob = swipe.coordinate(withNormalizedOffset: CGVector(dx: 0.08, dy: 0.5))
        knob.press(forDuration: 0.1, thenDragTo: swipe.coordinate(withNormalizedOffset: CGVector(dx: 0.95, dy: 0.5)))

        XCTAssertTrue(app.staticTexts["Paying Sam"].waitForExistence(timeout: 10))
        XCTAssertTrue(app.staticTexts["Usually a few seconds"].exists)
        XCTAssertEqual(notify_post("com.flipcash.scripted.release"), UInt32(NOTIFY_STATUS_OK))
        XCTAssertTrue(try sawPaidTray(), "Expected Paid and Payment sent together")

        let close = app.navigationBars["Request"].buttons["Close"]
        XCTAssertTrue(close.waitForExistence(timeout: 10))
        XCTAssertFalse(pay.exists)
        waitUntilHittableAndTap(close)
        let paid = app.descendants(matching: .any).matching(NSPredicate(
            format: "label CONTAINS %@ AND label CONTAINS %@ AND label CONTAINS %@", "From Sam", "1 paid", "You paid $10.00"
        )).firstMatch
        XCTAssertTrue(paid.waitForExistence(timeout: 10))
        XCTAssertFalse(paid.label.contains("Pay $10.00"))
        XCTAssertFalse(app.buttons["Pay $10.00"].exists)
    }

    private func sawPaidTray() throws -> Bool {
        // Both labels disappear after the 1 s `PaymentSuccess.hold`, before the first waitForExistence poll.
        let deadline = ContinuousClock.now + .seconds(10)
        while ContinuousClock.now < deadline {
            var nodes = [try app.snapshot()]
            var labels = Set<String>()
            while let node = nodes.popLast() {
                if node.elementType == .staticText { labels.insert(node.label) }
                nodes.append(contentsOf: node.children)
            }
            if labels.contains("Paid") && labels.contains("Payment sent") { return true }
        }
        return false
    }
}
#endif
