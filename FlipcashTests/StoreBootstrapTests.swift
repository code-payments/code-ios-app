//
//  StoreBootstrapTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import SQLite
import Synchronization
@testable import FlipcashCore
import FlipcashStore

@Suite("Store bootstrap")
struct StoreBootstrapTests {

    // MARK: - Upgrade keeps rows -

    @Test("a v71 store is adopted with its durable rows, and its cache units are rebuilt")
    func adoptsV71WithoutSteps() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }

        let database = try Database(url: copy.url)

        #expect(database.bootstrap.rebuilt == cacheUnits)
        #expect(database.bootstrap.unrecognized.isEmpty)
        #expect(database.bootstrap.available == Set(StoreUnit.allCases))
        #expect(database.bootstrap.versions == allAt(1))
        try expectFixtureDurableRows(in: database)
        try expectFixtureTypedReads(in: database)
        for table in cacheUnits.flatMap(\.tables) {
            #expect(try rowCount(table, in: database.reader) == 0, "\(table) should be empty after its unit was rebuilt")
        }
    }

    @Test("a v71 store runs injected chat steps and keeps every row")
    func adoptsV71ThroughSteps() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }

        let database = try Database(url: copy.url, schema: registry(chat: twoChatSteps()))

        #expect(database.bootstrap.versions[.chat] == 3)
        #expect(!database.bootstrap.rebuilt.contains(.chat))
        #expect(try columns(of: "conversation_message", in: database.reader).contains("testFlag"))
        try expectFixtureDurableRows(in: database)
        try expectFixtureTypedReads(in: database)
    }

    @Test("bumping one cache unit empties only that unit")
    func bumpedCacheUnitIsRebuiltAlone() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        try stampEveryUnit(at: copy.url)

        let database = try Database(url: copy.url, schema: registry(bumping: [.userProfile: 2]))

        #expect(database.bootstrap.rebuilt == [.userProfile])
        #expect(database.bootstrap.versions[.userProfile] == 2)
        #expect(try rowCount("user_profile", in: database.reader) == 0)
        #expect(try rowCount("blocklist", in: database.reader) > 0)
        try expectFixtureDurableRows(in: database)
    }

    @Test("a current store opens without taking the write lock")
    func currentStoreSkipsTheWriteLock() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        _ = try Database(url: copy.url)

        let holder = try Connection(copy.url.path)
        try holder.execute("BEGIN IMMEDIATE")
        defer { try? holder.execute("ROLLBACK") }

        let reopened = try Database(url: copy.url)

        #expect(!reopened.bootstrap.tookWriteLock)
        #expect(reopened.bootstrap.rebuilt.isEmpty)
        #expect(reopened.bootstrap.available == Set(StoreUnit.allCases))
    }

    // MARK: - Fresh equals migrated -

    @Test("a fresh store and a migrated v71 store have the same shape", arguments: [false, true])
    func freshEqualsMigrated(withSteps: Bool) throws {
        let schema = withSteps ? registry(chat: twoChatSteps()) : .current
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        let migrated = try Database(url: copy.url, schema: schema)
        let (directory, freshURL) = try temporaryStoreURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fresh = try Database(url: freshURL, schema: schema)

        #expect(fresh.bootstrap.created)
        #expect(fresh.bootstrap.versions == migrated.bootstrap.versions)
        for unit in StoreUnit.allCases {
            #expect(
                try StoreFingerprint.read(unit, from: fresh.reader) == StoreFingerprint.read(unit, from: migrated.reader),
                "\(unit) differs between a fresh and a migrated store"
            )
        }
    }

    // MARK: - Legacy shapes -

    @Test("a durable unit whose legacy shape doesn't match is rebuilt alone")
    func unrecognizedDurableUnitIsRebuiltAlone() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        let raw = try Connection(copy.url.path)
        try raw.run("ALTER TABLE groupKeyEnvelope ADD COLUMN extra TEXT")

        let database = try Database(url: copy.url)

        #expect(database.bootstrap.unrecognized == [.groupKeys])
        #expect(database.bootstrap.rebuilt == cacheUnits.union([.groupKeys]))
        #expect(try rowCount("groupKeyEnvelope", in: database.reader) == 0)
        #expect(try rowCount("conversation_message", in: database.reader) == StoreFixtureV71.durableRowCounts["conversation_message"])
        #expect(try rowCount("contact_sync_state", in: database.reader) == 1)
        #expect(try StoreFingerprint.read(.groupKeys, from: database.reader) == StoreBaseline.fingerprint(of: .groupKeys, version: 1))

        let reopened = try Database(url: copy.url)
        #expect(reopened.bootstrap.unrecognized.isEmpty, "the mismatch is found once, not on every open")
        #expect(reopened.bootstrap.rebuilt.isEmpty)
    }

    @Test("an empty file is created as a fresh store", arguments: [false, true])
    func emptyFileIsFresh(withHeader: Bool) throws {
        let (directory, url) = try temporaryStoreURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        if withHeader {
            // A valid database file with a header and no tables.
            let raw = try Connection(url.path)
            try raw.run("PRAGMA user_version = 7")
        } else {
            #expect(FileManager.default.createFile(atPath: url.path, contents: Data()))
        }

        let database = try Database(url: url)

        #expect(database.bootstrap.created)
        #expect(database.bootstrap.rebuilt.isEmpty)
        #expect(database.bootstrap.unrecognized.isEmpty)
        #expect(database.bootstrap.versions == allAt(1))
        for unit in StoreUnit.allCases {
            #expect(try StoreFingerprint.read(unit, from: database.reader) == StoreBaseline.fingerprint(of: unit, version: 1))
        }
    }

    // MARK: - Failing steps -

    @Test("a step that throws partway leaves versions, shape and rows as they were")
    func interruptedStepRollsBack() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        let failing = StoreSchema.Step(2, kind: .schema, compatible: 1) { db in
            try db.run("ALTER TABLE conversation_message ADD COLUMN halfDone INTEGER")
            throw StepError()
        }

        #expect {
            _ = try Database(url: copy.url, schema: registry(chat: [failing]))
        } throws: { error in
            (error as? StoreBootstrap.UnitFailed)?.unit == .chat
        }

        let raw = try Connection(copy.url.path, readonly: true)
        #expect(try tables(in: raw).contains(StoreBootstrap.versionTable) == false, "the version table was created inside the rolled-back transaction")
        #expect(try columns(of: "conversation_message", in: raw).contains("halfDone") == false)
        #expect(try rowCount("conversation_message", in: raw) == StoreFixtureV71.durableRowCounts["conversation_message"])
        #expect(try rowCount("user_profile", in: raw) > 0, "cache units are dropped in the same transaction")

        let retried = try Database(url: copy.url)
        #expect(retried.bootstrap.versions == allAt(1))
        try expectFixtureDurableRows(in: retried)
    }

    @Test("a throwing step on a stamped store leaves the unit at its recorded version")
    func interruptedStepKeepsRecordedVersion() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        try stampEveryUnit(at: copy.url)
        let failing = StoreSchema.Step(2, kind: .schema, compatible: 1) { _ in throw StepError() }

        #expect(throws: StoreBootstrap.UnitFailed.self) {
            _ = try Database(url: copy.url, schema: registry(chat: [failing]))
        }

        let raw = try Connection(copy.url.path, readonly: true)
        #expect(try recordedVersion(of: .chat, in: raw) == 1)
    }

    // MARK: - Downgrades -

    @Test("a newer durable unit this build can still read is kept")
    func compatibleDowngradeKeepsUnit() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        try stampEveryUnit(at: copy.url, overriding: [.chat: (version: 3, compatible: 2)])
        let buildAtTwo = registry(chat: [StoreSchema.Step(2, kind: .schema, compatible: 1) { _ in }])

        let database = try Database(url: copy.url, schema: buildAtTwo)

        #expect(database.bootstrap.rebuilt.isEmpty)
        #expect(database.bootstrap.versions[.chat] == 3, "the newer stamp stays")
        #expect(database.bootstrap.available.contains(.chat))
        try expectFixtureDurableRows(in: database)
    }

    @Test("a newer durable unit this build can't read is rebuilt alone")
    func incompatibleDowngradeRebuildsUnit() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        try stampEveryUnit(at: copy.url, overriding: [.chat: (version: 3, compatible: 3)])
        let buildAtTwo = registry(chat: [StoreSchema.Step(2, kind: .schema, compatible: 1) { db in
            try db.run("ALTER TABLE conversation_message ADD COLUMN testFlag INTEGER NOT NULL DEFAULT 0")
        }])

        let database = try Database(url: copy.url, schema: buildAtTwo)

        #expect(database.bootstrap.rebuilt == [.chat])
        #expect(database.bootstrap.incompatible == [.chat])
        #expect(database.bootstrap.versions[.chat] == 2)
        #expect(try rowCount("conversation_message", in: database.reader) == 0)
        #expect(try columns(of: "conversation_message", in: database.reader).contains("testFlag"))
        #expect(try rowCount("groupKeyEnvelope", in: database.reader) == StoreFixtureV71.durableRowCounts["groupKeyEnvelope"])
    }

    @Test("a cache unit at any other version is rebuilt", arguments: [0, 2])
    func otherCacheVersionIsRebuilt(recorded: Int) throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        try stampEveryUnit(at: copy.url, overriding: [.userProfile: (version: recorded, compatible: recorded)])

        let database = try Database(url: copy.url)

        #expect(database.bootstrap.rebuilt == [.userProfile])
        #expect(database.bootstrap.versions[.userProfile] == 1)
    }

    // MARK: - Concurrency -

    @Test("two opens at once run each step once")
    func concurrentOpensRunStepsOnce() async throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        let runs = Mutex(0)
        let counted = StoreSchema.Step(2, kind: .schema, compatible: 1) { db in
            runs.withLock { $0 += 1 }
            // Hold the lock long enough that the other open has to wait for it.
            Thread.sleep(forTimeInterval: 0.2)
            try db.run("ALTER TABLE conversation_message ADD COLUMN testFlag INTEGER NOT NULL DEFAULT 0")
        }
        let schema = registry(chat: [counted])
        let url = copy.url

        let reports = try await withThrowingTaskGroup(of: StoreBootstrap.Report.self) { group in
            for _ in 0..<2 {
                group.addTask { try Database(url: url, schema: schema).bootstrap }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }

        #expect(runs.withLock { $0 } == 1)
        #expect(reports.allSatisfy { $0.versions[.chat] == 2 })
        #expect(reports.filter { !$0.rebuilt.isEmpty }.count == 1, "only the first open rebuilds the cache units")
    }

    // MARK: - Units -

    @Test("bumping rates empties both of its tables")
    func ratesIsOneUnit() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        try stampEveryUnit(at: copy.url)
        let raw = try Connection(copy.url.path, readonly: true)
        #expect(try rowCount("rate", in: raw) > 0)
        #expect(try rowCount("verified_rate", in: raw) > 0)

        let database = try Database(url: copy.url, schema: registry(bumping: [.rates: 2]))

        #expect(database.bootstrap.rebuilt == [.rates])
        #expect(try rowCount("rate", in: database.reader) == 0)
        #expect(try rowCount("verified_rate", in: database.reader) == 0)
    }

    // MARK: - Helpers -

    private struct StepError: Error {}

    private var cacheUnits: Set<StoreUnit> {
        Set(StoreUnit.allCases.filter { $0.kind == .cache })
    }

    private func allAt(_ version: Int) -> [StoreUnit: Int] {
        Dictionary(uniqueKeysWithValues: StoreUnit.allCases.map { ($0, version) })
    }

    /// The real registry with `chat`'s steps replaced and some cache units at other versions.
    private func registry(chat: [StoreSchema.Step] = [], bumping bumped: [StoreUnit: Int] = [:]) -> StoreSchema {
        StoreSchema(
            durable: StoreSchema.current.durable.map { entry in
                entry.unit == .chat ? StoreSchema.DurableUnit(.chat, steps: chat) : entry
            },
            cache: StoreSchema.current.cache.map { entry in
                bumped[entry.unit].map { .baseline(entry.unit, version: $0) } ?? entry
            }
        )
    }

    /// A `.schema` step adding a column, then a `.scansRows` step indexing it.
    private func twoChatSteps() -> [StoreSchema.Step] {
        [
            StoreSchema.Step(2, kind: .schema, compatible: 1) { db in
                try db.run("ALTER TABLE conversation_message ADD COLUMN testFlag INTEGER NOT NULL DEFAULT 0")
            },
            StoreSchema.Step(3, kind: .scansRows, compatible: 1) { db in
                try db.run("CREATE INDEX conversation_message_testFlag ON conversation_message (testFlag)")
            },
        ]
    }

    /// Records every unit at version 1 without touching any table, as a store this build already opened would be.
    private func stampEveryUnit(at url: URL, overriding: [StoreUnit: (version: Int, compatible: Int)] = [:]) throws {
        let raw = try Connection(url.path)
        try raw.run("CREATE TABLE store_version (unit TEXT PRIMARY KEY NOT NULL, version INTEGER NOT NULL, compatible INTEGER NOT NULL) WITHOUT ROWID")
        for unit in StoreUnit.allCases {
            let stamp = overriding[unit] ?? (version: 1, compatible: 1)
            try raw.run("INSERT INTO store_version VALUES (?, ?, ?)", unit.rawValue, Int64(stamp.version), Int64(stamp.compatible))
        }
    }

    private func temporaryStoreURL() throws -> (directory: URL, url: URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("store-bootstrap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory, directory.appendingPathComponent("flipcash.sqlite"))
    }

    private func expectFixtureDurableRows(in database: Database, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let reader = try database.reader
        for (table, count) in StoreFixtureV71.durableRowCounts {
            #expect(try rowCount(table, in: reader) == count, "\(table) row count", sourceLocation: sourceLocation)
        }
    }

    private func expectFixtureTypedReads(in database: Database, sourceLocation: SourceLocation = #_sourceLocation) throws {
        #expect(try database.getConversations() == StoreFixtureV71.expectedConversations, sourceLocation: sourceLocation)
        #expect(
            try database.getConversationMessages(conversationID: StoreFixtureV71.groupID) == StoreFixtureV71.expectedGroupMessages,
            sourceLocation: sourceLocation
        )
        #expect(try database.historyGap(conversationID: StoreFixtureV71.groupID) == StoreFixtureV71.expectedGap, sourceLocation: sourceLocation)
        #expect(try database.getCatchupCursors() == StoreFixtureV71.expectedCursors, sourceLocation: sourceLocation)
        #expect(try database.getGroupMemberships() == StoreFixtureV71.expectedMemberships, sourceLocation: sourceLocation)
        #expect(try database.material(for: StoreFixtureV71.groupID) == StoreFixtureV71.ownMaterial, sourceLocation: sourceLocation)
        #expect(try database.contactSyncState() == StoreFixtureV71.contactSyncState, sourceLocation: sourceLocation)
    }

    private func rowCount(_ table: String, in connection: Connection) throws -> Int {
        Int(try connection.scalar("SELECT count(*) FROM \"\(table)\"") as? Int64 ?? -1)
    }

    private func columns(of table: String, in connection: Connection) throws -> [String] {
        try connection.prepare("SELECT name FROM pragma_table_info('\(table)')").compactMap { $0[0] as? String }
    }

    private func tables(in connection: Connection) throws -> [String] {
        try connection.prepare("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0[0] as? String }
    }

    private func recordedVersion(of unit: StoreUnit, in connection: Connection) throws -> Int? {
        (try connection.scalar("SELECT version FROM store_version WHERE unit = ?", unit.rawValue) as? Int64).map(Int.init)
    }
}
