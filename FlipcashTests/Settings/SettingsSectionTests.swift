//
//  SettingsSectionTests.swift
//  FlipcashTests
//

import SwiftUI
import Testing
@testable import Flipcash

@MainActor
@Suite("Settings sections")
struct SettingsSectionTests {

    @Test("Without the Currencies in Settings flag, Settings has no Currencies section")
    func visible_flagOff_leavesOutCurrencies() {
        #expect(SettingsSection.visible(showsCurrencies: false) == [.security, .privacy, .advanced, .account])
    }

    @Test("With the Currencies in Settings flag, Currencies sits between Privacy and Advanced")
    func visible_flagOn_placesCurrenciesBetweenPrivacyAndAdvanced() {
        #expect(SettingsSection.visible(showsCurrencies: true) == [.security, .privacy, .currencies, .advanced, .account])
    }

    @Test("Currencies in Settings is a developer flag that starts off")
    func currencySettingsRowsFlag_isDeveloperAndOffByDefault() {
        #expect(BetaFlags.Option.currencySettingsRows.availability == .developer)
        #expect(!BetaFlags.Option.currencySettingsRows.isOnByDefault)
    }

    @Test("Create Your Own Currency comes before Currency Leaderboard")
    func shortcuts_titlesInOrder() {
        #expect(CurrencyShortcut.allCases.map(\.title) == ["Create Your Own Currency", "Currency Leaderboard"])
    }

    @Test("The tile identifiers stay the ones the UI tests look for")
    func shortcuts_tileIdentifiersAreStable() {
        #expect(CurrencyShortcut.allCases.map(\.tileAccessibilityIdentifier) == [
            "wallet-tile-create-currency",
            "wallet-tile-discover-currencies",
        ])
    }

    @Test("The Settings row identifiers stay the ones the UI tests look for")
    func shortcuts_settingsRowIdentifiersAreStable() {
        #expect(CurrencyShortcut.allCases.map(\.settingsRowAccessibilityIdentifier) == [
            "settings-create-currency-row",
            "settings-currency-leaderboard-row",
        ])
    }

    @Test("Each shortcut pushes its screen onto the stack it is opened from")
    func shortcuts_pushTheirScreenOntoTheActiveStack() {
        let cases: [(CurrencyShortcut, AppRouter.Destination)] = [
            (.createCurrency, .currencyCreationSummary),
            (.leaderboard, .discoverCurrencies),
        ]
        for (shortcut, destination) in cases {
            let router = AppRouter()
            router.activeTabStack = .you
            router.push(.settings)

            shortcut.open(using: router)

            var expected = NavigationPath()
            expected.append(AppRouter.Destination.settings)
            expected.append(destination)
            #expect(router[.you] == expected, "\(shortcut)")
            #expect(router[.balance].isEmpty, "\(shortcut) must not reach the Wallet stack")
        }
    }
}
