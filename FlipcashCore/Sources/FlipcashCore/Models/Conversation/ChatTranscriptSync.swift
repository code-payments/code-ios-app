//
//  ChatTranscriptSync.swift
//  FlipcashCore
//

import Foundation

/// What a chat's transcript fetches when it opens, resumes or reconnects, and how a newest page
/// seats over stored history. The shared `chat_open_sync` test vector pins both; Android applies
/// the same rules.
public enum ChatTranscriptSync {

    /// What asked for the sync.
    public enum Trigger: String, Sendable {
        case open
        case resume
        case reconnect
    }

    /// The message fetch a sync makes.
    public enum Call: Equatable, Sendable {
        /// `GetMessages` with no cursor, for a chat never loaded.
        case newestPage
        /// `GetDelta` from the stored cursor.
        case delta(after: UInt64)
        /// No fetch: the stored transcript reaches the held head.
        case none
    }

    /// The message fetch, and whether reactions on the stored messages are fetched after it.
    public struct Plan: Equatable, Sendable {
        public let call: Call
        /// False for a newest page, whose messages carry their reactions as of the read.
        public let refreshesReactions: Bool

        public init(call: Call, refreshesReactions: Bool) {
            self.call = call
            self.refreshesReactions = refreshesReactions
        }
    }

    /// The plan for a chat whose stored event-log cursor is `cursor` (0 when never loaded) and whose
    /// latest event sequence, as held from the feed or stream, is `feedHead` (nil when not known).
    /// A cursor above 0 never gets a newest page, which could land over a gap the cursor would then
    /// skip; only an open with a known head at or below the cursor skips the fetch.
    public static func plan(trigger: Trigger, cursor: UInt64, feedHead: UInt64?) -> Plan {
        guard cursor > 0 else {
            return Plan(call: .newestPage, refreshesReactions: false)
        }
        switch trigger {
        case .open:
            if let feedHead, feedHead <= cursor {
                return Plan(call: .none, refreshesReactions: true)
            }
            return Plan(call: .delta(after: cursor), refreshesReactions: true)
        case .resume, .reconnect:
            // The held head can be stale after time away, so these always ask the server.
            return Plan(call: .delta(after: cursor), refreshesReactions: true)
        }
    }

    /// Message ids missing between stored history and a newest page; both bounds are exclusive.
    public struct Gap: Equatable, Sendable {
        public let after: UInt64
        public let before: UInt64

        public init(after: UInt64, before: UInt64) {
            self.after = after
            self.before = before
        }
    }

    /// Where a newest page leaves stored history and the cursor.
    public struct Seat: Equatable, Sendable {
        /// Nil when the page joins the stored rows, or nothing is stored.
        public let gap: Gap?
        /// Never below the cursor held before the page.
        public let cursor: UInt64

        public init(gap: Gap?, cursor: UInt64) {
            self.gap = gap
            self.cursor = cursor
        }
    }

    /// Seats a newest page whose ids run from `pageOldest` up, with event-log head `pageHead`, over
    /// stored history whose newest id is `storedNewest` and a held `cursor`. The gap is recorded
    /// before the cursor moves, so the missing ids stay reachable by paging back.
    public static func seat(storedNewest: UInt64?, pageOldest: UInt64, pageHead: UInt64, cursor: UInt64) -> Seat {
        Seat(gap: gap(storedNewest: storedNewest, pageOldest: pageOldest), cursor: max(cursor, pageHead))
    }

    /// The ids missing between stored history whose newest id is `storedNewest` and a page starting
    /// at `pageOldest`, or nil when they join. Message ids are gapless within a chat, so a page
    /// starting at `storedNewest + 1` leaves no gap.
    public static func gap(storedNewest: UInt64?, pageOldest: UInt64) -> Gap? {
        guard let storedNewest, pageOldest > storedNewest, pageOldest - storedNewest > 1 else { return nil }
        return Gap(after: storedNewest, before: pageOldest)
    }

    /// A stored message as ``storedNewest(rows:heldCursor:pageOldest:)`` reads it.
    public struct StoredRow: Equatable, Sendable {
        public let id: UInt64
        /// 0 when the row carries none.
        public let eventSequence: UInt64

        public init(id: UInt64, eventSequence: UInt64) {
            self.id = id
            self.eventSequence = eventSequence
        }
    }

    /// The `storedNewest` that ``gap(storedNewest:pageOldest:)`` takes for a newest page starting at
    /// `pageOldest`: the newest row below the page that `heldCursor`, the cursor the rows were
    /// written under, reaches. A row past that cursor or with no event sequence (a feed preview, a
    /// send not yet echoed) can sit over ids never fetched, so it bounds nothing. 0 when only such
    /// rows sit below the page, so the gap runs to the start of history; nil when no row does.
    public static func storedNewest(rows: some Sequence<StoredRow>, heldCursor: UInt64, pageOldest: UInt64) -> UInt64? {
        var anyBelow = false
        var newestHeld: UInt64?
        for row in rows where row.id < pageOldest {
            anyBelow = true
            if row.eventSequence > 0, row.eventSequence <= heldCursor {
                newestHeld = max(newestHeld ?? 0, row.id)
            }
        }
        return newestHeld ?? (anyBelow ? 0 : nil)
    }
}
