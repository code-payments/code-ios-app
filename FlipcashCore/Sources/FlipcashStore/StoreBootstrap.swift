//
//  StoreBootstrap.swift
//  FlipcashStore
//

import Foundation
import FlipcashCore
public import SQLite

nonisolated private let logger = Logger(label: "flipcash.store.bootstrap")

/// Brings each store unit to this build's version and records the result in `store_version`.
nonisolated public enum StoreBootstrap {

    /// The table holding each unit's recorded version. The bootstrap owns it; no unit lists it.
    public static let versionTable = "store_version"

    /// Who opens the store, which decides what the bootstrap may change.
    public enum Role: Sendable, Hashable {
        /// The app: adopts, steps, keeps or rebuilds every unit.
        case app
        /// An extension: adopts and runs `.schema` steps for `units` only, and never creates or drops a unit's tables.
        case appExtension(units: Set<StoreUnit>)
    }

    /// What one bootstrap found and did.
    public struct Report: Sendable, Equatable {

        /// Units whose tables this open dropped and created again, so their rows are gone.
        public internal(set) var rebuilt: Set<StoreUnit> = []

        /// Durable units whose legacy tables didn't match the version 1 baseline. Each is also in `rebuilt`.
        public internal(set) var unrecognized: Set<StoreUnit> = []

        /// Durable units recorded at a newer version this build can't read. Each is also in `rebuilt`.
        public internal(set) var incompatible: Set<StoreUnit> = []

        /// Units at a version this build reads and writes after this open.
        public internal(set) var available: Set<StoreUnit> = []

        /// Each unit's recorded version after this open. A unit with no row is absent.
        public internal(set) var versions: [StoreUnit: Int] = [:]

        /// Whether the store held no tables, so this open created every unit.
        public internal(set) var created = false

        /// Whether this open took the write lock, which it does only when some unit needed work.
        public internal(set) var tookWriteLock = false

        /// An empty report.
        public init() {}
    }

    /// An error thrown by a step's or a rebuild's own statements.
    ///
    /// Only this error counts toward rebuilding a unit after repeated failures: reading versions,
    /// taking the lock or opening the file never names a unit.
    public struct UnitFailed: Error {

        /// The unit whose statements threw.
        public let unit: StoreUnit

        /// What SQLite, or the step itself, threw.
        public let underlying: any Error
    }

    /// Brings `connection`'s store to `schema` for `role`, rebuilding `forced` units regardless of their version.
    ///
    /// Reads `store_version` without a lock first and returns when no unit needs work, so a normal
    /// launch or push never takes the write lock. Otherwise it takes the lock with `BEGIN IMMEDIATE`,
    /// reads again under it, and applies every step, drop, create and stamp in that one transaction.
    /// `connection` must be the store's write connection; `guardingWrite` wraps only that transaction.
    public static func run(
        on connection: Connection,
        schema: StoreSchema = .current,
        role: Role = .app,
        rebuilding forced: Set<StoreUnit> = [],
        guardingWrite: (() throws -> Void) throws -> Void = { try $0() }
    ) throws -> Report {
        let unlocked = try Snapshot.read(from: connection)
        if forced.isEmpty, !needsWork(unlocked, schema: schema, role: role) {
            return summary(of: unlocked, schema: schema)
        }

        var report = Report()
        try guardingWrite { try connection.transaction(.immediate) {
            let locked = try Snapshot.read(from: connection)
            var applied = Report()
            switch role {
            case .app:
                try applyForApp(locked, on: connection, schema: schema, forced: forced, into: &applied)
            case .appExtension(let units):
                try applyForExtension(locked, units: units, on: connection, schema: schema, into: &applied)
            }
            let after = summary(of: try Snapshot.read(from: connection), schema: schema)
            applied.available = after.available
            applied.versions = after.versions
            report = applied
        } }
        report.tookWriteLock = true

        if !report.rebuilt.isEmpty || report.created {
            logger.info("Store bootstrap rebuilt units", metadata: [
                "role": "\(role)",
                "created": "\(report.created)",
                "rebuilt": "\(report.rebuilt.map(\.rawValue).sorted())",
                "unrecognized": "\(report.unrecognized.map(\.rawValue).sorted())",
                "incompatible": "\(report.incompatible.map(\.rawValue).sorted())",
            ])
        }
        return report
    }

    // MARK: - Snapshot -

    struct Recorded: Equatable {
        let version: Int
        let compatible: Int
    }

    /// The store's tables and recorded versions at one moment.
    struct Snapshot {

        /// Whether any table other than `store_version` exists.
        let hasData: Bool

        /// Each unit's row in `store_version`. Rows naming a unit this build doesn't know are left out and left alone.
        let rows: [StoreUnit: Recorded]

        static func read(from connection: Connection) throws -> Snapshot {
            let tables = try strings(in: connection, "SELECT name FROM sqlite_master WHERE type = 'table'")
            let hasData = tables.contains { $0 != versionTable && !$0.hasPrefix("sqlite_") }
            guard tables.contains(versionTable) else {
                return Snapshot(hasData: hasData, rows: [:])
            }

            var rows: [StoreUnit: Recorded] = [:]
            let statement = try connection.prepare("SELECT unit, version, compatible FROM \(versionTable)")
            while let row = try statement.failableNext() {
                guard
                    let name = row[0] as? String,
                    let unit = StoreUnit(rawValue: name),
                    let version = row[1] as? Int64,
                    let compatible = row[2] as? Int64
                else {
                    continue
                }
                rows[unit] = Recorded(version: Int(version), compatible: Int(compatible))
            }
            return Snapshot(hasData: hasData, rows: rows)
        }
    }

    /// What a snapshot already offers, with no work done.
    private static func summary(of snapshot: Snapshot, schema: StoreSchema) -> Report {
        var report = Report()
        report.versions = snapshot.rows.mapValues(\.version)
        report.available = Set(StoreUnit.allCases.filter { isAvailable($0, in: snapshot, schema: schema) })
        return report
    }

    /// Whether `unit`'s recorded version is one this build reads and writes.
    private static func isAvailable(_ unit: StoreUnit, in snapshot: Snapshot, schema: StoreSchema) -> Bool {
        guard let recorded = snapshot.rows[unit] else {
            return false
        }
        let current = schema.version(of: unit)
        switch unit.kind {
        case .durable:
            return recorded.version == current || (recorded.version > current && recorded.compatible <= current)
        case .cache:
            return recorded.version == current
        }
    }

    // MARK: - Deciding -

    private static func needsWork(_ snapshot: Snapshot, schema: StoreSchema, role: Role) -> Bool {
        switch role {
        case .app:
            guard snapshot.hasData else {
                return true
            }
            return StoreUnit.allCases.contains { !isAvailable($0, in: snapshot, schema: schema) }

        case .appExtension(let units):
            return schema.durable.contains { entry in
                units.contains(entry.unit) && extensionCanAdvance(entry, in: snapshot)
            }
        }
    }

    /// Whether the extension can make `entry` available: adopt it, or run the `.schema` steps it's behind by.
    private static func extensionCanAdvance(_ entry: StoreSchema.DurableUnit, in snapshot: Snapshot) -> Bool {
        switch snapshot.rows[entry.unit] {
        case nil:
            return snapshot.hasData
        case let recorded?:
            return recorded.version < entry.version && onlySchemaSteps(entry.steps(after: recorded.version))
        }
    }

    private static func onlySchemaSteps(_ steps: ArraySlice<StoreSchema.Step>) -> Bool {
        steps.allSatisfy { step in
            switch step.kind {
            case .schema: true
            case .scansRows: false
            }
        }
    }

    // MARK: - Applying -

    private static func applyForApp(
        _ snapshot: Snapshot,
        on connection: Connection,
        schema: StoreSchema,
        forced: Set<StoreUnit>,
        into report: inout Report
    ) throws {
        try createVersionTable(on: connection)

        guard snapshot.hasData else {
            for entry in schema.durable {
                try create(entry, on: connection)
            }
            for entry in schema.cache {
                try create(entry, on: connection)
            }
            report.created = true
            return
        }

        for entry in schema.durable {
            let unit = entry.unit
            if forced.contains(unit) {
                try rebuild(entry, on: connection)
                report.rebuilt.insert(unit)
                continue
            }

            switch snapshot.rows[unit] {
            case nil:
                if try matchesBaseline(unit, on: connection) {
                    try stamp(unit, version: 1, compatible: 1, on: connection)
                    try run(entry.steps(after: 1), of: entry, on: connection)
                } else {
                    try rebuild(entry, on: connection)
                    report.rebuilt.insert(unit)
                    report.unrecognized.insert(unit)
                }

            case let recorded? where recorded.version < entry.version:
                try run(entry.steps(after: recorded.version), of: entry, on: connection)

            case let recorded? where recorded.version > entry.version && recorded.compatible > entry.version:
                try rebuild(entry, on: connection)
                report.rebuilt.insert(unit)
                report.incompatible.insert(unit)

            case .some:
                // Current, or newer but still readable by this build: kept with its stamp.
                break
            }
        }

        for entry in schema.cache where forced.contains(entry.unit) || snapshot.rows[entry.unit]?.version != entry.version {
            try rebuild(entry, on: connection)
            report.rebuilt.insert(entry.unit)
        }
    }

    private static func applyForExtension(
        _ snapshot: Snapshot,
        units: Set<StoreUnit>,
        on connection: Connection,
        schema: StoreSchema,
        into report: inout Report
    ) throws {
        for entry in schema.durable where units.contains(entry.unit) && extensionCanAdvance(entry, in: snapshot) {
            let unit = entry.unit
            let pending: ArraySlice<StoreSchema.Step>
            switch snapshot.rows[unit] {
            case nil:
                guard try matchesBaseline(unit, on: connection) else {
                    // Left for the app, which rebuilds it at its next launch.
                    continue
                }
                try createVersionTable(on: connection)
                try stamp(unit, version: 1, compatible: 1, on: connection)
                pending = entry.steps(after: 1)

            case let recorded?:
                pending = entry.steps(after: recorded.version)
            }

            if onlySchemaSteps(pending) {
                try run(pending, of: entry, on: connection)
            }
        }
    }

    private static func matchesBaseline(_ unit: StoreUnit, on connection: Connection) throws -> Bool {
        try StoreFingerprint.read(unit, from: connection) == StoreBaseline.fingerprint(of: unit, version: 1)
    }

    // MARK: - Statements -

    private static func createVersionTable(on connection: Connection) throws {
        // WITHOUT ROWID, so the text key adds no `sqlite_autoindex_` entry that no unit owns.
        try connection.run("""
            CREATE TABLE IF NOT EXISTS \(versionTable) (
                unit TEXT PRIMARY KEY NOT NULL,
                version INTEGER NOT NULL,
                compatible INTEGER NOT NULL
            ) WITHOUT ROWID
            """)
    }

    private static func stamp(_ unit: StoreUnit, version: Int, compatible: Int, on connection: Connection) throws {
        try connection.run(
            "INSERT OR REPLACE INTO \(versionTable) (unit, version, compatible) VALUES (?, ?, ?)",
            unit.rawValue, Int64(version), Int64(compatible)
        )
    }

    private static func run(_ steps: ArraySlice<StoreSchema.Step>, of entry: StoreSchema.DurableUnit, on connection: Connection) throws {
        for step in steps {
            try attributed(to: entry.unit) {
                try step.run(connection)
            }
            try stamp(entry.unit, version: step.version, compatible: entry.compatible(at: step.version), on: connection)
            logger.info("Store unit stepped", metadata: [
                "unit": "\(entry.unit.rawValue)",
                "version": "\(step.version)",
            ])
        }
    }

    private static func create(_ entry: StoreSchema.DurableUnit, on connection: Connection) throws {
        try attributed(to: entry.unit) {
            try StoreSchema.createBaseline(entry.unit, in: connection)
            for step in entry.steps {
                try step.run(connection)
            }
        }
        try stamp(entry.unit, version: entry.version, compatible: entry.compatible(at: entry.version), on: connection)
    }

    private static func create(_ entry: StoreSchema.CacheUnit, on connection: Connection) throws {
        try attributed(to: entry.unit) {
            try entry.create(connection)
        }
        try stamp(entry.unit, version: entry.version, compatible: entry.version, on: connection)
    }

    private static func rebuild(_ entry: StoreSchema.DurableUnit, on connection: Connection) throws {
        try drop(entry.unit, on: connection)
        try create(entry, on: connection)
    }

    private static func rebuild(_ entry: StoreSchema.CacheUnit, on connection: Connection) throws {
        try drop(entry.unit, on: connection)
        try create(entry, on: connection)
    }

    /// Drops `unit`'s tables, children first, so a foreign key never points at a dropped parent.
    private static func drop(_ unit: StoreUnit, on connection: Connection) throws {
        try attributed(to: unit) {
            for table in unit.tables.reversed() {
                try connection.run("DROP TABLE IF EXISTS \"\(table)\"")
            }
        }
    }

    private static func attributed(to unit: StoreUnit, _ body: () throws -> Void) throws {
        do {
            try body()
        } catch {
            throw UnitFailed(unit: unit, underlying: error)
        }
    }

    private static func strings(in connection: Connection, _ sql: String) throws -> [String] {
        let statement = try connection.prepare(sql)
        var values: [String] = []
        while let row = try statement.failableNext() {
            if let value = row[0] as? String {
                values.append(value)
            }
        }
        return values
    }
}
