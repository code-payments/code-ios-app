//
//  SettingsPrivacyTests.swift
//  FlipcashTests
//

import Testing
@testable import Flipcash

@MainActor
@Suite("Settings Privacy page")
struct SettingsPrivacyTests {

    @Test("With link confirmation off, Trusted Websites is hidden")
    func visible_confirmationOff_hidesTrustedWebsites() {
        #expect(SettingsPrivacyRow.visible(linkConfirmationEnabled: false) == [.blockedPeople])
    }

    @Test("With link confirmation on, Trusted Websites follows Blocked People")
    func visible_confirmationOn_showsBoth() {
        #expect(SettingsPrivacyRow.visible(linkConfirmationEnabled: true) == [.blockedPeople, .trustedWebsites])
    }

    @Test("A count that hasn't loaded shows no number")
    func countText_loading_isNil() {
        #expect(SettingsPrivacyRow.countText(nil) == nil)
    }

    @Test("An empty list shows 0")
    func countText_zero_showsZero() {
        #expect(SettingsPrivacyRow.countText(0) == "0")
    }

    @Test("A loaded list shows its size")
    func countText_n_showsNumber() {
        #expect(SettingsPrivacyRow.countText(3) == "3")
    }
}
