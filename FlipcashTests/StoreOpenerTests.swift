//
//  StoreOpenerTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import SQLite
@testable import FlipcashCore
import FlipcashStore

@Suite("Store opener")
struct StoreOpenerTests: StoreTesting {

    // MARK: - Legacy version file -

    enum VersionFile: CaseIterable, CustomTestStringConvertible {
        case says71, missing, unreadable, garbage, says69

        var testDescription: String {
            switch self {
            case .says71: "says 71"
            case .missing: "missing"
            case .unreadable: "can't be read"
            case .garbage: "garbage"
            case .says69: "says 69"
            }
        }
    }

    @Test("the version file never decides: a v71 store is adopted with its rows whatever it holds", arguments: VersionFile.allCases)
    func versionFileIsNotAnInput(versionFile: VersionFile) throws {
        let harness = try Harness()
        defer { harness.remove() }
        try harness.copyFixture()

        switch versionFile {
        case .says71: try "71".write(to: harness.files.version, atomically: true, encoding: .utf8)
        case .missing, .unreadable: break
        case .garbage: try "not a number".write(to: harness.files.version, atomically: true, encoding: .utf8)
        case .says69: try "69".write(to: harness.files.version, atomically: true, encoding: .utf8)
        }

        let opener = versionFile == .unreadable
            ? harness.opener(readVersionFile: { _ in throw CocoaError(.fileReadNoPermission) })
            : harness.opener()
        let opened = opener.open(owner: harness.owner, files: harness.files, writeGuard: .none)

        #expect(opened.fallback == nil)
        #expect(opened.rebuilt == cacheUnits)
        #expect(harness.reports.storeErrors.isEmpty)
        try expectFixtureDurableRows(in: opened.database)
        try expectFixtureTypedReads(in: opened.database)
        // `chat` ships past its baseline, so the opener removes the file older builds read.
        #expect(!FileManager.default.fileExists(atPath: harness.files.version.path))
    }

    @Test("a durable table altered before store_version rebuilds only its unit, reported once")
    func unrecognizedUnitIsReportedOnce() throws {
        let harness = try Harness()
        defer { harness.remove() }
        try harness.copyFixture()
        try Connection(harness.files.database.path).run("ALTER TABLE contact_sync_state ADD COLUMN extra INTEGER")

        let opened = harness.opener().open(owner: harness.owner, files: harness.files, writeGuard: .none)

        #expect(opened.fallback == nil)
        #expect(opened.rebuilt == cacheUnits.union([.contacts]))
        #expect(harness.reports.storeErrors == [.unrecognizedShape(.contacts)])
        #expect(try rowCount("contact_sync_state", in: opened.database.reader) == 0)
        #expect(try rowCount("conversation_message", in: opened.database.reader) == StoreFixtureV71.durableRowCounts["conversation_message"])

        let reopened = harness.opener().open(owner: harness.owner, files: harness.files, writeGuard: .none)
        #expect(reopened.rebuilt.isEmpty)
        #expect(harness.reports.storeErrors == [.unrecognizedShape(.contacts)])
    }

    @Test("the version file says 71 while every unit is at version 1, and is gone once one passes it")
    func versionFileFollowsTheUnits() throws {
        let harness = try Harness()
        defer { harness.remove() }
        try harness.copyFixture()

        _ = harness.opener(schema: baselineRegistry).open(owner: harness.owner, files: harness.files, writeGuard: .none)
        #expect(try harness.versionFileContents() == "71")

        let bumped = registry(chat: [
            StoreSchema.Step(shippedChat + 1, kind: .schema, compatible: 1) { db in
                try db.run("ALTER TABLE conversation_message ADD COLUMN testFlag INTEGER NOT NULL DEFAULT 0")
            },
        ])
        let opened = harness.opener(schema: bumped).open(owner: harness.owner, files: harness.files, writeGuard: .none)

        #expect(opened.fallback == nil)
        #expect(!FileManager.default.fileExists(atPath: harness.files.version.path))
    }

    // MARK: - Held lock -

    @Test("a held lock is retried and the store opens once it's released")
    func heldLockIsRetried() throws {
        let harness = try Harness()
        defer { harness.remove() }
        try harness.copyFixture()
        // Released from another thread while the open waits on it; nothing else touches the connection.
        nonisolated(unsafe) let holder = try harness.holdWriteLock()
        DispatchQueue.global().asyncAfter(deadline: .now() + 2.5) {
            _ = try? holder.run("COMMIT")
        }

        let opened = harness.opener(lockRetries: 1).open(owner: harness.owner, files: harness.files, writeGuard: .none)

        #expect(opened.fallback == nil)
        try expectFixtureDurableRows(in: opened.database)
    }

