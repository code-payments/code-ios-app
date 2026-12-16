//
//  SupportContactTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashUI
@testable import Flipcash

@MainActor
@Suite("Contact Support")
struct SupportContactTests {

    @Test("The draft is addressed to support with no subject, body or attachment")
    func draftURL_isBareMailto() {
        #expect(SupportContact.draftURL.absoluteString == "mailto:support@flipcash.com")
        #expect(URLComponents(url: SupportContact.draftURL, resolvingAgainstBaseURL: false)?.queryItems == nil)
    }

    @Test("When the mail app takes the draft, no fallback shows")
    func start_accepted_noFallback() {
        var opened: [URL] = []
        var fellBack = false
        SupportContact.start(
            open: { url, completion in
                opened.append(url)
                completion(true)
            },
            onFallback: { fellBack = true }
        )
        #expect(opened == [SupportContact.draftURL])
        #expect(fellBack == false)
    }

    @Test("When nothing takes the draft, the fallback shows")
    func start_rejected_fallsBack() {
        var fellBack = false
        SupportContact.start(
            open: { _, completion in completion(false) },
            onFallback: { fellBack = true }
        )
        #expect(fellBack == true)
    }

    @Test("The fallback tray shows the address and Copy hands it over")
    func fallbackTray_copiesAddress() throws {
        var copied: [String] = []
        let item = SupportContact.fallbackTray { copied.append($0) }
        #expect(item.title == ProfileSettingsCopy.Tray.contactSupportTitle)
        #expect(item.subtitle == "support@flipcash.com")
        let copy = try #require(item.actions.first)
        #expect(copy.title == ProfileSettingsCopy.Settings.copy)
        copy.perform(isChecked: false)
        #expect(copied == ["support@flipcash.com"])
    }
}
