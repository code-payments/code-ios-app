//
//  DatabaseStore.swift
//  Flipcash
//

import Foundation
import FlipcashCore
import FlipcashStore

private let logger = Logger(label: "flipcash.database-store")

/// Opens one ``Database`` per owner and hands back that same instance on every later request.
///
/// `SessionAuthenticator` builds a fresh `SessionContainer` on each login, and a logout that is
/// followed by a login in the same process used to open a second `Database` on the same file. Both
/// stayed alive — the old session's controllers hold their `Database` until they are released — so
/// two connections competed for the write lock and the loser reported SQLITE_BUSY (Bugsnag
/// 6a4fde3). Caching by owner means the second login reuses the first connection instead.
///
/// Entries are never evicted. One `Database` per account per process is bounded by how many
/// accounts a person signs into before backgrounding the app, and dropping an entry would
/// reintroduce exactly the second connection this exists to prevent.
final class DatabaseStore {

    private var databases: [PublicKey: Database] = [:]

    /// The units each owner's store came back without, until a session takes them.
    private var rebuiltUnits: [PublicKey: Set<StoreUnit>] = [:]

    /// Shared by every store this opens, so concurrent writes to two accounts' stores hold one
    /// background-task assertion between them.
    private let writeGuard = BackgroundStoreWriteGuard()

    private let opener: StoreOpener
    private let resolveLocation: () -> StoreLocation
    private let fileManager: FileManager

    init(
        opener: StoreOpener = StoreOpener(report: { error, reason, metadata in
            ErrorReporting.captureError(error, reason: reason, metadata: metadata)
        }),
        resolveLocation: @escaping () -> StoreLocation = { StoreLocation.resolved() },
        fileManager: FileManager = .default
    ) {
        self.opener = opener
        self.resolveLocation = resolveLocation
        self.fileManager = fileManager
    }

    /// The owner's `Database`, opened on first use: resolves the store location, migrates a legacy
    /// store into the App Group container, and brings each unit to this build's version.
    ///
    /// Never fails: a store that can't be opened is replaced by an empty one for this launch.
    func database(for owner: PublicKey) -> Database {
        if let database = databases[owner] {
            return database
        }

        let opened = open(owner)
        databases[owner] = opened.database
        rebuiltUnits[owner] = opened.rebuilt
        return opened.database
    }

    /// The units whose rows opening the owner's store discarded, handed out once.
    ///
    /// The first session after the open takes them. A later login in the same process reuses the
    /// open store, whose rebuilt units the earlier session has refilled by then, so it gets none.
    func takeRebuiltUnits(for owner: PublicKey) -> Set<StoreUnit> {
        rebuiltUnits.removeValue(forKey: owner) ?? []
    }

    private func open(_ owner: PublicKey) -> StoreOpener.Opened {

        // Resolved once. Two calls could in principle disagree — the container lookup is a
        // system call, not a constant — and a migration that reads one directory while the
        // store opens from another is the failure this avoids.
        let location = resolveLocation()
        var files = location.files(owner: owner)

        if !location.isShared {
            // The store still works; the notification extension cannot see it, so anything the
            // extension prefetches is invisible to the app until this is fixed. That is an
            // entitlement or provisioning problem, and it is silent without this.
            ErrorReporting.captureError(
                OpenError.appGroupUnavailable,
                reason: "App Group container unavailable, database fell back to Application Support"
            )
        }

        do {
            try createStoreDirectoryIfNeeded(at: location.directory)
        } catch {
            ErrorReporting.captureError(error, reason: "Store directory couldn't be created, using a scratch store")
            return opener.fallback(for: owner)
        }

        switch StoreMigration.migrateIfNeeded(owner: owner, location: location, fileManager: fileManager) {
        case .notNeeded, .alreadyMigrated:
            break
        case .migrated:
            logger.info("Migrated the database into the App Group container.")
        case .failed(let description):
            // The legacy store is untouched, so this launch opens it where it is and keeps its rows.
            // The extension can't see it there until the next launch's retry moves it, which is
            // the same state as an unavailable App Group container.
            files = location.legacyFiles(owner: owner)
            ErrorReporting.captureError(
                OpenError.migrationFailed(description),
                reason: "Database migration to the App Group container failed, opening the store in place"
            )
        }

        return opener.open(owner: owner, files: files, writeGuard: writeGuard)
    }

    /// Creates the store's directory when it is missing.
    ///
    /// `withIntermediateDirectories: true` where the old Application Support version passed
    /// `false`: the App Group container root already exists once it resolves, so the call is
    /// usually a no-op, and `true` also makes it succeed rather than throw in that case.
    private func createStoreDirectoryIfNeeded(at directory: URL) throws {
        if !FileManager.default.fileExists(atPath: directory.path) {
            try FileManager.default.createDirectory(
                at: directory,
                withIntermediateDirectories: true
            )
        }
    }

    private enum OpenError: Error {
        case appGroupUnavailable
        case migrationFailed(String)
    }
}