    @Test("a lock held past every retry opens a scratch store and counts against no unit")
    func lockHeldPastRetriesFallsBack() throws {
        let harness = try Harness()
        defer { harness.remove() }
        try harness.copyFixture()
        let holder = try harness.holdWriteLock()
        defer { _ = try? holder.run("COMMIT") }

        let opener = harness.opener(lockRetries: 0)
        let opened = opener.open(owner: harness.owner, files: harness.files, writeGuard: .none)

        #expect(opened.fallback == .scratch)
        #expect(StoreUnit.allCases.allSatisfy { opener.failedLaunches(of: $0, owner: harness.owner) == 0 })
        #expect(try !tables(in: holder).contains("store_version"))
    }

    // MARK: - Failing unit -

    @Test(
        "a unit that fails three launches in a row is rebuilt alone on the third",
        arguments: [StoreOpenerTests.stepFailingOnRows, StoreOpenerTests.stepFailingEverywhere]
    )
    func repeatedUnitFailureRebuildsTheUnit(step: StoreSchema.Step) throws {
        let harness = try Harness()
        defer { harness.remove() }
        try harness.copyFixture()
        let opener = harness.opener(schema: registry(chat: [step], createChat: createShippedChat))

        for launch in 1..<StoreOpener.failuresBeforeRebuild {
            let opened = opener.open(owner: harness.owner, files: harness.files, writeGuard: .none)

            #expect(opened.fallback == .scratch)
            #expect(opener.failedLaunches(of: .chat, owner: harness.owner) == launch)
            let untouched = try openRaw(harness.files.database)
            #expect(try !tables(in: untouched).contains("store_version"))
            #expect(try rowCount("conversation_message", in: untouched) == StoreFixtureV71.durableRowCounts["conversation_message"])
        }

        let opened = opener.open(owner: harness.owner, files: harness.files, writeGuard: .none)

        #expect(opened.fallback == nil)
        #expect(opened.rebuilt.contains(.chat))
        #expect(harness.reports.storeErrors == [.rebuiltAfterRepeatedFailures(.chat)])
        #expect(opener.failedLaunches(of: .chat, owner: harness.owner) == 0)
        let reader = try opened.database.reader
        #expect(try rowCount("conversation_message", in: reader) == 0)
        #expect(try rowCount("contact_sync_state", in: reader) == StoreFixtureV71.durableRowCounts["contact_sync_state"])
        #expect(try rowCount("groupKeyEnvelope", in: reader) == StoreFixtureV71.durableRowCounts["groupKeyEnvelope"])
    }

    @Test("a successful open clears the failed-launch count")
    func successClearsTheCount() throws {
        let harness = try Harness()
        defer { harness.remove() }
        try harness.copyFixture()

        let failing = harness.opener(schema: registry(chat: [Self.stepFailingOnRows]))
        _ = failing.open(owner: harness.owner, files: harness.files, writeGuard: .none)
        #expect(failing.failedLaunches(of: .chat, owner: harness.owner) == 1)

        let opened = harness.opener().open(owner: harness.owner, files: harness.files, writeGuard: .none)

        #expect(opened.fallback == nil)
        #expect(failing.failedLaunches(of: .chat, owner: harness.owner) == 0)
        try expectFixtureDurableRows(in: opened.database)
    }

    // MARK: - Refused guard -

    @Test("a refused write guard opens a scratch store, counts against no unit, and the next launch deletes it")
    func refusedGuardFallsBackWithoutCounting() throws {
        let harness = try Harness()
        defer { harness.remove() }
        try harness.copyFixture()
        let opener = harness.opener()

        let refused = opener.open(owner: harness.owner, files: harness.files, writeGuard: RefusingWriteGuard())

        #expect(refused.fallback == .scratch)
        #expect(StoreUnit.allCases.allSatisfy { opener.failedLaunches(of: $0, owner: harness.owner) == 0 })
        #expect(try !tables(in: Connection(harness.files.database.path)).contains("store_version"))
        try expectWritesAreReadable(in: refused.database)
        #expect(try harness.scratchFileExists())

        let opened = opener.open(owner: harness.owner, files: harness.files, writeGuard: .none)

        #expect(opened.fallback == nil)
        #expect(try !harness.scratchFileExists())
        try expectFixtureDurableRows(in: opened.database)
    }

    @Test("a store with every unit current opens for real under a guard that refuses writes")
    func refusedGuardOnCurrentStoreOpensRealStore() throws {
        let harness = try Harness()
        defer { harness.remove() }
        try harness.copyFixture()
        let opener = harness.opener()
        _ = opener.open(owner: harness.owner, files: harness.files, writeGuard: .none)

        let opened = opener.open(owner: harness.owner, files: harness.files, writeGuard: RefusingWriteGuard())

        #expect(opened.fallback == nil)
        #expect(opened.rebuilt.isEmpty)
        #expect(!opened.database.bootstrap.tookWriteLock)
        #expect(harness.reports.entries.isEmpty)
        try expectFixtureDurableRows(in: opened.database)
    }

    // MARK: - Unreadable file -

