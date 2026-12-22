#if DEBUG
import XCTest

/// Exercises scripted sign-in without installing any feature.
final class ScriptedBaseSmokeTests: BaseUITestCase {
    override var additionalLaunchArguments: [String] { ["--e2e-scenario", "scripted-base"] }

    func testBaseSignsIn() throws {
        try requireScriptedLaunch("scripted-base")
        app.open(Self.loginTriggerURL)
        allowPushNotificationsIfNeeded()
        assertMainScreenReached()
        let wallet = WalletScreen(app: app)
        wallet.open(from: self)
        let balance = NSPredicate(format: "label CONTAINS %@", "$25.00")
        let funded = XCTNSPredicateExpectation(predicate: balance, object: wallet.balanceHeader)
        XCTAssertEqual(XCTWaiter().wait(for: [funded], timeout: 30), .completed)
    }
}
#endif
