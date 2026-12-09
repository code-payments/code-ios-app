//
//  AccessKeyBackupPolicyTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
@testable import Flipcash

/// Spec A1 (flag and migration) and A2 (presentation point).
@Suite("Access Key backup policy")
struct AccessKeyBackupPolicyTests {

    private typealias Policy = AccessKeyBackupPolicy
    private typealias Surface = AccessKeyBackupPolicy.Surface

    private static let groupsRoot = Surface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false, isSettling: false)
    private static let chatOpen = Surface(isGroupsRootIdle: false, hasOpenPresentation: false, hasOpenDialog: false, isSettling: false)
    private static let settling = Surface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false, isSettling: true)
    private static let sheetOpen = Surface(isGroupsRootIdle: false, hasOpenPresentation: true, hasOpenDialog: false, isSettling: false)

    // MARK: - A1 -

    @Test("A1 row 17a: an account that started in Group Money with nothing stored owes a backup after upgrade")
    func migration_groupMoneyUnbackedAccount_becomesRequired() {
        #expect(Policy.migrated(nil, startedInGroupMoney: true) == .required)
    }

    @Test("A1 row 17: an account made before Group Money with nothing stored is left alone")
    func migration_preGroupMoneyAccount_staysNil() {
        #expect(Policy.migrated(nil, startedInGroupMoney: false) == nil)
    }

    @Test("A1: migration never rewrites a stored record", arguments: [
        AccessKeyBackupRecord.required, .backedUp,
    ])
    func migration_storedRecord_isKept(_ stored: AccessKeyBackupRecord) {
        #expect(Policy.migrated(stored, startedInGroupMoney: true) == stored)
        #expect(Policy.migrated(stored, startedInGroupMoney: false) == stored)
    }

    @Test("A1: only an unbacked record needs a backup")
    func needsBackup() {
        #expect(AccessKeyBackupRecord.required.needsBackup)
        #expect(!AccessKeyBackupRecord.backedUp.needsBackup)
    }

    @Test("A1: the method values match the analytics catalogue")
    func methodRawValues() {
        #expect(AccessKeyBackupMethod.photos.rawValue == "photos")
        #expect(AccessKeyBackupMethod.screenshot.rawValue == "screenshot")
        #expect(AccessKeyBackupMethod.screenshotConfirmed.rawValue == "screenshot_confirmed")
        #expect(AccessKeyBackupMethod.settings.rawValue == "settings")
    }

    @Test("A1: a record an earlier build stored as requiredFunded reads as required")
    func record_legacyRequiredFunded_readsAsRequired() throws {
        let decoded = try JSONDecoder().decode([String: AccessKeyBackupRecord].self, from: Data(#"{"a":"requiredFunded","b":"required","c":"backedUp"}"#.utf8))
        #expect(decoded == ["a": .required, "b": .required, "c": .backedUp])
    }

    @Test("A1: an unknown stored record fails to decode")
    func record_unknown_throws() {
        #expect(throws: DecodingError.self) {
            try JSONDecoder().decode([String: AccessKeyBackupRecord].self, from: Data(#"{"a":"other"}"#.utf8))
        }
    }

    // MARK: - A2 presentation point -

    @Test("A2 row 1: presents on the idle Groups root")
    func presentation_groupsRoot() {
        #expect(Policy.isAtPresentationPoint(isForegroundArmed: false, surface: Self.groupsRoot))
    }

    @Test("A2 row 2: waits while a chat is open, unless a foreground armed it")
    func presentation_chatOpen() {
        #expect(!Policy.isAtPresentationPoint(isForegroundArmed: false, surface: Self.chatOpen))
        #expect(Policy.isAtPresentationPoint(isForegroundArmed: true, surface: Self.chatOpen))
    }

    @Test("A2: never presents over a settling payment or a processing screen")
    func presentation_settling() {
        #expect(!Policy.isAtPresentationPoint(isForegroundArmed: false, surface: Self.settling))
        #expect(!Policy.isAtPresentationPoint(isForegroundArmed: true, surface: Self.settling))
    }

    @Test("A2: waits for an open sheet to close")
    func presentation_sheetOpen() {
        #expect(!Policy.isAtPresentationPoint(isForegroundArmed: true, surface: Self.sheetOpen))
    }

    @Test("A2: a dialog holds the in-use prompt on the Groups root but not a foreground's")
    func presentation_dialogOpen() {
        let rootWithDialog = Surface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: true, isSettling: false)
        let chatWithDialog = Surface(isGroupsRootIdle: false, hasOpenPresentation: false, hasOpenDialog: true, isSettling: false)

        #expect(!Policy.isAtPresentationPoint(isForegroundArmed: false, surface: rootWithDialog))
        #expect(Policy.isAtPresentationPoint(isForegroundArmed: true, surface: rootWithDialog))
        #expect(Policy.isAtPresentationPoint(isForegroundArmed: true, surface: chatWithDialog))
    }

    @Test("A2: nothing presents before the shell first reports its surface")
    func presentation_unknownSurface() {
        #expect(!Policy.isAtPresentationPoint(isForegroundArmed: true, surface: .unknown))
    }
}
