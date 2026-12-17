//
//  SupportContactTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import UIKit
import FlipcashUI
@testable import Flipcash

@MainActor
@Suite("Contact Support")
struct SupportContactTests {

    @Test("support-mail: the draft is addressed to support with no subject, body or attachment")
    func supportMail_draftIsBareMailto() {
        #expect(SupportContact.draftURL.absoluteString == "mailto:support@flipcash.com")
        let components = URLComponents(url: SupportContact.draftURL, resolvingAgainstBaseURL: false)
        #expect(components?.path == "support@flipcash.com")
        #expect(components?.queryItems == nil)
    }

    @Test("support-mail: when a mail app takes the draft, only the draft opens and no fallback shows")
    func supportMail_accepted_noFallback() {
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

    @Test("support-fallback: when nothing takes the draft, the fallback shows")
    func supportFallback_rejected_fallsBack() {
        var fellBack = false
        SupportContact.start(
            open: { _, completion in completion(false) },
            onFallback: { fellBack = true }
        )
        #expect(fellBack == true)
    }

    @Test("support-fallback: the tray shows the address with Copy and Cancel")
    func supportFallback_trayShowsAddressAndCopy() {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        let item = SupportContact.fallbackTray(pasteboard: pasteboard) {}
        #expect(item.title == ProfileSettingsCopy.Tray.contactSupportTitle)
        #expect(item.subtitle == "support@flipcash.com")
        #expect(item.actions.map(\.title) == [ProfileSettingsCopy.Settings.copy, "Cancel"])
    }

    @Test("support-fallback: Copy puts the address on the clipboard and reports it was copied")
    func supportFallback_copyPutsAddressOnClipboard() throws {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        var copiedCount = 0
        let item = SupportContact.fallbackTray(pasteboard: pasteboard) { copiedCount += 1 }

        let copy = try #require(item.actions.first)
        copy.perform(isChecked: false)

        #expect(pasteboard.string == "support@flipcash.com")
        #expect(copiedCount == 1)
    }

    @Test("support-fallback: Cancel leaves the clipboard alone")
    func supportFallback_cancelDoesNotCopy() throws {
        let pasteboard = UIPasteboard.withUniqueName()
        defer { UIPasteboard.remove(withName: pasteboard.name) }
        var copiedCount = 0
        let item = SupportContact.fallbackTray(pasteboard: pasteboard) { copiedCount += 1 }

        let cancel = try #require(item.actions.last)
        cancel.perform(isChecked: false)

        #expect(pasteboard.string == nil)
        #expect(copiedCount == 0)
    }
}
