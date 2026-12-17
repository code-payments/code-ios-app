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

    @Test("Locked, the Developer section is empty")
    func developer_locked_isEmpty() {
        #expect(SettingsAdvancedDeveloperRow.visible(accessGranted: false).isEmpty)
    }

    @Test("A staff account without the unlock has no Developer section, though staff flags exist")
    func developer_staffLocked_isEmpty() {
        #expect(!BetaFlags.developerOptions(isStaff: true, accessGranted: false).isEmpty)
        #expect(SettingsAdvancedDeveloperRow.visible(accessGranted: false).isEmpty)
    }

    #if DEBUG
    @Test("A locked debug build has no Developer section")
    func developer_debugLocked_isEmpty() {
        #expect(SettingsAdvancedDeveloperRow.visible(accessGranted: false).isEmpty)
    }
    #endif

    @Test("Unlocked, the Developer section lists Flags, Contracts, Unlink Email and Unlink Phone")
    func developer_unlocked_showsAll() {
        #expect(
            SettingsAdvancedDeveloperRow.visible(accessGranted: true)
                == [.developerFlags, .contracts, .unlinkEmail, .unlinkPhone]
        )
    }

    @Test("Unlock shows every Developer row and relock takes each away again")
    func developer_unlockThenRelock() {
        let states = [false, true, false].map { SettingsAdvancedDeveloperRow.visible(accessGranted: $0) }
        #expect(states == [[], SettingsAdvancedDeveloperRow.allCases, []])
        for row in SettingsAdvancedDeveloperRow.allCases {
            #expect(!states[2].contains(row), "\(row) stays tappable after relock")
        }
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
