#if DEBUG
import XCTest
import notify

/// Records the calls that open the Pay tray without submitting a payment.
final class ScriptedRequestPaySmokeTests: BaseUITestCase {
    override var additionalLaunchArguments: [String] {
        ["--e2e-scenario", "request-pay:record", "--probe-payment-notification"]
    }

    func testOpenRequestAndPay() throws {
        try requireScriptedLaunch("request-pay:record")
        assertAppReceivesRelease()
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
        waitUntilHittableAndTap(app.buttons["payment-request-pay-button"])
        let swipe = app.descendants(matching: .any).matching(NSPredicate(
            format: "label BEGINSWITH %@", "Pay Sam 10 dollars in "
        )).firstMatch
        XCTAssertTrue(swipe.waitForExistence(timeout: 30))
    }

    private func assertAppReceivesRelease() {
        let received = expectation(description: "App acknowledged the Darwin notification")
        var token: Int32 = 0
        let status = notify_register_dispatch("com.flipcash.scripted.received", &token, .main) { _ in
            received.fulfill()
        }
        XCTAssertEqual(status, UInt32(NOTIFY_STATUS_OK))
        defer { notify_cancel(token) }
        XCTAssertEqual(notify_post("com.flipcash.scripted.release"), UInt32(NOTIFY_STATUS_OK))
        wait(for: [received], timeout: 5)
    }
}
#endif
