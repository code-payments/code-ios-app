//
//  StoreMigration.swift
//  Code
//

import Foundation
import FlipcashCore
import SQLite

nonisolated private let logger = Logger(label: "flipcash.database.migration")

/// Moves an existing store out of the app's private Application Support directory and into the App
/// Group container, once, on the first launch of a build that knows about the shared location.
///
/// Two properties matter more than speed here. It has to survive being interrupted partway through —
/// the process can be killed between any two file operations — and a move that fails has to leave
/// the legacy store intact, because the app opens it in place and the next launch retries.
nonisolated public enum StoreMigration {

    public enum Outcome: Equatable {
        /// Nothing to do: no store in either location, or the two locations are the same directory.
        case notNeeded
        /// A store was already at the shared location. Any legacy remnants were swept.
        case alreadyMigrated
        /// A legacy store was checkpointed and moved.
        case migrated
        /// The move failed and the legacy store is where it was, so the caller opens it in place for
        /// this launch and the next launch retries the move.
        case failed(String)
    }

    /// Migrates the owner's store into `location.directory` if it is not already there.
    ///
    /// Never throws, and never deletes the legacy store unless a store already sits at the
    /// destination.
    public static func migrateIfNeeded(
        owner: PublicKey,
        location: StoreLocation,
        fileManager: FileManager = .default
    ) -> Outcome {
        let legacy = location.legacyFiles(owner: owner)
        let current = location.files(owner: owner)

        // The App Group container was unavailable, so `resolved` fell back and both sides name the
        // same paths. Moving a file onto itself fails; there is also nothing to move.
        guard current.database != legacy.database else {
            return .notNeeded
        }

        let destinationExists = fileManager.fileExists(atPath: current.database.path)
        let legacyExists = fileManager.fileExists(atPath: legacy.database.path)

        guard destinationExists || legacyExists else {
            return .notNeeded
        }

        if destinationExists {
            // Either a finished migration, a fresh install, or a device an older build left with a
            // store in both places. The destination store is authoritative in every case; the legacy
            // copy is stale from the moment the first write goes to the new one, so it is removed
            // rather than merged.
            sweep(legacy, fileManager: fileManager)
            return .alreadyMigrated
        }

        do {
            // Fold the write-ahead log into the main database file first. After this the store is a
            // single file, which is the only shape that survives a half-completed move: moving a
            // database and its `-wal` as two operations can leave the pair split across directories,
            // and SQLite reads that as a database with no log rather than as an error.
            //
            // The version file isn't carried across. The store records its own versions in
            // `store_version`, and the bootstrap rewrites the file beside wherever it opens.
            try checkpoint(at: legacy.database)
            try fileManager.moveItem(at: legacy.database, to: current.database)
        } catch {
            if !fileManager.fileExists(atPath: legacy.database.path),
               fileManager.fileExists(atPath: current.database.path) {
                // A move across volumes deletes the source last, so a failure after that point
                // leaves the destination holding the only copy.
                logger.error("Store migration reported a failure after the move landed", metadata: ["error": "\(error)"])
                sweep(legacy, fileManager: fileManager)
                return .migrated
            }

            // A move across volumes copies before it deletes, so a failure can leave part of a
            // database at the destination. Nothing else could have created one: the destination was
            // empty on entry and the extension never creates a store.
            removePartialDestination(current, fileManager: fileManager)

            logger.error("Store migration failed", metadata: ["error": "\(error)"])
            return .failed("\(error)")
        }

        sweep(legacy, fileManager: fileManager)
        return .migrated
    }

    // MARK: - Steps -

    /// Runs a truncating checkpoint against the legacy store and closes it again.
    ///
    /// The connection is scoped to this function on purpose: SQLite.swift releases its handle from
    /// `deinit`, so the store is only closed — and therefore only safe to move — once this returns.
    private static func checkpoint(at url: URL) throws {
        let connection = try Connection(url.path)
        connection.busyTimeout = 2
        try connection.run("PRAGMA wal_checkpoint(TRUNCATE);")
    }

    /// Removes what the legacy location has left over. Best-effort by design: the store has already
    /// moved, so a file that cannot be deleted costs disk space rather than correctness.
    ///
    /// The `-wal` and `-shm` are not moved. The checkpoint folded the log into the database, and
    /// `-shm` is scratch that SQLite rebuilds, so carrying either across would only risk pairing a
    /// stale log with a migrated database.
    private static func sweep(_ legacy: StoreLocation.Files, fileManager: FileManager) {
        for url in [legacy.database, legacy.wal, legacy.shm, legacy.version] {
            try? fileManager.removeItem(at: url)
        }
    }

    private static func removePartialDestination(_ current: StoreLocation.Files, fileManager: FileManager) {
        for url in [current.database, current.wal, current.shm] {
            try? fileManager.removeItem(at: url)
        }
    }
}
