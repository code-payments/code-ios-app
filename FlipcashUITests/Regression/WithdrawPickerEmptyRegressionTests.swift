//
//  WithdrawPickerEmptyRegressionTests.swift
//  FlipcashUITests
//

#if DEBUG
import XCTest

/// Guards the account the old withdraw picker once showed as empty: one that holds only Dollars.
/// Its Withdraw takes taps and opens amount entry on the Dollars it holds.
final class WithdrawPickerEmptyRegressionTests: ScriptedWithdrawTestCase {

    override var scenario: String { "withdraw-dollars" }

    func testWithdraw_opensAmountEntry_onDollarsOnlyAccount() throws {
        try openMoney()
        openAmount()

        XCTAssertTrue(app.staticTexts["Enter up to $25.00"].waitForExistence(timeout: 10), visibleText())
        XCTAssertFalse(app.staticTexts["withdraw-picker-empty"].exists)
    }
}
#endif
