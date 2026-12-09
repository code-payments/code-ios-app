//
//  SettingsSection.swift
//  Flipcash
//

import Foundation

/// A section of the Settings list.
enum SettingsSection: Hashable {
    case security
    case privacy
    case currencies
    case advanced
    case account

    /// The sections Settings lists, top to bottom. Currencies, which carries the
    /// ``CurrencyShortcut`` rows, is listed only when `showsCurrencies` is true.
    static func visible(showsCurrencies: Bool) -> [SettingsSection] {
        showsCurrencies
            ? [.security, .privacy, .currencies, .advanced, .account]
            : [.security, .privacy, .advanced, .account]
    }
}
