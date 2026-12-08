//
//  DiscoverCurrenciesSmokeTests.swift
//  FlipcashUITests
//

import XCTest

/// Covers the two currency-discovery tiles on the currencies screen, behind
/// "N currencies" on Money: Currency Leaderboard opens the leaderboard, and
/// Create Your Own Currency opens the creation summary.
///
/// The v1 pair was one route — Discover, opened as a sheet off the scanner, with
/// currency creation reached from the promo card at the top of its list. The
/// tab-bar UI splits them into sibling tiles and hides the promo card
/// (`CurrencyDiscoveryScreen.hidesPromo`), so the entries are checked side by
/// side rather than one through the other.
///
/// **Fixture.** Needs the standing `FLIPCASH_UI_TEST_ACCESS_KEY` account rather
/// than a fresh one: the currencies screen draws the tiles below its deck, and
/// an account holding no currency gets the empty message instead. The test only
/// navigates, so it leaves the account untouched.
final class DiscoverCurrenciesSmokeTests: BaseUITestCase {

    override var requiresAuthentication: Bool { true }

    func testWalletTiles_openDiscoverAndCurrencyCreation() throws {
        let wallet = WalletScreen(app: app)

        // MARK: Currency Leaderboard → the leaderboard.
        wallet.open(from: self)
        wallet.tapDiscoverCurrenciesTile(from: self)

        XCTAssertTrue(
            app.navigationBars["Currency Leaderboard"].waitForExistence(timeout: 10),
            "Expected the Currency Leaderboard after tapping its tile"
        )
        XCTAssertTrue(
            app.buttons.matching(identifier: "discover-leaderboard-row").firstMatch
                .waitForExistence(timeout: 30),
            "Expected the leaderboard to list at least one currency"
        )
        XCTAssertFalse(
            app.buttons["discover-create-currency-card"].exists,
            "The promo card belongs to v1 — creation has its own Wallet tile now"
        )

        // MARK: Create Your Own Currency → the creation summary.
        // Discover is pushed over the currencies screen, so back lands there,
        // with the other tile below the deck.
        waitAndTap(app.navigationBars.buttons.firstMatch)
        XCTAssertTrue(
            app.navigationBars["Currencies"].waitForExistence(timeout: 15),
            "Expected the Currencies screen after leaving Discover"
        )

        scrollUpToAndTap(wallet.createCurrencyTile, in: wallet.scrollView)
        XCTAssertTrue(
            app.navigationBars["Create Your Currency"].waitForExistence(timeout: 10),
            "Expected the Create Your Currency summary after tapping its tile"
        )
    }
}
