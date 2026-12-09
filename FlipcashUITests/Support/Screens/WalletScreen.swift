//
//  WalletScreen.swift
//  FlipcashUITests
//

import XCTest

/// Page object for the Money tab: the balance header, the deck of per-currency
/// bill cards, and the currencies screen behind "N currencies", whose tiles sit
/// below its deck.
@MainActor
struct WalletScreen {

    /// How far below a card's top edge to tap: half the deck's 64pt per-card
    /// reveal, so the point sits inside the strip no card overlaps.
    private static let visibleStripInset: CGFloat = 32

    private let app: XCUIApplication

    init(app: XCUIApplication) {
        self.app = app
    }

    // MARK: - Elements

    /// The wallet's scrolling content, the container the tiles are scrolled in.
    var scrollView: XCUIElement { app.scrollViews.firstMatch }

    /// The first non-USDF currency card. Identified by the card's accessibility
    /// identifier rather than `app.cells`, since the wallet is a `ScrollView` of
    /// stacked cards rather than a `List`. The USDF card carries the distinct
    /// identifier "currency-row-usdf" so this selector reliably targets an
    /// investable token regardless of where USDF sorts.
    ///
    /// Tap it with ``selectFirstCurrency()``, never with `tap()` — see
    /// ``tapVisibleStrip(of:)``.
    var firstCurrencyRow: XCUIElement {
        app.buttons.matching(identifier: "currency-row").firstMatch
    }

    /// The USDF card in the wallet. Always present once balances have synced.
    var usdfRow: XCUIElement {
        app.buttons["currency-row-usdf"]
    }

    /// The balance header button that shows the flag + total amount + chevron.
    var balanceHeader: XCUIElement { app.buttons["balance-header"] }

    /// The "Add Money" button in the Money header. Matched by identifier, which is
    /// stable across label changes.
    var addMoneyButton: XCUIElement { app.buttons["money-add-money-button"] }

    /// The "Withdraw" button in the Money header, which pushes the currency picker
    /// onto the wallet's own stack.
    var withdrawButton: XCUIElement { app.buttons["money-withdraw-button"] }

    /// "N currencies" under the balance, which pushes the currencies screen.
    var currenciesButton: XCUIElement { app.buttons["money-currencies-button"] }

    /// The "Currency Leaderboard" tile on the currencies screen, which pushes the
    /// leaderboard onto the Money stack — v1 opened it as a sheet off the scanner.
    var discoverCurrenciesTile: XCUIElement { app.buttons["wallet-tile-discover-currencies"] }

    /// The "Create Your Own Currency" tile on the currencies screen, which pushes
    /// the creation summary directly. It replaces Discover's promo card, which the
    /// tab-bar UI hides (`CurrencyDiscoveryScreen.hidesPromo`).
    var createCurrencyTile: XCUIElement { app.buttons["wallet-tile-create-currency"] }

    // MARK: - Actions

    /// Opens the Money tab and waits for it to load.
    func open(from testCase: BaseUITestCase) {
        testCase.waitAndTap(app.tabBars.buttons["Money"].firstMatch)
    }

    /// Taps the balance header to open the region selection sheet.
    func tapBalanceHeader(from testCase: BaseUITestCase) {
        testCase.waitAndTap(balanceHeader)
    }

    /// Taps "Add Money" in the Money header, which is on screen without scrolling.
    func tapAddMoney(from testCase: BaseUITestCase) {
        testCase.waitAndTap(addMoneyButton)
    }

    /// Taps "Withdraw" in the Money header.
    func tapWithdraw(from testCase: BaseUITestCase) {
        testCase.waitAndTap(withdrawButton)
    }

    /// Opens the currencies screen from "N currencies", the screen the
    /// currency tiles sit on.
    func openCurrencies(from testCase: BaseUITestCase) {
        testCase.waitAndTap(currenciesButton)
        XCTAssertTrue(
            app.navigationBars["Currencies"].waitForExistence(timeout: 10),
            "Expected the Currencies screen after tapping N currencies"
        )
    }

    /// Opens the currencies screen, then scrolls the "Currency Leaderboard"
    /// tile below its deck into view and taps it.
    func tapDiscoverCurrenciesTile(from testCase: BaseUITestCase) {
        openCurrencies(from: testCase)
        testCase.scrollUpToAndTap(discoverCurrenciesTile, in: scrollView)
    }

    /// Opens the currencies screen, then scrolls the "Create Your Own Currency"
    /// tile below its deck into view and taps it.
    func tapCreateCurrencyTile(from testCase: BaseUITestCase) {
        openCurrencies(from: testCase)
        testCase.scrollUpToAndTap(createCurrencyTile, in: scrollView)
    }

    /// Asserts the Currencies screen is showing, which is where a flow launched from
    /// a currency card returns once it pops back to its root.
    func assertCurrenciesScreenReached(_ message: String = "Expected the Currencies screen", timeout: TimeInterval = 30) {
        XCTAssertTrue(app.navigationBars["Currencies"].waitForExistence(timeout: timeout), message)
    }

    /// Opens the currencies screen when it isn't showing. The cards live there, not on
    /// Money, and "N currencies" only appears once the account holds more than one.
    private func showCurrenciesDeck() {
        if app.navigationBars["Currencies"].exists { return }
        XCTAssertTrue(
            currenciesButton.waitForExistence(timeout: 30),
            "Expected \"N currencies\" on Money; the account must hold more than one currency"
        )
        currenciesButton.tap()
        XCTAssertTrue(
            app.navigationBars["Currencies"].waitForExistence(timeout: 10),
            "Expected the Currencies screen after tapping N currencies"
        )
    }

    /// Opens the first non-USDF currency's info page.
    func selectFirstCurrency() {
        showCurrenciesDeck()
        XCTAssertTrue(
            firstCurrencyRow.waitForExistence(timeout: 30),
            "Expected at least one currency in the Wallet"
        )
        tapVisibleStrip(of: firstCurrencyRow)
    }

    /// Opens the USDF (Dollars) info page — the source for a convert that buys
    /// more of a currency the account already holds.
    ///
    /// Dollars needs the strip tap as much as a token does: it sorts by value
    /// like every other card, so anything worth less is drawn on top of it and
    /// a centre tap opens that card instead.
    func selectUsdfCurrency() {
        showCurrenciesDeck()
        XCTAssertTrue(
            usdfRow.waitForExistence(timeout: 30),
            "Expected the USDF card in the Wallet"
        )
        tapVisibleStrip(of: usdfRow)
    }

    /// Taps the middle of a card's uncovered top strip.
    ///
    /// `TokenCardStack` lays the cards coincident and offsets each one
    /// `fannedReveal` (64pt) below the card behind it, so all a card leaves
    /// uncovered is that top sliver — the frame centre `XCUIElement.tap()` aims
    /// at belongs to the card in front, which is the one the tap then opens. A
    /// covered card still reports `isHittable == true`, so there is nothing to
    /// assert here; the guard is `assertHeldTokenReached()` at the destination.
    ///
    /// The offset is in points from the top edge rather than a fraction of the
    /// frame, because the Dollars card's watermark overflows its bounds and
    /// inflates its accessibility frame — the same fraction lands lower there
    /// than on a plain card.
    private func tapVisibleStrip(of card: XCUIElement) {
        card.coordinate(withNormalizedOffset: CGVector(dx: 0.5, dy: 0))
            .withOffset(CGVector(dx: 0, dy: Self.visibleStripInset))
            .tap()
    }
}
