//
//  AccessKeyBackupRecordWriteTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// How a backup record write merges into the records every account on the device shares.
@Suite("Access Key backup record write")
@MainActor
struct AccessKeyBackupRecordWriteTests {

    private struct ReadFailure: Error {}

    private let accountA = PublicKey.mock
    private let accountB = PublicKey.jeffy

    @Test("A failed Keychain read writes nothing, so the other accounts' records survive and the write is retried")
    func failedRead_writesNothing() {
        var stored: [String: AccessKeyBackupRecord] = [accountB.base58: .requiredFunded]

        let saved = AccountManager.setAccessKeyBackupRecord(
            .required,
            for: accountA,
            read: { throw ReadFailure() },
            write: { stored = $0; return true }
        )

        #expect(saved == false)
        #expect(stored[accountB.base58] == .requiredFunded)
        #expect(stored[accountA.base58] == nil)
    }

    @Test("A write after a successful read keeps the other accounts' records")
    func successfulRead_mergesRecords() {
        var stored: [String: AccessKeyBackupRecord] = [accountB.base58: .requiredFunded]

        let saved = AccountManager.setAccessKeyBackupRecord(
            .required,
            for: accountA,
            read: { stored },
            write: { stored = $0; return true }
        )

        #expect(saved)
        #expect(stored == [accountA.base58: .required, accountB.base58: .requiredFunded])
    }

    @Test("No records yet reads as empty, and the write goes ahead")
    func noRecords_writes() {
        var stored: [String: AccessKeyBackupRecord]?

        let saved = AccountManager.setAccessKeyBackupRecord(
            .required,
            for: accountA,
            read: { stored },
            write: { stored = $0; return true }
        )

        #expect(saved)
        #expect(stored == [accountA.base58: .required])
    }
}
