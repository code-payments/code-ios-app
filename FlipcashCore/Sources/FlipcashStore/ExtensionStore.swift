//
//  ExtensionStore.swift
//  FlipcashStore
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashCore
import SQLite
// For `SQLITE_BUSY` and `SQLITE_PROTOCOL`. SQLite.swift re-exports the connection API but not the result codes.
import SQLite3

nonisolated private let logger = Logger(label: "flipcash.database.extension")

/// A bounded open-write-close cycle over the shared store, for callers that are not the app.
///
/// The app opens the store once at login and keeps it open. An extension cannot: it is woken for a
/// few seconds and then suspended, and a process suspended while holding a lock on App Group storage
/// is the case iOS terminates with `0xdead10cc`. So every write from outside the app opens the store,
/// writes, checkpoints, and closes within one call.
///
/// The two guards in front of that cycle matter more than the cycle itself, and neither is a
/// nicety — see ``perform(owner:units:location:fileManager:schema:_:)``.
nonisolated public enum ExtensionStore {

    public enum Outcome: Equatable {
        /// The body ran and the store was checkpointed and closed.
        case wrote
        /// No store at the shared location. Nothing was created.
        case noStore
        /// `unit`, one the body named, is not at a version this build reads and writes. Nothing ran.
        case versionMismatch(unit: StoreUnit)
        /// Another connection held the store's locks for longer than SQLite would wait.
        case busy
        case failed(String)
    }

    /// Opens the owner's store, runs `body` against it if every unit in `units` is usable, then checkpoints and closes.
    ///
    /// Returns rather than throws. Every outcome here is one the caller answers by doing nothing —
    /// a notification extension has no way to surface a store problem to the user, and no reason to
    /// fail delivery over one.
    ///
    /// **This never creates a store.** `Database.init` would happily create one, and an empty store
    /// appearing at the shared path before the app has migrated is data loss, not an inconvenience:
    /// `StoreMigration` reads an existing destination as a finished migration and deletes the legacy
    /// store, so the user's history would go with it. The existence check is what prevents that.
    ///
    /// **It also never writes into a unit it does not match.** `units` names every unit `body`
    /// reads or writes. The bootstrap runs in the extension role, which adopts a durable unit whose
    /// tables match its baseline and runs its pending `.schema` steps, but never drops or creates a
    /// unit's tables: rebuilding belongs to the app. Any named unit still unusable after that
    /// returns ``Outcome/versionMismatch(unit:)`` without running `body`.
    @discardableResult
    public static func perform(
        owner: PublicKey,
        units: Set<StoreUnit>,
        location: StoreLocation = .resolved(),
        fileManager: FileManager = .default,
        schema: StoreSchema = .current,
        _ body: (Database) throws -> Void
    ) -> Outcome {
        let files = location.files(owner: owner)

        guard fileManager.fileExists(atPath: files.database.path) else {
            return .noStore
        }

        do {
            let database = try Database(url: files.database, schema: schema, role: .appExtension(units: units))
            // Checkpoints and drops both connections. Runs even when `body` throws: a store left
            // open is the thing this type exists to avoid.
            defer { try? database.close() }

            let available = database.bootstrap.available
            if let unit = StoreUnit.allCases.first(where: { units.contains($0) && !available.contains($0) }) {
                logger.info("Extension store unit unavailable", metadata: [
                    "unit": "\(unit.rawValue)",
                    "recorded": "\(database.bootstrap.versions[unit].map(String.init) ?? "none")",
                    "current": "\(schema.version(of: unit))",
                ])
                return .versionMismatch(unit: unit)
            }

            try body(database)
            return .wrote

        } catch let error where Self.isLockContention(error) {
            // The app holds the store's locks. Giving up is correct — whatever this write was carrying,
            // the app is in a better position to fetch it than the extension is to wait for it.
            return .busy

        } catch {
            logger.error("Extension store write failed", metadata: ["error": "\(error)"])
            return .failed("\(error)")
        }
    }

    /// Whether `error` is SQLite giving up on a held lock, including one a bootstrap step hit.
    private static func isLockContention(_ error: any Error) -> Bool {
        switch error {
        case let result as SQLite.Result:
            result.isLockContention
        case let failed as StoreBootstrap.UnitFailed:
            isLockContention(failed.underlying)
        default:
            false
        }
    }
}

extension SQLite.Result {

    /// Whether SQLite gave up because another connection held the store's locks.
    ///
    /// That is `SQLITE_BUSY` once the busy timeout runs out, or `SQLITE_PROTOCOL` when a WAL read
    /// loses the lock race for about 10 seconds, a retry loop the busy timeout does not bound.
    /// Extended codes carry the primary code in their low byte, so one mask covers both shapes.
    var isLockContention: Bool {
        [SQLITE_BUSY, SQLITE_PROTOCOL].contains(primaryCode)
    }

    /// The primary result code, with any extended code's upper bytes masked off.
    var primaryCode: Int32 {
        let code: Int32 = switch self {
        case .error(_, let code, _): code
        case .extendedError(_, let extendedCode, _): extendedCode
        }
        return code & 0xFF
    }
}

// MARK: - Display Currency -

extension ExtensionStore {

    /// The Money tab selection with the rates the app last stored, so an extension shows amounts
    /// the way the app does. `nil` before the app has recorded a selection; with no readable rates,
    /// every amount shows as it moved.
    public static func displayCurrency(
        owner: PublicKey,
        location: StoreLocation = .resolved(),
        fileManager: FileManager = .default
    ) -> DisplayCurrency? {
        guard let currency = DisplayCurrency.sharedSelection else { return nil }
        var rates: [Rate] = []
        perform(owner: owner, units: [.rates], location: location, fileManager: fileManager) { database in
            rates = try database.getRates()
        }
        return DisplayCurrency(currency: currency, rates: rates)
    }
}
