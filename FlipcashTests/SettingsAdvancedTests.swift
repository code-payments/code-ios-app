//
//  SettingsAdvancedTests.swift
//  FlipcashTests
//

import Testing
import FlipcashUI
@testable import Flipcash

@MainActor
@Suite("Settings Advanced page")
struct SettingsAdvancedTests {

    @Test("A locked release build for a non-staff account has no Developer section")
    func developer_lockedRelease_isEmpty() {
        #expect(SettingsAdvancedDeveloperRow.visible(accessGranted: false, hasStaffFlags: false, isDebugBuild: false).isEmpty)
    }

    @Test("Staff without the unlock reach Developer Flags only")
    func developer_staffLocked_showsFlagsOnly() {
        #expect(SettingsAdvancedDeveloperRow.visible(accessGranted: false, hasStaffFlags: true, isDebugBuild: false) == [.developerFlags])
    }

    @Test("A locked debug build reaches Developer Flags only")
    func developer_debugLocked_showsFlagsOnly() {
        #expect(SettingsAdvancedDeveloperRow.visible(accessGranted: false, hasStaffFlags: false, isDebugBuild: true) == [.developerFlags])
    }

    @Test("Unlocked, the Developer section lists Flags, Contracts, Unlink Email and Unlink Phone")
    func developer_unlocked_showsAll() {
        #expect(
            SettingsAdvancedDeveloperRow.visible(accessGranted: true, hasStaffFlags: false, isDebugBuild: false)
                == [.developerFlags, .contracts, .unlinkEmail, .unlinkPhone]
        )
    }

    @Test("Unlink Email keeps the shipped wording")
    func unlinkEmailTray_shippedCopy() {
        let item = SettingsConfirmationTray.unlinkEmail {}
        #expect(item.title == "Unlink Email?")
        #expect(item.subtitle == "This will unlink the email from your account.")
        #expect(item.actions.map(\.title) == ["Unlink Email", "Cancel"])
        #expect(item.actions.first?.kind == .destructive)
    }

    @Test("Unlink Phone keeps the shipped wording")
    func unlinkPhoneTray_shippedCopy() {
        let item = SettingsConfirmationTray.unlinkPhone {}
        #expect(item.title == "Unlink Phone?")
        #expect(item.subtitle == "This will unlink the phone from your account.")
        #expect(item.actions.map(\.title) == ["Unlink Phone", "Cancel"])
        #expect(item.actions.first?.kind == .destructive)
    }
}
