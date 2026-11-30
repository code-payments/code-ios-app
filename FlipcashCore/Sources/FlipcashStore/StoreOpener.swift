//
//  StoreOpener.swift
//  FlipcashStore
//

import Foundation
import FlipcashCore
import SQLite
// For the result codes, which SQLite.swift doesn't re-export.
import SQLite3

nonisolated private let logger = Logger(label: "flipcash.store.opener")

/// What the app reports about its store, beside the SQLite or step error that led to it.
nonisolated public enum StoreError: Error, Equatable {

    /// A durable unit from before `store_version` didn't match its v1 baseline, so it was rebuilt.
    case unrecognizedShape(StoreUnit)

    /// A durable unit recorded by a newer build that this build can't read was rebuilt.
    case incompatibleDowngrade(StoreUnit)

    /// A unit that failed to migrate on ``StoreOpener/failuresBeforeRebuild`` consecutive launches was rebuilt.
    case rebuiltAfterRepeatedFailures(StoreUnit)
}

/// Opens the app's store for one owner and decides what a failed bootstrap costs.
///
/// Never throws: the caller always gets a usable ``Database``. When the real store can't be brought
/// to this build's shape, this launch runs on a scratch store in Caches, or on one in memory when
/// even that can't be opened, and the next launch tries the real store again.
nonisolated public struct StoreOpener {

    /// A store ready for a session, and the units whose rows opening it discarded.
    public struct Opened {

        /// The store the session reads and writes.
        public let database: Database

        /// Units that came back empty, so their absence of rows says nothing about the account.
        public let rebuilt: Set<StoreUnit>

        /// Set when `database` stands in for the real store for this launch only.
        public let fallback: Fallback?
    }

    /// Where a launch that couldn't open the real store keeps its data.
    public enum Fallback: Sendable, Equatable {

        /// A file in Caches, deleted at the next launch's start.
        case scratch

        /// Memory, when the scratch file couldn't be opened either.
        case memory
    }

    /// Consecutive launches a unit may fail on before it is rebuilt on its own.
    public static let failuresBeforeRebuild = 3

    /// The Caches subdirectory scratch stores live in.
    public static var defaultScratchDirectory: URL {
        FileManager.default.urls(for: .cachesDirectory, in: .userDomainMask)[0]
            .appendingPathComponent("StoreScratch", isDirectory: true)
    }

    private let schema: StoreSchema
    private let defaults: UserDefaults
    private let scratchDirectory: URL
    private let lockRetries: Int
    private let readVersionFile: (URL) throws -> String
    private let report: (any Error, String, [String: String]) -> Void

    /// Creates an opener that brings stores to `schema` and hands every failure worth knowing about to `report`.
    ///
    /// `report` receives the error, a constant reason and metadata. `lockRetries` is how many more
    /// times a held lock is retried, each attempt already waiting the store's busy timeout.
    public init(
        schema: StoreSchema = .current,
        defaults: UserDefaults = .standard,
        scratchDirectory: URL = StoreOpener.defaultScratchDirectory,
        lockRetries: Int = 3,
        readVersionFile: @escaping (URL) throws -> String = { try String(contentsOf: $0, encoding: .utf8) },
        report: @escaping (any Error, String, [String: String]) -> Void
    ) {
        self.schema = schema
        self.defaults = defaults
        self.scratchDirectory = scratchDirectory
        self.lockRetries = lockRetries
        self.readVersionFile = readVersionFile
        self.report = report
    }

    // MARK: - Open -

    /// Opens `owner`'s store at `files` and brings every unit to this build's version, falling back for this launch when it can't.
    public func open(owner: PublicKey, files: StoreLocation.Files, writeGuard: any StoreWriteGuard) -> Opened {
        removeScratchStore(of: owner)

        let legacyVersion = LegacyVersionFile(reading: files.version, with: readVersionFile)
        logger.info("Opening store", metadata: ["versionFile": "\(legacyVersion.description)"])

        var forced: Set<StoreUnit> = []
        var lockRetriesLeft = lockRetries
        var discardedUnreadableFile = false

        while true {
            do {
                let database = try Database(
                    url: files.database,
                    writeGuard: writeGuard,
                    schema: schema,
                    role: .app,
                    rebuilding: forced
                )
                finishOpening(database.bootstrap, owner: owner, files: files, legacyVersion: legacyVersion)
                return Opened(
                    database: database,
                    rebuilt: discardedUnreadableFile ? Set(StoreUnit.allCases) : database.bootstrap.rebuilt,
                    fallback: nil
                )

            } catch {
                var metadata = ["error": "\(error)", "versionFile": legacyVersion.description]

                switch Failure(error) {
                case .lockHeld where lockRetriesLeft > 0:
                    lockRetriesLeft -= 1
                    logger.warning("Store locked while opening, retrying", metadata: ["error": "\(error)"])

                case .lockHeld, .refused, .unopenable:
                    report(error, "Store failed to open, using a scratch store", metadata)
                    return fallback(for: owner)

                case .unreadable where !discardedUnreadableFile:
                    report(error, "Store file unreadable, rebuilding it", metadata)
                    discardedUnreadableFile = true
                    do {
                        try Database.deleteStore(files: files)
                    } catch {
                        report(error, "Unreadable store file couldn't be deleted, using a scratch store", ["error": "\(error)"])
                        return fallback(for: owner)
                    }

                case .unreadable:
                    report(error, "Rebuilt store file still unreadable, using a scratch store", metadata)
                    return fallback(for: owner)

                case .unit(let unit):
                    metadata["unit"] = unit.rawValue
                    report(error, "Store unit failed to migrate", metadata)
                    guard !forced.contains(unit) else {
                        return fallback(for: owner)
                    }

                    let failures = recordFailedLaunch(of: unit, owner: owner)
                    guard failures >= Self.failuresBeforeRebuild else {
                        return fallback(for: owner)
                    }

                    metadata["failedLaunches"] = "\(failures)"
                    report(StoreError.rebuiltAfterRepeatedFailures(unit), "Rebuilding store unit after repeated failures", metadata)
                    forced.insert(unit)
                }
            }
        }
    }

    /// Opens an empty store for this launch only: a scratch file in Caches, or memory when that fails too.
    public func fallback(for owner: PublicKey) -> Opened {
        let files = scratchFiles(of: owner)
        do {
            try FileManager.default.createDirectory(at: scratchDirectory, withIntermediateDirectories: true)
            try Database.deleteStore(files: files)

            // No write guard: the scratch file sits outside the shared container, and a refused
            // guard is one of the reasons to be here, so it mustn't stop the scratch store opening.
            let database = try Database(url: files.database, schema: schema, role: .app)
            logger.warning("Opened a scratch store for this launch")
            return Opened(database: database, rebuilt: Set(StoreUnit.allCases), fallback: .scratch)

        } catch {
            report(error, "Scratch store failed to open, using an in-memory store", ["error": "\(error)"])
            return Opened(database: inMemoryStore(), rebuilt: Set(StoreUnit.allCases), fallback: .memory)
        }
    }

    /// How many launches in a row `unit` has failed to migrate in `owner`'s store.
    public func failedLaunches(of unit: StoreUnit, owner: PublicKey) -> Int {
        defaults.integer(forKey: Self.failureKey(unit, owner: owner))
    }

    // MARK: - After Opening -

    private func finishOpening(_ bootstrap: StoreBootstrap.Report, owner: PublicKey, files: StoreLocation.Files, legacyVersion: LegacyVersionFile) {
        for unit in StoreUnit.allCases {
            defaults.removeObject(forKey: Self.failureKey(unit, owner: owner))
        }

        for unit in bootstrap.unrecognized.sorted(by: { $0.rawValue < $1.rawValue }) {
            report(
                StoreError.unrecognizedShape(unit),
                "Store unit didn't match its baseline and was rebuilt",
                ["unit": unit.rawValue, "versionFile": legacyVersion.description]
            )
        }
        for unit in bootstrap.incompatible.sorted(by: { $0.rawValue < $1.rawValue }) {
            report(
                StoreError.incompatibleDowngrade(unit),
                "Store unit from a newer build was rebuilt",
                ["unit": unit.rawValue, "version": "\(bootstrap.versions[unit] ?? 0)"]
            )
        }

        updateLegacyVersionFile(files: files, versions: bootstrap.versions, legacyVersion: legacyVersion)
    }

    /// Keeps the version file that builds before `store_version` check in step with the units.
    ///
    /// Those builds delete the store unless the file holds their own number, so it holds that number
    /// while every unit is at version 1, and goes once any unit moves past what they can read.
    private func updateLegacyVersionFile(files: StoreLocation.Files, versions: [StoreUnit: Int], legacyVersion: LegacyVersionFile) {
        let readableByOlderBuilds = versions.values.allSatisfy { $0 == 1 }
        do {
            if readableByOlderBuilds {
                if legacyVersion.version != Database.schemaVersion {
                    try Database.setUserVersion(version: Database.schemaVersion, files: files)
                }
            } else if FileManager.default.fileExists(atPath: files.version.path) {
                try FileManager.default.removeItem(at: files.version)
            }
        } catch {
            logger.error("Legacy version file update failed", metadata: ["error": "\(error)"])
        }
    }

    // MARK: - Fallbacks -

    private func scratchFiles(of owner: PublicKey) -> StoreLocation.Files {
        StoreLocation(directory: scratchDirectory, legacyDirectory: scratchDirectory, isShared: false).files(owner: owner)
    }

    private func removeScratchStore(of owner: PublicKey) {
        do {
            try Database.deleteStore(files: scratchFiles(of: owner))
        } catch {
            logger.warning("Old scratch store couldn't be deleted", metadata: ["error": "\(error)"])
        }
    }

    private func inMemoryStore() -> Database {
        do {
            return try Database(inMemory: schema)
        } catch {
            // Nothing is left to fall back to: an in-memory open fails only when memory itself does.
            fatalError("In-memory store failed to open: \(error)")
        }
    }

    // MARK: - Failure Counter -

    private func recordFailedLaunch(of unit: StoreUnit, owner: PublicKey) -> Int {
        let failures = failedLaunches(of: unit, owner: owner) + 1
        defaults.set(failures, forKey: Self.failureKey(unit, owner: owner))
        return failures
    }

    private static func failureKey(_ unit: StoreUnit, owner: PublicKey) -> String {
        "store.failedLaunches.\(owner.base58).\(unit.rawValue)"
    }
}

