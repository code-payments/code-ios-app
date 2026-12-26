//
//  WithdrawSmokeTests.swift
//  FlipcashUITests
//

#if DEBUG
import XCTest

/// Money's Withdraw on an account holding Dollars and another currency.
final class WithdrawSmokeTests: ScriptedWithdrawTestCase {

    override var scenario: String { "withdraw-mixed" }

    /// Withdraw opens amount entry, not the currency picker, and closing it returns to Money.
    func testWithdraw_landsOnAmountEntry() throws {
        try openMoney()
        openAmount()

        waitUntilHittableAndTap(app.buttons["Close"])
        assertOnMoney()
    }
}
#endif
