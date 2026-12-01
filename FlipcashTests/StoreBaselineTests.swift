//
//  StoreBaselineTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import SQLite
@testable import FlipcashCore
@testable import FlipcashStore

@Suite("Store baseline at schema version 71")
struct StoreBaselineTests {

    // MARK: - Baseline -

    @Test("the baseline names the schema version this build writes")
    func baselineMatchesSchemaVersion() {
        // When `main` bumps past the baseline, the baseline, its fingerprints and the fixture move to that commit.
        #expect(Database.schemaVersion == StoreBaseline.schemaVersion)
    }

    @Test("every table and index in a fresh store belongs to exactly one unit")
    func everyTableBelongsToOneUnit() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let connection = try database.reader

        let declared = StoreUnit.allCases.flatMap(\.tables)
        #expect(declared.count == Set(declared).count, "a table is listed by more than one unit")

        let tables = try strings(in: connection, "SELECT name FROM sqlite_master WHERE type = 'table' AND name NOT LIKE 'sqlite_%'")
        // `store_version` belongs to the bootstrap, not to a unit.
        #expect(Set(tables) == Set(declared + [StoreBootstrap.versionTable]))

        let indexes = try pairs(in: connection, "SELECT name, tbl_name FROM sqlite_master WHERE type = 'index'")
        #expect(!indexes.isEmpty)
        for (index, table) in indexes {
            #expect(StoreUnit.owning(table: table) != nil, "index \(index) is on \(table), which no unit lists")
        }
    }

    @Test("the schema uses nothing the fingerprint can't see")
    func schemaHasNoUnfingerprintedClauses() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let connection = try database.reader

        // The pragmas report a column's type, default, nullability and key, and an index's columns, order and
        // collation. They don't report CHECK constraints, a column's declared collation, AUTOINCREMENT, a
        // generated column's expression, an index expression or a partial index's WHERE clause. None are used
        // today; a table that adopts one must extend `StoreFingerprint` first.
        let unseen = /\b(CHECK\s*\(|COLLATE\b|AUTOINCREMENT\b|GENERATED\b|AS\s*\()|\bWHERE\b/.ignoresCase()
        for (name, sql) in try pairs(in: connection, "SELECT name, sql FROM sqlite_master WHERE sql IS NOT NULL") {
            #expect(sql.firstMatch(of: unseen) == nil, "\(name) uses a clause the fingerprint doesn't capture: \(sql)")
        }

        let others = try strings(in: connection, "SELECT name FROM sqlite_master WHERE type IN ('view', 'trigger')")
        #expect(others.isEmpty, "the fingerprint doesn't cover views or triggers")
    }

    @Test("every unit has exactly one version 1 baseline")
    func everyUnitHasOneBaseline() {
        for unit in StoreUnit.allCases {
            let entries = StoreBaseline.entries.filter { $0.unit == unit && $0.version == 1 }
            #expect(entries.count == 1, "\(unit) has \(entries.count) version 1 baselines")
        }
    }

    @Test("each durable unit's baseline create still makes its version 1 shape", arguments: StoreSchema.current.durable.map(\.unit))
    func baselineCreateMatchesVersionOne(unit: StoreUnit) throws {
        let connection = try Connection(.inMemory)
        try connection.transaction {
            try StoreSchema.createBaseline(unit, in: connection)
        }

        let baseline = try #require(StoreBaseline.fingerprint(of: unit, version: 1))
        #expect(try StoreFingerprint.read(unit, from: connection) == baseline)
    }

    // MARK: - Fixture -

    @Test("the fixture's fingerprint equals each unit's version 1 baseline", arguments: StoreUnit.allCases)
    func fixtureMatchesBaseline(unit: StoreUnit) throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }

        // A bare connection: `Database(url:)` would create any missing table before the fingerprint saw it.
        let connection = try Connection(copy.url.path)
        let baseline = try #require(StoreBaseline.fingerprint(of: unit, version: 1))
        #expect(try StoreFingerprint.read(unit, from: connection) == baseline)
    }

    @Test("every column of every durable table is non-NULL in at least one fixture row")
    func fixtureFillsEveryDurableColumn() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        let connection = try Connection(copy.url.path)

        for table in durableTables {
            let columns = try strings(in: connection, "SELECT name FROM pragma_table_info('\(table)')")
            #expect(!columns.isEmpty, "\(table) has no columns")
            for column in columns {
                let filled = try connection.scalar("SELECT count(*) FROM \"\(table)\" WHERE \"\(column)\" IS NOT NULL") as? Int64
                #expect(filled ?? 0 > 0, "\(table).\(column) is NULL in every fixture row")
            }
        }
    }

    @Test("the fixture has one or more rows in every cache table")
    func fixtureFillsEveryCacheTable() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        let connection = try Connection(copy.url.path)

        for unit in StoreUnit.allCases where unit.kind == .cache {
            for table in unit.tables {
                let rows = try connection.scalar("SELECT count(*) FROM \"\(table)\"") as? Int64
                #expect(rows ?? 0 > 0, "\(table) is empty in the fixture")
            }
        }
    }

    @Test("today's store keeps every durable fixture row")
    func fixtureDurableRowCounts() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        let database = try Database(url: copy.url)
        let connection = try database.reader

        #expect(Set(StoreFixtureV71.durableRowCounts.keys) == Set(durableTables))
        for table in durableTables {
            let rows = try connection.scalar("SELECT count(*) FROM \"\(table)\"") as? Int64
            #expect(rows.map(Int.init) == StoreFixtureV71.durableRowCounts[table], "\(table) row count")
        }
    }

    @Test("today's typed readers return the fixture's expected values")
    func fixtureTypedReads() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        let database = try Database(url: copy.url)

        let conversations = try database.getConversations()
        #expect(conversations == StoreFixtureV71.expectedConversations)
        let group = try #require(conversations.first { $0.id == StoreFixtureV71.groupID })
        #expect(group.pinSummary?.latest?.message != nil, "the pin's embedded message didn't survive the store")

        #expect(try database.getConversationMessages(conversationID: StoreFixtureV71.groupID) == StoreFixtureV71.expectedGroupMessages)
        #expect(try database.getConversationMessages(conversationID: StoreFixtureV71.dmID) == [StoreFixtureV71.dmMessage])
        #expect(try database.getConversationMessages(conversationID: StoreFixtureV71.inviteGroupID).isEmpty)

        #expect(try database.historyGap(conversationID: StoreFixtureV71.groupID) == StoreFixtureV71.expectedGap)
        #expect(try database.historyGap(conversationID: StoreFixtureV71.dmID) == nil)

        #expect(try database.getCatchupCursors() == StoreFixtureV71.expectedCursors)
        #expect(try database.getGroupMemberships() == StoreFixtureV71.expectedMemberships)

        #expect(try database.material(for: StoreFixtureV71.groupID) == StoreFixtureV71.ownMaterial)
        #expect(try database.material(for: StoreFixtureV71.inviteGroupID) == StoreFixtureV71.inviteMaterial)

        #expect(try database.contactSyncState() == StoreFixtureV71.contactSyncState)
        #expect(Set(try database.localContactsSnapshot()) == Set(StoreFixtureV71.contactsSnapshot))
    }

    // MARK: - Helpers -

    private var durableTables: [String] {
        StoreUnit.allCases.filter { $0.kind == .durable }.flatMap(\.tables)
    }

    private func strings(in connection: Connection, _ sql: String) throws -> [String] {
        try connection.prepare(sql).compactMap { $0[0] as? String }
    }

    private func pairs(in connection: Connection, _ sql: String) throws -> [(String, String)] {
        try connection.prepare(sql).compactMap { row in
            guard let first = row[0] as? String, let second = row[1] as? String else { return nil }
            return (first, second)
        }
    }
}

/// A copy of the checked-in fixture in its own temp directory, so no test opens the bundled file in place.
struct StoreFixtureCopy {

    private final class BundleToken {}

    /// The copied store file.
    let url: URL

    private let directory: URL

    init() throws {
        let source = try #require(
            Bundle(for: BundleToken.self).url(forResource: StoreFixtureV71.resourceName, withExtension: "sqlite")
        )
        directory = FileManager.default.temporaryDirectory.appendingPathComponent("store-fixture-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        url = directory.appendingPathComponent("flipcash.sqlite")
        try FileManager.default.copyItem(at: source, to: url)
    }

    /// Deletes the copy along with any WAL and shared-memory files opening it created.
    func remove() {
        try? FileManager.default.removeItem(at: directory)
    }
}