// MARK: - Failure -

extension StoreOpener {

    /// What an error from opening the store means for the policy.
    ///
    /// Only an error from a step's or a rebuild's own statements names a unit, so only that can
    /// count toward rebuilding one; a held lock, a refused guard or a file that won't open can't.
    private enum Failure {
        case lockHeld
        case refused
        case unreadable
        case unopenable
        case unit(StoreUnit)

        init(_ error: any Error) {
            switch error {
            case is StoreWriteRefused:
                self = .refused
            case let failed as StoreBootstrap.UnitFailed:
                self = Self.sqlite(failed.underlying) ?? .unit(failed.unit)
            default:
                self = Self.sqlite(error) ?? .unopenable
            }
        }

        /// Lock and corruption codes mean the same thing wherever they surface; any other SQLite code depends on where.
        private static func sqlite(_ error: any Error) -> Failure? {
            guard let result = error as? SQLite.Result else {
                return nil
            }
            switch result.primaryCode {
            case SQLITE_BUSY, SQLITE_LOCKED, SQLITE_PROTOCOL:
                return .lockHeld
            case SQLITE_CORRUPT, SQLITE_NOTADB:
                return .unreadable
            default:
                return nil
            }
        }
    }

    /// The legacy whole-store version file, read once for logging and never used to decide anything.
    private struct LegacyVersionFile {

        /// The number in the file, when it holds one.
        let version: Int?

        /// The file's contents, or why they couldn't be read.
        let description: String

        init(reading url: URL, with read: (URL) throws -> String) {
            do {
                let contents = try read(url).trimmingCharacters(in: .whitespacesAndNewlines)
                version = Int(contents)
                description = contents
            } catch {
                version = nil
                description = "unreadable: \(error)"
            }
        }
    }
}
