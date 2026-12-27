//
//  WithdrawSmokeTests.swift
//  FlipcashUITests
//

#if DEBUG
import XCTest

/// Money and Dollars on an account holding Dollars and another currency.
final class WithdrawSmokeTests: ScriptedWithdrawTestCase {

    override var scenario: String { "withdraw-mixed" }

    func testDollarsWithdrawReachesReviewAndClosesToDollars() throws {
        try openMoney()
        money.openCurrencies(from: self)
        waitUntilHittableAndTap(money.usdfRow)
        let info = CurrencyInfoUIScreen(app: app)
        info.assertDollarsReached()
        waitUntilHittableAndTap(info.moreButton)
        waitUntilHittableAndTap(info.withdrawRow)
        guard AmountEntryScreen(app: app).keypadZero.waitForExistence(timeout: 10) else {
            return XCTFail(visibleText())
        }
        enterWithdrawal(digits: "10")
        waitUntilHittableAndTap(app.navigationBars["Review Withdrawal"].buttons.firstMatch)
        waitUntilHittableAndTap(app.navigationBars["Withdraw to Wallet"].buttons.firstMatch)
        waitUntilHittableAndTap(app.navigationBars["Amount to Withdraw"].buttons["Close"].firstMatch)
        XCTAssertTrue(AmountEntryScreen(app: app).keypadZero.waitForNonExistence(timeout: 10))
        info.assertDollarsReached()
    }

    /// Withdraw opens amount entry, not the currency picker, and closing it returns to Money.
    func testWithdraw_landsOnAmountEntry() throws {
        try openMoney()
        openAmount()

        waitUntilHittableAndTap(app.buttons["Close"])
        assertOnMoney()
    }
}

/// Jeffy is the front card here, so a tap by identifier lands on the exposed token.
final class WithdrawTokenSmokeTests: ScriptedWithdrawTestCase {

    override var scenario: String { "withdraw-full-balance" }

    func testTokenWithdrawStillPushesAmount() throws {
        try openMoney()
        money.openCurrencies(from: self)
        waitUntilHittableAndTap(money.firstCurrencyRow)
        let info = CurrencyInfoUIScreen(app: app)
        info.assertHeldTokenReached()
        waitUntilHittableAndTap(info.moreButton)
        waitUntilHittableAndTap(info.withdrawRow)
        XCTAssertTrue(app.navigationBars["Amount to Withdraw"].waitForExistence(timeout: 10), visibleText())
        XCTAssertFalse(app.navigationBars["Amount to Withdraw"].buttons["Close"].exists)
    }
}
#endif
