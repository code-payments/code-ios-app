//
//  Database+TestSupport.swift
//  FlipcashTests
//

import Foundation
import FlipcashStore
import SQLite
@testable import Flipcash

extension Database {
    /// Holds the read connection until the returned closure runs, so a read started meanwhile, such as
    /// `loadConversationCache()`, waits behind it. Nothing on the main actor may read while it's held.
    func holdReads() async -> @Sendable () -> Void {
        let gate = DispatchSemaphore(value: 0)
        await withCheckedContinuation { (held: CheckedContinuation<Void, Never>) in
            Thread.detachNewThread {
                var didHold = false
                do {
                    // A connection runs a transaction on its own serial queue, which every read on it shares.
                    try self.reader.transaction {
                        didHold = true
                        held.resume()
                        _ = gate.wait(timeout: .now() + 30)
                    }
                } catch {
                    if !didHold { held.resume() }
                }
            }
        }
        return { gate.signal() }
    }

    /// Build a fresh SQLite-backed `Database` rooted in `NSTemporaryDirectory()`
    /// with a unique filename. Callers are responsible for calling
    /// ``removeTemp(at:)`` in a `defer` to clean up the `.sqlite` / `-wal` /
    /// `-shm` files; the database also removes them when deallocated.
    static func makeTemp(writeGuard: any StoreWriteGuard = .none) throws -> (database: Database, url: URL) {
        let url = URL(fileURLWithPath: NSTemporaryDirectory())
            .appendingPathComponent("test-\(UUID().uuidString).sqlite")
        return (try TempDatabase(tempURL: url, writeGuard: writeGuard), url)
    }

    /// Removes the temp database file and its SQLite WAL/SHM sidecars.
    static func removeTemp(at url: URL) {
        let manager = FileManager.default
        let paths: [URL] = [
            url,
            URL(fileURLWithPath: url.path + "-wal"),
            URL(fileURLWithPath: url.path + "-shm"),
        ]
        for path in paths where manager.fileExists(atPath: path.path) {
            try? manager.removeItem(at: path)
        }
    }
}

/// Temp database that removes its on-disk files when deallocated, covering
/// callers that cannot scope a `defer` around the database's lifetime.
nonisolated private final class TempDatabase: Database {

    private let url: URL

    init(tempURL: URL, writeGuard: any StoreWriteGuard) throws {
        self.url = tempURL
        try super.init(url: tempURL, writeGuard: writeGuard)
    }

    deinit {
        Database.removeTemp(at: url)
    }
}
