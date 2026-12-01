//
//  UnreadCount.swift
//  FlipcashCore
//

import Foundation

/// A READ pointer and the `unreadSeq` of the message it points at, which merge as one state
/// (`messaging.v1.Pointer.unread_seq`).
public struct ReadPointerState: Hashable, Sendable {
    /// The message the pointer has read through.
    public var value: MessageID
    /// `nil` when the pointer carries no `unreadSeq`, which is not the same as zero.
    public var unreadSeq: UInt64?

    /// A pointer at `value`, carrying `unreadSeq` when the server recorded one.
    public init(value: MessageID, unreadSeq: UInt64? = nil) {
        self.value = value
        self.unreadSeq = unreadSeq
    }

    /// `copy` laid over `held`: a higher copy replaces both fields, clearing `unreadSeq` when it
    /// carries none; a copy at the same message only fills a missing `unreadSeq`; a lower copy is
    /// ignored whole. A local advance merges the same way.
    public static func merged(_ copy: ReadPointerState, over held: ReadPointerState?) -> ReadPointerState {
        guard let held, copy.value <= held.value else { return copy }
        // Goes past the proto comment, which ignores any copy that isn't higher, so stores written
        // before the field existed pick it up without waiting for the pointer to move.
        if copy.value == held.value, held.unreadSeq == nil {
            return copy
        }
        return held
    }
}

/// The unread-count rule that applies to a chat, numbered as the shared `unread_count` test vector
/// numbers them. Android applies the same rules.
public enum UnreadCountRule: Int, Sendable {
    /// No READ pointer: the count is the latest message's `unreadSeq`.
    case noPointer = 1
    /// The pointer is at or past the latest message: nothing is unread.
    case caughtUp = 2
    /// The pointer carries its message's `unreadSeq`.
    case pointerStamp = 3
    /// The pointer carries no `unreadSeq`, so its message's has to be looked up.
    case messageStamp = 4

    /// The rule for a chat whose latest message is `latestID`, read up to `pointer`.
    public init(latestID: MessageID, pointer: ReadPointerState?) {
        guard let pointer else {
            self = .noPointer
            return
        }
        if pointer.value >= latestID {
            self = .caughtUp
        } else if pointer.unreadSeq != nil {
            self = .pointerStamp
        } else {
            self = .messageStamp
        }
    }

    /// The unread count of a chat whose latest message is `latestID` stamped `latestUnreadSeq`,
    /// read up to `pointer`. Never below zero. `stampAt` is asked only under ``messageStamp``, and a
    /// nil from it makes the count nil.
    public static func count(
        latestID: MessageID,
        latestUnreadSeq: UInt64,
        pointer: ReadPointerState?,
        stampAt: (MessageID) -> UInt64?
    ) -> UInt64? {
        guard let pointer else { return latestUnreadSeq }
        guard pointer.value < latestID else { return 0 }
        guard let readSeq = pointer.unreadSeq ?? stampAt(pointer.value) else { return nil }
        // A latest message older than the pointer's own stamp is stale, not negative.
        return latestUnreadSeq > readSeq ? latestUnreadSeq - readSeq : 0
    }
}
