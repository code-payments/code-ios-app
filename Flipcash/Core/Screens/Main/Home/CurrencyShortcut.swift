//
//  CurrencyShortcut.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI

/// A screen the Currencies page opens from a tile, and Settings from a row while
/// ``BetaFlags/Option/currencySettingsRows`` is on, in the order both list them.
enum CurrencyShortcut: CaseIterable {
    case createCurrency
    case leaderboard

    /// The tile's and the row's label.
    var title: String {
        switch self {
        case .createCurrency: "Create Your Own Currency"
        case .leaderboard:    "Currency Leaderboard"
        }
    }

    /// The tile's and the row's glyph.
    var icon: Icon {
        switch self {
        case .createCurrency: .coinsAdd
        case .leaderboard:    .globe
        }
    }

    /// The identifier UI tests find the Currencies page's tile by.
    var tileAccessibilityIdentifier: String {
        switch self {
        case .createCurrency: "wallet-tile-create-currency"
        case .leaderboard:    "wallet-tile-discover-currencies"
        }
    }

    /// The identifier UI tests find the Settings row by.
    var settingsRowAccessibilityIdentifier: String {
        switch self {
        case .createCurrency: "settings-create-currency-row"
        case .leaderboard:    "settings-currency-leaderboard-row"
        }
    }

    /// Opens the shortcut's screen on the visible stack, the one the tile or row is on.
    func open(using router: AppRouter) {
        switch self {
        case .createCurrency: router.push(.currencyCreationSummary)
        case .leaderboard:    router.push(.discoverCurrencies)
        }
    }
}