    @Test("a file that isn't a database is deleted and rebuilt, and reported")
    func unreadableFileIsRebuilt() throws {
        let harness = try Harness()
        defer { harness.remove() }
        try Data(repeating: 0x41, count: 8192).write(to: harness.files.database)

        let opened = harness.opener().open(owner: harness.owner, files: harness.files, writeGuard: .none)

        #expect(opened.fallback == nil)
        #expect(opened.rebuilt == Set(StoreUnit.allCases))
        #expect(harness.reports.entries.contains { $0.reason == "Store file unreadable, rebuilding it" })
        #expect(try recordedVersion(of: .chat, in: opened.database.reader) == shippedChat)
    }

    // MARK: - In memory -

    @Test("when no scratch file can be opened, the launch runs on an in-memory store that reads its own writes")
    func inMemoryLastResort() throws {
        let harness = try Harness()
        defer { harness.remove() }
        let blocker = harness.directory.appendingPathComponent("blocker")
        try Data().write(to: blocker)
        let opener = harness.opener(scratchDirectory: blocker.appendingPathComponent("scratch", isDirectory: true))

        let opened = opener.open(owner: harness.owner, files: harness.files, writeGuard: RefusingWriteGuard())

        #expect(opened.fallback == .memory)
        try expectWritesAreReadable(in: opened.database)
    }

    @Test("an in-memory store shares one database between reads and writes")
    func inMemoryStoreReadsItsWrites() throws {
        let database = try Database(inMemory: .current)

        try expectWritesAreReadable(in: database)
        #expect(try recordedVersion(of: .chat, in: database.reader) == shippedChat)
    }

    // MARK: - Helpers -

    /// Succeeds on an empty `conversation_message` and fails on the fixture's, whose group has several messages.
    private static let stepFailingOnRows = StoreSchema.Step(StoreSchema.current.version(of: .chat) + 1, kind: .schema, compatible: 1) { db in
        try db.run("CREATE UNIQUE INDEX conversation_message_one_per_conversation ON conversation_message (conversationId)")
    }

    /// Fails on any store, as a step using SQL this device's SQLite doesn't support would.
    private static let stepFailingEverywhere = StoreSchema.Step(StoreSchema.current.version(of: .chat) + 1, kind: .schema, compatible: 1) { db in
        try db.run("ALTER TABLE no_such_table ADD COLUMN probe INTEGER")
    }

    private func expectWritesAreReadable(in database: Database, sourceLocation: SourceLocation = #_sourceLocation) throws {
        try database.write { writer in
            try writer.run("CREATE TABLE probe (value INTEGER NOT NULL)")
            try writer.run("INSERT INTO probe VALUES (7)")
        }
        #expect(try database.reader.scalar("SELECT value FROM probe") as? Int64 == 7, sourceLocation: sourceLocation)
    }
}

// MARK: - Harness -

private struct RefusingWriteGuard: StoreWriteGuard {
    func begin() throws { throw StoreWriteRefused() }
    func end() {}
}

private final class ReportLog {
    var entries: [(error: any Error, reason: String)] = []

    var storeErrors: [StoreError] {
        entries.compactMap { $0.error as? StoreError }
    }
}

/// One owner's store, scratch directory and failure counter, all in a fresh temporary directory.
private struct Harness {
    let directory: URL
    let owner = KeyPair.generate()!.publicKey
    let files: StoreLocation.Files
    let scratchDirectory: URL
    let reports = ReportLog()

    private let suiteName = "store-opener-\(UUID().uuidString)"
    private let defaults: UserDefaults

    init() throws {
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("store-opener-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        files = StoreLocation(directory: directory, legacyDirectory: directory, isShared: false).files(owner: owner)
        scratchDirectory = directory.appendingPathComponent("scratch", isDirectory: true)
        defaults = UserDefaults(suiteName: suiteName)!
    }

    func opener(
        schema: StoreSchema = .current,
        lockRetries: Int = 3,
        scratchDirectory: URL? = nil,
        readVersionFile: @escaping (URL) throws -> String = { try String(contentsOf: $0, encoding: .utf8) }
    ) -> StoreOpener {
        StoreOpener(
            schema: schema,
            defaults: defaults,
            scratchDirectory: scratchDirectory ?? self.scratchDirectory,
            lockRetries: lockRetries,
            readVersionFile: readVersionFile,
            report: { [reports] error, reason, _ in reports.entries.append((error, reason)) }
        )
    }

    func copyFixture() throws {
        let fixture = try StoreFixtureCopy()
        defer { fixture.remove() }
        try FileManager.default.copyItem(at: fixture.url, to: files.database)
    }

    /// A second connection holding the store's write lock until it commits.
    func holdWriteLock() throws -> Connection {
        let holder = try Connection(files.database.path)
        try holder.run("PRAGMA journal_mode = WAL")
        try holder.run("BEGIN IMMEDIATE")
        return holder
    }

    func versionFileContents() throws -> String {
        try String(contentsOf: files.version, encoding: .utf8)
    }

    func scratchFileExists() throws -> Bool {
        let names = (try? FileManager.default.contentsOfDirectory(atPath: scratchDirectory.path)) ?? []
        return names.contains { $0.hasSuffix(".sqlite") }
    }

    func remove() {
        defaults.removePersistentDomain(forName: suiteName)
        try? FileManager.default.removeItem(at: directory)
    }
}
