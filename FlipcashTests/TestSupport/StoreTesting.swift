//
//  StoreTesting.swift
//  FlipcashTests
//

import Foundation
import Testing
import SQLite
@testable import FlipcashCore
@testable import FlipcashStore

/// Helpers for suites that open stores built from the v71 fixture or from scratch.
protocol StoreTesting {}

extension StoreTesting {

    var cacheUnits: Set<StoreUnit> {
        Set(StoreUnit.allCases.filter { $0.kind == .cache })
    }

    func allAt(_ version: Int) -> [StoreUnit: Int] {
        Dictionary(uniqueKeysWithValues: StoreUnit.allCases.map { ($0, version) })
    }

    /// The real registry with `chat`'s steps replaced and some cache units at other versions.
    ///
    /// `chat` is created by `createChat`, or by its baseline plus `chat` replayed when that's nil,
    /// which is the shape a test step defines.
    func registry(
        chat: [StoreSchema.Step] = [],
        createChat: (@Sendable (Connection) throws -> Void)? = nil,
        bumping bumped: [StoreUnit: Int] = [:]
    ) -> StoreSchema {
        let create = createChat ?? { connection in
            try StoreSchema.createBaseline(.chat, in: connection)
            for step in chat {
                try step.run(connection)
            }
        }
        return StoreSchema(
            durable: StoreSchema.current.durable.map { entry in
                entry.unit == .chat ? StoreSchema.DurableUnit(.chat, steps: chat, create: create) : entry
            },
            cache: StoreSchema.current.cache.map { entry in
                bumped[entry.unit].map { .baseline(entry.unit, version: $0) } ?? entry
            }
        )
    }

    /// Creates `chat` at its version 1 baseline, for a registry whose `create` mustn't follow its steps.
    var createChatBaseline: @Sendable (Connection) throws -> Void {
        { try StoreSchema.createBaseline(.chat, in: $0) }
    }

    /// A `.schema` step adding a column, then a `.scansRows` step indexing it.
    func twoChatSteps() -> [StoreSchema.Step] {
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
    func stampEveryUnit(at url: URL, overriding: [StoreUnit: (version: Int, compatible: Int)] = [:]) throws {
        let raw = try Connection(url.path)
        try raw.run("CREATE TABLE store_version (unit TEXT PRIMARY KEY NOT NULL, version INTEGER NOT NULL, compatible INTEGER NOT NULL) WITHOUT ROWID")
        for unit in StoreUnit.allCases {
            let stamp = overriding[unit] ?? (version: 1, compatible: 1)
            try raw.run("INSERT INTO store_version VALUES (?, ?, ?)", unit.rawValue, Int64(stamp.version), Int64(stamp.compatible))
        }
    }

    func temporaryStoreURL() throws -> (directory: URL, url: URL) {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("store-bootstrap-\(UUID().uuidString)", isDirectory: true)
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        return (directory, directory.appendingPathComponent("flipcash.sqlite"))
    }

    func expectFixtureDurableRows(in database: Database, sourceLocation: SourceLocation = #_sourceLocation) throws {
        let reader = try database.reader
        for (table, count) in StoreFixtureV71.durableRowCounts {
            #expect(try rowCount(table, in: reader) == count, "\(table) row count", sourceLocation: sourceLocation)
        }
    }

    func expectFixtureTypedReads(in database: Database, sourceLocation: SourceLocation = #_sourceLocation) throws {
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

    /// Opens a raw connection on a store file for assertions, read-write because a WAL file with no `-shm` (the fixture) can't be opened read-only.
    func openRaw(_ url: URL) throws -> Connection {
        try Connection(url.path)
    }

    func rowCount(_ table: String, in connection: Connection) throws -> Int {
        Int(try connection.scalar("SELECT count(*) FROM \"\(table)\"") as? Int64 ?? -1)
    }

    func columns(of table: String, in connection: Connection) throws -> [String] {
        try connection.prepare("SELECT name FROM pragma_table_info('\(table)')").compactMap { $0[0] as? String }
    }

    func tables(in connection: Connection) throws -> [String] {
        try connection.prepare("SELECT name FROM sqlite_master WHERE type = 'table'").compactMap { $0[0] as? String }
    }

    func recordedVersion(of unit: StoreUnit, in connection: Connection) throws -> Int? {
        (try connection.scalar("SELECT version FROM store_version WHERE unit = ?", unit.rawValue) as? Int64).map(Int.init)
    }
}
