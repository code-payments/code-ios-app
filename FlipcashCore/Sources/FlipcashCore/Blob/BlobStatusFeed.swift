//
//  BlobStatusFeed.swift
//  FlipcashCore
//

import Foundation
import Synchronization

/// Hands blob status updates from the event stream to whoever is waiting on that blob.
///
/// Waits are keyed by owner as well as blob, so an update from one account's stream never reaches
/// another account's wait.
final class BlobStatusFeed: Sendable {

    /// One registered wait on a blob's status.
    struct Watch: Sendable {
        /// The blob's states as the stream reports them, in arrival order.
        let updates: AsyncStream<BlobState>
        fileprivate let id: UUID
        fileprivate let key: Key
    }

    fileprivate struct Key: Hashable, Sendable {
        let owner: PublicKey
        let blobID: BlobID
    }

    private let watchers = Mutex<[Key: [UUID: AsyncStream<BlobState>.Continuation]]>([:])

    init() {}

    /// Starts collecting updates for `blobID` under `owner`; pair every call with ``end(_:)``.
    func watch(_ blobID: BlobID, owner: PublicKey) -> Watch {
        let (stream, continuation) = AsyncStream<BlobState>.makeStream()
        let key = Key(owner: owner, blobID: blobID)
        let id = UUID()
        watchers.withLock { $0[key, default: [:]][id] = continuation }
        return Watch(updates: stream, id: id, key: key)
    }

    /// Stops a watch and finishes its stream.
    func end(_ watch: Watch) {
        let continuation = watchers.withLock { watchers -> AsyncStream<BlobState>.Continuation? in
            let removed = watchers[watch.key]?.removeValue(forKey: watch.id)
            if watchers[watch.key]?.isEmpty == true {
                watchers[watch.key] = nil
            }
            return removed
        }
        continuation?.finish()
    }

    /// Passes `update` to every watch on its blob under `owner`, and reports whether any heard it.
    @discardableResult
    func deliver(_ update: BlobStatusUpdate, owner: PublicKey) -> Bool {
        let continuations = watchers.withLock {
            $0[Key(owner: owner, blobID: update.blobID)].map { Array($0.values) } ?? []
        }
        for continuation in continuations {
            continuation.yield(update.state)
        }
        return !continuations.isEmpty
    }
}
