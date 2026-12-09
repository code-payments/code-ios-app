//
//  WalletUsdfRowRegressionTests.swift
//  FlipcashUITests
//

import XCTest

/// Regression: the wallet must show USDF's balance when USDF is the only holding.
/// A prior refactor collapsed the separate "reserves" row into the unified
/// `sortedBalances` list but kept a `hasBalances` gate that ignored USDF, so a
/// USDF-only-funded wallet rendered the "No Balance Yet" empty state even though
/// the user had ~$1 USDF.
///
/// Money lists currencies only on the Currencies screen, behind "N currencies",
/// which it hides at one currency or fewer. The USDF-only account therefore shows
/// the balance header and no currencies entry point.
///
/// **Prerequisites:**
/// - `FLIPCASH_UI_TEST_USDF_ONLY_ACCESS_KEY` set in `secrets.local.xcconfig`
/// - The account behind the key must hold a displayable USDF balance and
///   **no** non-USDF currencies (mixed-funding accounts are covered by other
///   regression tests).
final class WalletUsdfRowRegressionTests: BaseUITestCase {

    override var requiresUsdfOnlyAccount: Bool { true }

    func testWallet_showsUsdfBalance_onUsdfOnlyAccount() {
        let wallet = WalletScreen(app: app)

        assertMainScreenReached()
        wallet.open(from: self)

        XCTAssertTrue(
            wallet.balanceHeader.waitForExistence(timeout: 30),
            "Money must show the balance header when the wallet holds displayable USDF."
        )
        XCTAssertNotEqual(
            wallet.balanceHeader.label, "$0.00",
            "Balance header must show the USDF balance — regression of the hasBalances gate that ignored USDF."
        )
        XCTAssertTrue(
            wallet.addMoneyButton.exists && wallet.withdrawButton.exists,
            "Money must offer Add Money and Withdraw for a funded wallet."
        )
        XCTAssertFalse(
            wallet.currenciesButton.exists,
            "A USDF-only account holds one currency, so \"N currencies\" must be hidden."
        )
    }
}
