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

    /// The version of `chat` this build ships. A test step numbers itself after it.
    var shippedChat: Int {
        StoreSchema.current.version(of: .chat)
    }

    /// Every unit at the version this build ships.
    var shippedVersions: [StoreUnit: Int] {
        Dictionary(uniqueKeysWithValues: StoreUnit.allCases.map { ($0, StoreSchema.current.version(of: $0)) })
    }

    /// Every unit at version 1, as the build that added `store_version` shipped it.
    var baselineRegistry: StoreSchema {
        StoreSchema(
            durable: StoreSchema.current.durable.map { .baseline($0.unit) },
            cache: StoreSchema.current.cache.map { .baseline($0.unit) }
        )
    }

    /// The real registry with `extra` steps after `chat`'s own, and some cache units at other versions.
    ///
    /// `chat` is created by `createChat`, or by its real `create` plus `extra` replayed when that's nil,
    /// which is the shape a test step defines.
    func registry(
        chat extra: [StoreSchema.Step] = [],
        createChat: (@Sendable (Connection) throws -> Void)? = nil,
        bumping bumped: [StoreUnit: Int] = [:]
    ) -> StoreSchema {
        let shipped = shippedChatUnit
        let create = createChat ?? { connection in
            try shipped.create(connection)
            for step in extra {
                try step.run(connection)
            }
        }
        return StoreSchema(
            durable: StoreSchema.current.durable.map { entry in
                entry.unit == .chat ? StoreSchema.DurableUnit(.chat, steps: shipped.steps + extra, create: create) : entry
            },
            cache: StoreSchema.current.cache.map { entry in
                bumped[entry.unit].map { .baseline(entry.unit, version: $0) } ?? entry
            }
        )
    }

    /// Creates `chat` as this build ships it, for a registry whose `create` mustn't follow its test steps.
    var createShippedChat: @Sendable (Connection) throws -> Void {
        shippedChatUnit.create
    }

    /// A `.schema` step adding a column, then a `.scansRows` step indexing it, both after `chat`'s own steps.
    func twoChatSteps() -> [StoreSchema.Step] {
        [
            StoreSchema.Step(shippedChat + 1, kind: .schema, compatible: 1) { db in
                try db.run("ALTER TABLE conversation_message ADD COLUMN testFlag INTEGER NOT NULL DEFAULT 0")
            },
            StoreSchema.Step(shippedChat + 2, kind: .scansRows, compatible: 1) { db in
                try db.run("CREATE INDEX conversation_message_testFlag ON conversation_message (testFlag)")
            },
        ]
    }

    /// Runs the durable units' steps and records every unit at the version this build ships, without touching
    /// any cache table, as a store this build already opened would be.
    func stampEveryUnit(at url: URL, overriding: [StoreUnit: (version: Int, compatible: Int)] = [:]) throws {
        let raw = try Connection(url.path)
        for step in StoreSchema.current.durable.flatMap(\.steps) {
            try step.run(raw)
        }
        try raw.run("CREATE TABLE store_version (unit TEXT PRIMARY KEY NOT NULL, version INTEGER NOT NULL, compatible INTEGER NOT NULL) WITHOUT ROWID")
        for unit in StoreUnit.allCases {
            let stamp = overriding[unit] ?? shippedStamp(of: unit)
            try raw.run("INSERT INTO store_version VALUES (?, ?, ?)", unit.rawValue, Int64(stamp.version), Int64(stamp.compatible))
        }
    }

    private var shippedChatUnit: StoreSchema.DurableUnit {
        StoreSchema.current.durable.first { $0.unit == .chat }!
    }

    private func shippedStamp(of unit: StoreUnit) -> (version: Int, compatible: Int) {
        if let entry = StoreSchema.current.durable.first(where: { $0.unit == unit }) {
            return (entry.version, entry.compatible(at: entry.version))
        }
        let version = StoreSchema.current.version(of: unit)
        return (version, version)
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
