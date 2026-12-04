//
//  UnreadReadMemo.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashCore

/// The SQLite reads behind each chat's unread state, each kept until the `messageRevision` it was
/// read at changes or the main run-loop turn ends, so one SwiftUI update reads a chat once.
///
/// Not observable: a caller reads `messageRevision` itself, so a view observes the same values
/// with or without the memo.
@MainActor
final class UnreadReadMemo {

    /// The messages of a chat that its share payments to someone else are counted over: after
    /// `after`, through `through`.
    struct Range: Hashable {
        let conversationID: ConversationID
        let after: MessageID
        let through: MessageID
    }

    private struct Reads {
        var newest: [ConversationID: ConversationMessage?] = [:]
        var sharePaymentsToOthers: [Range: Int] = [:]
        var storedUnreadSeq: [ReadWatermarkStamps.Key: UInt64?] = [:]
    }

    /// The `messageRevision` the kept reads were made at; nil while none are kept.
    private var revision: Int?
    private var reads = Reads()

    /// The newest message of `conversationID` that counts as unread, from `read` unless kept.
    func newest(
        in conversationID: ConversationID,
        revision: Int,
        read: () throws -> ConversationMessage?
    ) throws -> ConversationMessage? {
        try value(\.newest, conversationID, revision: revision, read: read)
    }

    /// The share payments to someone else over `range`, from `read` unless kept.
    func sharePaymentsToOthers(over range: Range, revision: Int, read: () throws -> Int) throws -> Int {
        try value(\.sharePaymentsToOthers, range, revision: revision, read: read)
    }

    /// The `unreadSeq` of the stored message at `key`, from `read` unless kept.
    func storedUnreadSeq(of key: ReadWatermarkStamps.Key, revision: Int, read: () throws -> UInt64?) throws -> UInt64? {
        try value(\.storedUnreadSeq, key, revision: revision, read: read)
    }

    /// A failed read is passed on and not kept, so the next ask tries again.
    private func value<Key: Hashable, Value>(
        _ table: WritableKeyPath<Reads, [Key: Value]>,
        _ key: Key,
        revision: Int,
        read: () throws -> Value
    ) throws -> Value {
        if self.revision != revision {
            if self.revision == nil {
                // The first read this turn: drop every read once the turn ends.
                DispatchQueue.main.async { [weak self] in self?.empty() }
            }
            self.revision = revision
            reads = Reads()
        }
        if let kept = reads[keyPath: table][key] { return kept }
        let value = try read()
        reads[keyPath: table][key] = value
        return value
    }

    private func empty() {
        revision = nil
        reads = Reads()
    }
}
