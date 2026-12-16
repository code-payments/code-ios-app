//
//  SettingsHelpTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashUI
@testable import Flipcash

@MainActor
@Suite("Settings Help page")
struct SettingsHelpTests {

    @Test("Help lists support rows first, then the legal pages")
    func groups_order() {
        #expect(SettingsHelpRow.support == [.contactSupport, .shareAppLogs])
        #expect(SettingsHelpRow.legal == [.termsOfService, .privacyPolicy])
    }

    @Test("Legal rows open the same pages as the intro screen, support rows open none")
    func legalURL_matchesIntro() {
        #expect(SettingsHelpRow.termsOfService.legalURL == URL.termsOfService)
        #expect(SettingsHelpRow.privacyPolicy.legalURL == URL.privacyPolicy)
        #expect(SettingsHelpRow.contactSupport.legalURL == nil)
        #expect(SettingsHelpRow.shareAppLogs.legalURL == nil)
    }

    @Test("Row titles come from the shared settings copy")
    func titles() {
        #expect(SettingsHelpRow.contactSupport.title == ProfileSettingsCopy.Settings.contactSupport)
        #expect(SettingsHelpRow.shareAppLogs.title == ProfileSettingsCopy.Settings.shareAppLogs)
        #expect(SettingsHelpRow.termsOfService.title == ProfileSettingsCopy.Settings.termsOfService)
        #expect(SettingsHelpRow.privacyPolicy.title == ProfileSettingsCopy.Settings.privacyPolicy)
    }
}
