//
//  Database+Conversations.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashCore
import SQLite

nonisolated extension Database {

    // MARK: - Get -

    /// Async wrapper that runs the synchronous cache reads off the caller's
    /// actor so session start never blocks the main thread on row decoding.
    public func loadConversationCache() async throws -> (conversations: [Conversation], cursors: [ConversationID: UInt64], joinedGroups: Set<ConversationID>) {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let conversations = try self.getConversations()
                    let cursors = try self.getCatchupCursors()
                    let joinedGroups = try self.getGroupMemberships()
                    continuation.resume(returning: (conversations, cursors, joinedGroups))
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    /// The group chats the signed-in user has joined, as last recorded. Seeded into the store at
    /// hydrate time so a member isn't shown their own chat gated until the group feed lands — or for
    /// the whole session, offline.
    public func getGroupMemberships() throws -> Set<ConversationID> {
        let g = GroupMembershipTable()
        return Set(try reader.prepareRowIterator(g.table).map { ConversationID(data: $0[g.conversationId]) })
    }

    /// The persisted per-conversation event-log catch-up frontier (`GetDelta.after_sequence`), omitting
    /// conversations with no cursor yet.
    public func getCatchupCursors() throws -> [ConversationID: UInt64] {
        let c = ConversationTable()
        let rows = try reader.prepareRowIterator(c.table).map { row in
            (id: ConversationID(data: row[c.id]), cursor: row[c.catchupCursor])
        }
        return rows.reduce(into: [:]) { result, row in
            if let cursor = row.cursor { result[row.id] = cursor }
        }
    }

    /// The persisted catch-up cursor for one conversation (0 when none) — used to re-seat the in-memory
    /// cursor after a failed message persist so recovery refetches, rather than skips, the window.
    public func catchupCursor(conversationID: ConversationID) throws -> UInt64 {
        let c = ConversationTable()
        return (try reader.pluck(c.table.filter(c.id == conversationID.data))).flatMap { $0[c.catchupCursor] } ?? 0
    }

    /// The cached DM feed, most-recent activity first, with members and the
    /// newest stored message as the `lastMessage` preview.
    public func getConversations() throws -> [Conversation] {
        let c = ConversationTable()
        let m = ConversationMemberTable()

        let memberRows = try reader.prepareRowIterator(m.table).map { row in
            (conversationId: row[m.conversationId], member: conversationMember(from: row))
        }
        var membersByConversation: [Data: [ConversationMember]] = [:]
        for row in memberRows {
            membersByConversation[row.conversationId, default: []].append(row.member)
        }

        let rows = try reader.prepareRowIterator(c.table.order(c.lastActivity.desc))
        return try rows.map { row in
            try conversation(from: row, members: membersByConversation[row[c.id]] ?? [])
        }
    }

    /// The stored copy of one conversation, as ``getConversations()`` loads it, or nil when it isn't stored.
    public func conversation(withID id: ConversationID) throws -> Conversation? {
        let c = ConversationTable()
        let m = ConversationMemberTable()
        guard let row = try reader.pluck(c.table.filter(c.id == id.data)) else { return nil }
        let members = try reader.prepareRowIterator(m.table.filter(m.conversationId == id.data)).map { row in
            conversationMember(from: row)
        }
        return try conversation(from: row, members: members)
    }

    /// The newest stored non-deleted message for a conversation, or nil when none is cached. Tombstones
    /// (`kind == 2`) are skipped so the feed preview shows the newest *visible* message rather than a
    /// blank row for a deleted last message.
    public func latestMessage(conversationID: ConversationID) throws -> ConversationMessage? {
        try latestMessage(conversationId: conversationID.data)
    }

    private func latestMessage(conversationId: Data) throws -> ConversationMessage? {
        let m = ConversationMessageTable()
        guard let row = try reader.pluck(
            m.table.filter(m.conversationId == conversationId && Self.hasContent(m)).order(m.id.desc)
        ) else {
            return nil
        }
        return conversationMessage(from: row)
    }

    /// Rows a chat row can draw: neither a tombstone, an encrypted row still waiting on the peer's
    /// key, nor a blank system message.
    private static func hasContent(_ m: ConversationMessageTable) -> Expression<Bool?> {
        m.kind != 2
            && (m.kind != 3 || m.decryptFailure != nil)
            && (m.kind != 6 || m.text != "")
    }

    /// The newest stored message id (tombstones included) — the mark-read / receive-buzz anchor.
    public func newestMessageID(conversationID: ConversationID) throws -> MessageID? {
        let m = ConversationMessageTable()
        return try reader.pluck(
            m.table.filter(m.conversationId == conversationID.data).order(m.id.desc)
        ).map { MessageID(value: $0[m.id]) }
    }

    /// The newest stored message (tombstones included). Unlike ``latestMessage(conversationID:)``, a
    /// delete of the newest message does not regress this value to the previous row — it returns the
    /// tombstone itself — so identity-keyed triggers (receive buzz, mark-read) don't misfire on deletes.
    public func newestMessage(conversationID: ConversationID) throws -> ConversationMessage? {
        let m = ConversationMessageTable()
        guard let row = try reader.pluck(
            m.table.filter(m.conversationId == conversationID.data).order(m.id.desc)
        ) else {
            return nil
        }
        return conversationMessage(from: row)
    }

    /// Whether a specific message id is already persisted — the "is this a fresh echo?" gate for the
    /// optimistic-send reconcile, replacing the in-memory existence check.
    public func messageExists(id: MessageID, conversationID: ConversationID) throws -> Bool {
        let m = ConversationMessageTable()
        return try reader.scalar(m.table.filter(m.conversationId == conversationID.data && m.id == id.value).count) > 0
    }

    /// The stored copy of one message, or `nil` if it is not in the local database. Mutations read
    /// through this rather than the display window, because `expected_event_sequence` must come
    /// from server truth, never from an optimistic overlay.
    public func message(id: MessageID, conversationID: ConversationID) throws -> ConversationMessage? {
        let m = ConversationMessageTable()
        let query = m.table.filter(m.conversationId == conversationID.data && m.id == id.value).limit(1)

        guard let row = try reader.pluck(query) else { return nil }
        return conversationMessage(from: row)
    }

    /// All cached messages for a conversation, oldest first.
    public func getConversationMessages(conversationID: ConversationID) throws -> [ConversationMessage] {
        let m = ConversationMessageTable()
        let rows = try reader.prepareRowIterator(
            m.table.filter(m.conversationId == conversationID.data).order(m.id.asc)
        )
        return try rows.map { conversationMessage(from: $0) }.compactMap { $0 }
    }

    /// A bounded window of a conversation's messages, oldest-first: the newest `limit` when `before` is
    /// nil, otherwise the `limit` messages immediately older than `before`. Stops at a history gap.
    /// Index-backed by the composite `(conversationId, id)` primary key — no scan, no sort.
    public func messagesWindow(conversationID: ConversationID, before: MessageID? = nil, limit: Int) throws -> [ConversationMessage] {
        let m = ConversationMessageTable()
        var query = m.table.filter(m.conversationId == conversationID.data && m.id >= (try historyFloor(conversationID)))
        if let before {
            query = query.filter(m.id < before.value)
        }
        let rows = try reader.prepareRowIterator(query.order(m.id.desc).limit(limit))
        return Array(try rows.map { conversationMessage(from: $0) }.compactMap { $0 }.reversed())
    }

    /// The oldest id among the newest `limit` stored rows — the lower bound of
    /// ``messagesWindow(conversationID:before:limit:)`` with no `before` — or nil when the conversation
    /// stores fewer than `limit` rows. One index seek, no decode.
    public func newestWindowFloor(conversationID: ConversationID, limit: Int) throws -> UInt64? {
        guard limit > 0 else { return nil }
        let m = ConversationMessageTable()
        let query = m.table.select(m.id)
            .filter(m.conversationId == conversationID.data)
            .order(m.id.desc)
            .limit(1, offset: limit - 1)
        return try reader.pluck(query)?[m.id]
    }

    /// The stored messages among `ids`, oldest-first. An id that isn't stored, or whose row doesn't
    /// decode, is absent — as it would be from a window read.
    public func messages(conversationID: ConversationID, ids: [MessageID]) throws -> [ConversationMessage] {
        let m = ConversationMessageTable()
        let unique = Array(Set(ids.map(\.value)))
        var messages: [ConversationMessage] = []
        // Chunked to stay under SQLite's bound-variable limit.
        for start in stride(from: 0, to: unique.count, by: 500) {
            let chunk = Array(unique[start..<min(start + 500, unique.count)])
            let rows = try reader.prepareRowIterator(
                m.table.filter(m.conversationId == conversationID.data && chunk.contains(m.id))
            )
            messages += try rows.map { conversationMessage(from: $0) }.compactMap { $0 }
        }
        return messages.sorted { $0.id.value < $1.id.value }
    }

    /// Every message from `startID` (inclusive) to the newest, oldest-first — the id-anchored window.
    /// Anchoring by id means an arriving message grows the window at the tail instead of sliding the
    /// oldest revealed row out from under a reader who has scrolled up. Stops at a history gap.
    public func messages(conversationID: ConversationID, from startID: UInt64) throws -> [ConversationMessage] {
        let m = ConversationMessageTable()
        let floor = max(startID, try historyFloor(conversationID))
        let rows = try reader.prepareRowIterator(
            m.table.filter(m.conversationId == conversationID.data && m.id >= floor).order(m.id.asc)
        )
        return try rows.map { conversationMessage(from: $0) }.compactMap { $0 }
    }

    /// Every stored message dated at or after `since`, oldest-first by id, whatever wrote it.
    public func messages(conversationID: ConversationID, since: Date) throws -> [ConversationMessage] {
        let m = ConversationMessageTable()
        let rows = try reader.prepareRowIterator(
            m.table.filter(m.conversationId == conversationID.data && m.date >= since.timeIntervalSinceReferenceDate).order(m.id.asc)
        )
        return try rows.map { conversationMessage(from: $0) }.compactMap { $0 }
    }

    /// Every message in the half-open id interval `(after, through]`, oldest-first — the window a
    /// read-pointer advance just crossed. A nil `after` means the pointer had never been set, so the
    /// whole stored history up to `through` counts as newly read. Stops at a history gap, since rows
    /// below one were never on screen. Index-backed by the composite `(conversationId, id)` primary key.
    public func messages(conversationID: ConversationID, after: MessageID?, through: MessageID) throws -> [ConversationMessage] {
        let m = ConversationMessageTable()
        var query = m.table.filter(m.conversationId == conversationID.data && m.id <= through.value && m.id >= (try historyFloor(conversationID)))
        if let after {
            query = query.filter(m.id > after.value)
        }
        let rows = try reader.prepareRowIterator(query.order(m.id.asc))
        return try rows.map { conversationMessage(from: $0) }.compactMap { $0 }
    }

    /// The id `step` rows older than `before` — the next anchor when the reader pages back — falling
    /// back to the oldest available older row; nil when nothing older is persisted above a history gap.
    public func olderAnchor(conversationID: ConversationID, before: UInt64, step: Int) throws -> UInt64? {
        let m = ConversationMessageTable()
        let older = m.table.filter(m.conversationId == conversationID.data && m.id < before && m.id >= (try historyFloor(conversationID)))
        if let row = try reader.pluck(older.order(m.id.desc).limit(1, offset: step - 1)) {
            return row[m.id]
        }
        return try reader.pluck(older.order(m.id.asc)).map { $0[m.id] }
    }

    /// The number of confirmed messages persisted for a conversation — the ceiling the transcript
    /// window can grow to before older history must be paged from the server.
    public func messageCount(conversationID: ConversationID) throws -> Int {
        let m = ConversationMessageTable()
        return try reader.scalar(m.table.filter(m.conversationId == conversationID.data).count)
    }

    /// The number of stored messages after `after` that someone other than `selfUserID` sent and
    /// that are not deleted — the count the unread divider shows. A row with no sender counts as
    /// someone else's, except a system message, which is never unread. Stops at a history gap, like
    /// every read the transcript makes. Index-backed by the composite `(conversationId, id)` primary key.
    public func inboundMessageCount(conversationID: ConversationID, after: MessageID, excludingSender selfUserID: UUID) throws -> Int {
        let m = ConversationMessageTable()
        return try reader.scalar(
            m.table.filter(
                m.conversationId == conversationID.data
                    && m.id > after.value
                    && m.id >= (try historyFloor(conversationID))
                    && m.kind != 2
                    && m.kind != 6
                    && (m.senderId == nil || m.senderId != selfUserID)
                    && Self.countsAsUnread(m, for: selfUserID)
            ).count
        )
    }

    /// The SQL form of ``ConversationMessage/countsAsUnread(for:)``: every row but a share payment
    /// to someone other than `selfUserID`. Written NULL-safe, since most rows have neither column.
    private static func countsAsUnread(_ m: ConversationMessageTable, for selfUserID: UUID) -> Expression<Bool?> {
        m.paymentRequestId == nil || (m.cashReceiverId != nil && m.cashReceiverId == selfUserID)
    }

    /// The newest stored message with something to draw that can be unread for `selfUserID`, or nil
    /// when none is stored: the message a chat's unread state reads when its latest is a share
    /// payment to someone else.
    public func newestMessageCountingAsUnread(conversationID: ConversationID, for selfUserID: UUID) throws -> ConversationMessage? {
        let m = ConversationMessageTable()
        guard let row = try reader.pluck(
            m.table.filter(
                m.conversationId == conversationID.data
                    && m.id >= (try historyFloor(conversationID))
                    && Self.hasContent(m)
                    && Self.countsAsUnread(m, for: selfUserID)
            ).order(m.id.desc)
        ) else { return nil }
        return conversationMessage(from: row)
    }

    /// How many stored share payments to someone other than `selfUserID` lie after `after` and at
    /// or before `through`: the messages the server's unread stamp counts that this viewer doesn't.
    public func sharePaymentsToOthersCount(conversationID: ConversationID, after: MessageID, through: MessageID, for selfUserID: UUID) throws -> Int {
        let m = ConversationMessageTable()
        return try reader.scalar(
            m.table.filter(
                m.conversationId == conversationID.data
                    && m.id > after.value
                    && m.id <= through.value
                    && m.paymentRequestId != nil
                    && (m.cashReceiverId == nil || m.cashReceiverId != selfUserID)
            ).count
        )
    }

    /// Everyone who has a stored message in the conversation, newest poster first.
    public func senderIDs(conversationID: ConversationID) throws -> [UUID] {
        let m = ConversationMessageTable()
        let newest = m.id.max
        let rows = try reader.prepare(
            m.table
                .select(m.senderId, newest)
                .filter(m.conversationId == conversationID.data && m.senderId != nil)
                .group(m.senderId)
                .order(newest.desc)
        )
        return rows.compactMap { $0[m.senderId] }
    }

    /// The newest stored message id someone other than `selfUserID` sent, deleted or not, or nil when
    /// there is none. A row with no sender counts as someone else's, except a system message, which never
    /// moves the arrival cutoff.
    public func newestInboundMessageID(conversationID: ConversationID, excludingSender selfUserID: UUID) throws -> MessageID? {
        let m = ConversationMessageTable()
        return try reader.pluck(
            m.table.filter(
                m.conversationId == conversationID.data
                    && m.kind != 6
                    && (m.senderId == nil || m.senderId != selfUserID)
                    && Self.countsAsUnread(m, for: selfUserID)
            ).order(m.id.desc)
        ).map { MessageID(value: $0[m.id]) }
    }

    /// The oldest stored message id after `after` that someone other than `selfUserID` sent, deleted
    /// or not, or nil when there is none — where the unread divider goes. A row with no sender counts
    /// as someone else's, except a system message, so the divider never lands above one. Stops at a
    /// history gap, so the divider never points at a row no window reaches.
    public func firstInboundMessageID(conversationID: ConversationID, after: MessageID, excludingSender selfUserID: UUID) throws -> UInt64? {
        let m = ConversationMessageTable()
        return try reader.pluck(
            m.table.filter(
                m.conversationId == conversationID.data
                    && m.id > after.value
                    && m.id >= (try historyFloor(conversationID))
                    && m.kind != 6
                    && (m.senderId == nil || m.senderId != selfUserID)
                    && Self.countsAsUnread(m, for: selfUserID)
            ).order(m.id.asc)
        ).map { $0[m.id] }
    }

    /// The newest stored message id at or below `through`, or nil when none is stored — the row the
    /// unread divider sits under when the READ pointer's own message is gone. Stops at a history gap.
    public func newestMessageID(conversationID: ConversationID, through: MessageID) throws -> UInt64? {
        let m = ConversationMessageTable()
        return try reader.pluck(
            m.table.filter(m.conversationId == conversationID.data && m.id <= through.value && m.id >= (try historyFloor(conversationID))).order(m.id.desc)
        ).map { $0[m.id] }
    }

    /// The ids of up to `limit` stored messages older than `before` (or the newest when nil), newest
    /// first, stopping at a history gap.
    public func messageIDs(conversationID: ConversationID, before: UInt64? = nil, limit: Int) throws -> [MessageID] {
        let m = ConversationMessageTable()
        var query = m.table.select(m.id).filter(m.conversationId == conversationID.data && m.id >= (try historyFloor(conversationID)))
        if let before {
            query = query.filter(m.id < before)
        }
        return try reader.prepareRowIterator(query.order(m.id.desc).limit(limit)).map { MessageID(value: $0[m.id]) }
    }

    /// The oldest persisted message id above any history gap, or nil when none is cached — the anchor
    /// for paging older history from the server, which fills the gap when there is one.
    public func oldestMessageID(conversationID: ConversationID) throws -> MessageID? {
        let m = ConversationMessageTable()
        return try reader.pluck(
            m.table.filter(m.conversationId == conversationID.data && m.id >= (try historyFloor(conversationID))).order(m.id.asc)
        ).map { MessageID(value: $0[m.id]) }
    }

    // MARK: - Write -

    /// Mirror one type's paged feed load: replaces that type's conversation + member sets (messages
    /// are retained, other types' conversations untouched), then stores each conversation's
    /// last-message preview. Returns whether any preview's message row changed.
    @discardableResult
    public func replaceConversationFeed(_ conversations: [Conversation], type: ConversationType) throws -> Bool {
        try write { writer in
            let c = ConversationTable()
            let m = ConversationMemberTable()
            let k = GroupKeyEnvelopeTable()
            let p = PaymentRequestTable()
            let ids = conversations.map(\.id.data)
            var changed = false
            // IMMEDIATE: this transaction reads before it writes. A DEFERRED one that reads first fails
            // the write with SQLITE_BUSY at once when another writer holds the lock, without consulting
            // the busy handler.
            try writer.transaction(.immediate) {
                // Delete only the same-type conversations that dropped out of this feed, then upsert the
                // rest. `writeConversation` upserts the row (leaving `catchupCursor` untouched on conflict)
                // and replaces that conversation's members, so a surviving conversation keeps its event-log
                // cursor without a read-and-restore dance.
                // Messages are deliberately NOT deleted here: they are the transcript's source of truth,
                // and a feed snapshot fetched before a brand-new chat's first message landed would
                // otherwise wipe that just-persisted message. Rows for conversations that genuinely left
                // the feed are orphaned but unread — nothing windows a conversation that isn't opened.
                let doomed = try writer.prepare(c.table.select(c.id).filter(c.type == type.rawValue && !ids.contains(c.id)))
                    .map { $0[c.id] }
                if !doomed.isEmpty {
                    try writer.run(c.table.filter(doomed.contains(c.id)).delete())
                    try writer.run(m.table.filter(doomed.contains(m.conversationId)).delete())
                    try writer.run(k.table.filter(doomed.contains(k.conversationID)).delete())
                    try writer.run(p.table.filter(doomed.contains(p.conversationID)).delete())
                }
                for conversation in conversations where conversation.type == type {
                    changed = try writeConversation(conversation) || changed
                }
            }
            return changed
        }
    }

    /// Mirror a group feed load: upsert the feed's groups, record them as joined, and delete the
    /// groups the user left elsewhere (`departed`, as reported by ``ConversationStore/setGroupFeed(_:requestedAt:)``).
    /// Returns whether any group's last-message row changed.
    ///
    /// Deliberately not ``replaceConversationFeed(_:type:)``: the group feed carries only joined
    /// groups, so deleting every group it omits would evict a group the user reached by link and has
    /// not joined — including the one whose join screen is on top.
    @discardableResult
    public func replaceGroupFeed(_ groups: [Conversation], departed: Set<ConversationID>) throws -> Bool {
        try write { writer in
            let c = ConversationTable()
            let m = ConversationMemberTable()
            let g = GroupMembershipTable()
            let k = GroupKeyEnvelopeTable()
            let p = PaymentRequestTable()
            var changed = false
            try writer.transaction(.immediate) {
                let doomed = departed.map(\.data)
                if !doomed.isEmpty {
                    try writer.run(k.table.filter(doomed.contains(k.conversationID)).delete())
                    try writer.run(p.table.filter(doomed.contains(p.conversationID)).delete())
                    try writer.run(c.table.filter(doomed.contains(c.id)).delete())
                    try writer.run(m.table.filter(doomed.contains(m.conversationId)).delete())
                    try writer.run(g.table.filter(doomed.contains(g.conversationId)).delete())
                }
                for group in groups where group.type == .group {
                    changed = try writeConversation(group) || changed
                    try writer.run(g.table.insert(or: .replace, g.conversationId <- group.id.data))
                }
            }
            return changed
        }
    }

    /// Record a single join or leave the client just learned about, without touching the chat row.
    public func setGroupMembership(_ isMember: Bool, for conversationID: ConversationID) throws {
        try write { writer in
            let g = GroupMembershipTable()
            if isMember {
                try writer.run(g.table.insert(or: .replace, g.conversationId <- conversationID.data))
            } else {
                try writer.run(g.table.filter(g.conversationId == conversationID.data).delete())
            }
        }
    }

    /// Advance the persisted catch-up cursor for a conversation without rewriting its members or
    /// last-message preview. No-ops for a conversation not yet in the feed.
    public func updateCatchupCursor(_ value: UInt64, for conversationID: ConversationID) throws {
        try write { writer in
            let c = ConversationTable()
            try writer.run(c.table.filter(c.id == conversationID.data).update(c.catchupCursor <- value))
        }
    }

    /// Upsert one conversation: its row, its members (replaced wholesale), and
    /// its last-message preview row. Returns whether that preview's message row changed.
    @discardableResult
    public func upsertConversation(_ conversation: Conversation) throws -> Bool {
        try write { writer in
            var changed = false
            try writer.transaction(.immediate) {
                changed = try writeConversation(conversation)
            }
            return changed
        }
    }

    /// Upsert messages for a conversation (insert-or-replace on the (conversation, id) key). History is
    /// retained — the transcript reads a bounded window from it, so there is no prune.
    public func upsertConversationMessages(_ messages: [ConversationMessage], conversationID: ConversationID) throws {
        try write { writer in
            try writer.transaction(.immediate) {
                try writeMessages(messages, conversationId: conversationID.data)
            }
        }
    }

    /// Atomically persist a batch and advance the catch-up cursor in one transaction, so a failed write
    /// can never leave the persisted cursor past a message that wasn't stored — which, once the DB is
    /// the working set, would orphan that message from GetDelta recovery. The cursor advances only when
    /// established (> 0) and only forward — a catch-up batch's interior checkpoint must not regress a
    /// cursor a live event already persisted. The conversation row need not exist yet (the update no-ops
    /// until it does). Returns whether any message row changed; the cursor alone doesn't count.
    @discardableResult
    public func persistMessages(_ messages: [ConversationMessage], cursor: UInt64, conversationID: ConversationID) throws -> Bool {
        try write { writer in
            var changed = false
            // IMMEDIATE: reads the current cursor before updating it (see replaceConversationFeed).
            try writer.transaction(.immediate) {
                changed = try writeMessages(messages, cursor: cursor, conversationID: conversationID, writer: writer)
            }
            return changed
        }
    }

    /// The body of ``persistMessages(_:cursor:conversationID:)``, for callers already inside a transaction.
    private func writeMessages(_ messages: [ConversationMessage], cursor: UInt64, conversationID: ConversationID, writer: Connection) throws -> Bool {
        let c = ConversationTable()
        let changed = try writeMessages(messages, conversationId: conversationID.data)
        if cursor > 0 {
            let scoped = c.table.filter(c.id == conversationID.data)
            let current = try writer.pluck(scoped).flatMap { $0[c.catchupCursor] } ?? 0
            if cursor > current {
                try writer.run(scoped.update(c.catchupCursor <- cursor))
            }
        }
        return changed
    }

    // MARK: - History gap

    /// The bounds of a conversation's history gap, or nil when its stored history is contiguous.
    public func historyGap(conversationID: ConversationID) throws -> HistoryGap? {
        let g = ConversationHistoryGapTable()
        return try reader.pluck(g.table.filter(g.conversationId == conversationID.data)).map {
            HistoryGap(below: MessageID(value: $0[g.belowId]), above: MessageID(value: $0[g.aboveId]))
        }
    }

    /// The lowest id the transcript may read: the gap's upper bound, or 0 when there is no gap. Rows
    /// below it are kept but are not contiguous with the rows above, so no window may join them.
    func historyFloor(_ conversationID: ConversationID) throws -> UInt64 {
        try historyGap(conversationID: conversationID)?.above.value ?? 0
    }

    /// Persists a newest page whose event-log head is `cursor`, seated over the stored history by
    /// ``ChatTranscriptSync/seat(storedNewest:pageOldest:pageHead:cursor:)``: a history gap is recorded
    /// when ids are missing between the stored history and the page, and the stored cursor only moves
    /// forward. Only rows the catch-up cursor reaches count as history, since a feed or notification
    /// preview past it can sit over ids never fetched; that cursor is the higher of `heldCursor`, the
    /// one the caller holds, and the stored one. The older rows are kept, not deleted, so paging back
    /// can reconnect to them instead of re-fetching them. A page that misses an unfilled gap's upper
    /// run as well drops that run — it is bounded by gaps on both sides — and moves the gap's upper
    /// bound to the new page, keeping its lower bound.
    @discardableResult
    public func persistNewestPage(_ messages: [ConversationMessage], cursor: UInt64, heldCursor: UInt64, conversationID: ConversationID) throws -> Bool {
        try write { writer in
            let c = ConversationTable()
            let m = ConversationMessageTable()
            let g = ConversationHistoryGapTable()
            var changed = false
            try writer.transaction(.immediate) {
                let storedCursor = try writer.pluck(c.table.filter(c.id == conversationID.data)).flatMap { $0[c.catchupCursor] } ?? 0
                let pageOldest = messages.map(\.id.value).min()
                let seat = ChatTranscriptSync.seat(
                    storedNewest: try pageOldest.flatMap {
                        try contiguousNewest(below: $0, heldCursor: max(heldCursor, storedCursor), conversationID: conversationID, writer: writer)
                    },
                    pageOldest: pageOldest ?? 0,
                    pageHead: cursor,
                    cursor: storedCursor
                )
                if let gap = seat.gap {
                    let existing = try writer.pluck(g.table.filter(g.conversationId == conversationID.data))
                    let below = existing?[g.belowId] ?? gap.after
                    if existing != nil {
                        try writer.run(m.table.filter(m.conversationId == conversationID.data && m.id > below && m.id < gap.before).delete())
                    }
                    try writer.run(g.table.insert(or: .replace,
                        g.conversationId <- conversationID.data,
                        g.belowId <- below,
                        g.aboveId <- gap.before
                    ))
                }
                changed = try writeMessages(messages, cursor: seat.cursor, conversationID: conversationID, writer: writer)
            }
            return changed
        }
    }

    /// ``ChatTranscriptSync/storedNewest(rows:heldCursor:pageOldest:)`` over the stored rows, read as
    /// the only two that can decide it: the newest row below the page that `heldCursor` reaches, and
    /// the newest row below the page at all.
    private func contiguousNewest(below pageOldest: UInt64, heldCursor: UInt64, conversationID: ConversationID, writer: Connection) throws -> UInt64? {
        let m = ConversationMessageTable()
        let below = m.table
            .select(m.id, m.eventSequence)
            .filter(m.conversationId == conversationID.data && m.id < pageOldest)
            .order(m.id.desc)
        let candidates = try [
            writer.pluck(below.filter(m.eventSequence > 0 && m.eventSequence <= heldCursor)),
            writer.pluck(below),
        ].compactMap { $0 }.map { ChatTranscriptSync.StoredRow(id: $0[m.id], eventSequence: $0[m.eventSequence]) }
        return ChatTranscriptSync.storedNewest(rows: candidates, heldCursor: heldCursor, pageOldest: pageOldest)
    }

    /// Persists a page of older history fetched before the transcript's oldest readable row, and
    /// narrows the history gap when there is one, in one transaction so a reader never sees the page
    /// without the floor that exposes it. A page reaching the gap's lower bound closes it; a page that
    /// stops short moves the upper bound down to the page; an empty page means the server holds
    /// nothing older, so the rows below the gap are not part of this history and are dropped.
    public func persistOlderPage(_ messages: [ConversationMessage], conversationID: ConversationID) throws {
        try write { writer in
            let m = ConversationMessageTable()
            let g = ConversationHistoryGapTable()
            try writer.transaction(.immediate) {
                for message in messages {
                    try writeMessage(message, conversationId: conversationID.data)
                }
                let scoped = g.table.filter(g.conversationId == conversationID.data)
                guard let gap = try writer.pluck(scoped) else { return }
                guard let pageOldest = messages.map(\.id.value).min() else {
                    try writer.run(m.table.filter(m.conversationId == conversationID.data && m.id < gap[g.aboveId]).delete())
                    try writer.run(scoped.delete())
                    return
                }
                if pageOldest <= gap[g.belowId] {
                    try writer.run(scoped.delete())
                } else if pageOldest < gap[g.aboveId] {
                    try writer.run(scoped.update(g.aboveId <- pageOldest))
                }
            }
        }
    }

    /// Deletes a conversation's persisted messages and any history gap between them.
    public func deleteMessages(conversationID: ConversationID) throws {
        try write { writer in
            let m = ConversationMessageTable()
            let g = ConversationHistoryGapTable()
            try writer.transaction(.immediate) {
                try writer.run(m.table.filter(m.conversationId == conversationID.data).delete())
                try writer.run(g.table.filter(g.conversationId == conversationID.data).delete())
            }
        }
    }

    /// Removes a conversation the signed-in user has left (or been removed from): its row, member
    /// rows and stored key envelope. Messages are left in place, orphaned but unread — the same treatment
    /// `replaceConversationFeed` gives a conversation that drops out of a feed snapshot.
    public func deleteConversation(conversationID: ConversationID) throws {
        try write { writer in
            let c = ConversationTable()
            let m = ConversationMemberTable()
            let k = GroupKeyEnvelopeTable()
            let p = PaymentRequestTable()
            try writer.transaction(.immediate) {
                try writer.run(c.table.filter(c.id == conversationID.data).delete())
                try writer.run(m.table.filter(m.conversationId == conversationID.data).delete())
                try writer.run(k.table.filter(k.conversationID == conversationID.data).delete())
                try writer.run(p.table.filter(p.conversationID == conversationID.data).delete())
            }
        }
    }

    /// Store a pin summary delivered by `PinsChanged`: applied only when strictly newer than the stored
    /// one, like ``ConversationStore/applyPinsChanged(_:in:)``. No-ops for a conversation not yet in
    /// the feed.
    public func applyPinSummary(_ summary: ConversationPinSummary, for conversationID: ConversationID) throws {
        try write { _ in
            try writePinSummary(summary, conversationID: conversationID, replacingEqualVersion: false)
        }
    }

    private func writePinSummary(_ summary: ConversationPinSummary, conversationID: ConversationID, replacingEqualVersion: Bool) throws {
        try write { writer in
            let c = ConversationTable()
            let versionGuard = replacingEqualVersion ? c.pinVersion <= summary.version : c.pinVersion < summary.version
            try writer.run(
                c.table.filter(c.id == conversationID.data && versionGuard).update(
                    c.pinCount   <- UInt64(summary.count),
                    c.pinVersion <- summary.version,
                    c.pinLatest  <- summary.latest?.serializedBytes
                )
            )
        }
    }

    /// Must be called inside a `writer.transaction`. Returns whether the last-message row changed.
    private func writeConversation(_ conversation: Conversation) throws -> Bool {
        try write { writer in
            let c = ConversationTable()
            let m = ConversationMemberTable()

            try writer.run(
                c.table.upsert(
                    c.id           <- conversation.id.data,
                    c.lastActivity <- conversation.lastActivity.timeIntervalSinceReferenceDate,
                    c.type         <- conversation.type.rawValue,
                    c.isHidden     <- conversation.isHidden,
                    c.title        <- conversation.title,
                    c.pictureBlobID          <- conversation.picture?.blobID.data,
                    c.pictureThumbnailBlobID <- conversation.picture?.thumbnailBlobID.data,
                    c.pictureThumbnailBlurhash <- conversation.picture?.thumbnailBlurhash,
                    c.rosterMemberCount <- conversation.rosterSummary.memberCount,
                    c.rosterVersion     <- conversation.rosterSummary.version,
                    c.rules             <- conversation.rules.flatMap { try? JSONEncoder().encode($0) },
                    c.viewerState       <- conversation.viewerState.flatMap { try? JSONEncoder().encode($0) },
                    c.creator           <- conversation.creator,
                    c.useE2Ee           <- conversation.useE2Ee,
                    onConflictOf: c.id
                )
            )

            // Kept out of the upsert above for the same reason as the cover: a copy that doesn't
            // carry the flag must not clear it on a group that is private for good.
            if conversation.isPrivate {
                try writer.run(
                    c.table.filter(c.id == conversation.id.data).update(c.isPrivate <- true)
                )
            }

            // COALESCE(new, existing): the cover columns stay out of the upsert above, which would
            // overwrite them with nil, and are written only when this copy carries a cover.
            if let cover = conversation.coverPicture {
                try writer.run(
                    c.table.filter(c.id == conversation.id.data).update(
                        c.coverPictureBlobID          <- cover.blobID.data,
                        c.coverPictureThumbnailBlobID <- cover.thumbnailBlobID.data,
                        c.coverPictureThumbnailBlurhash <- cover.thumbnailBlurhash
                    )
                )
            }

            // Same keep rule as ConversationStore: a copy with no summary or an older one leaves the
            // stored pins alone; an equal or newer version replaces them.
            if let pins = conversation.pinSummary {
                try writePinSummary(pins, conversationID: conversation.id, replacingEqualVersion: true)
            }

            try writer.run(m.table.filter(m.conversationId == conversation.id.data).delete())
            for member in conversation.members {
                try writer.run(
                    m.table.insert(
                        m.conversationId        <- conversation.id.data,
                        m.userId                <- member.userID,
                        m.displayName           <- member.displayName,
                        m.phoneE164             <- member.phoneE164,
                        m.readPointer           <- member.readPointer?.value,
                        m.readPointerTimestamp  <- member.readPointerTimestamp?.timeIntervalSinceReferenceDate,
                        m.readPointerUnreadSeq  <- member.readPointerUnreadSeq,
                        m.profilePictureBlobID          <- member.profilePicture?.blobID.data,
                        m.profilePictureThumbnailBlobID <- member.profilePicture?.thumbnailBlobID.data,
                        m.profilePictureThumbnailBlurhash <- member.profilePicture?.thumbnailBlurhash,
                        m.username <- member.username?.value
                    )
                )
            }

            guard let lastMessage = conversation.lastMessage else { return false }
            return try writeMessage(lastMessage, conversationId: conversation.id.data)
        }
    }

    /// Must be called inside a `writer.transaction`. Returns whether the stored row changed.
    @discardableResult
    private func writeMessage(_ message: ConversationMessage, conversationId: Data) throws -> Bool {
        try writeMessages([message], conversationId: conversationId)
    }

    /// Must be called inside a `writer.transaction`. Merges each message into its stored row by the
    /// rules in ``mergeDecision(for:over:)``, reading every stored row the batch touches in one query
    /// and inserting through one prepared statement. Returns whether any stored row changed.
    @discardableResult
    private func writeMessages(_ messages: [ConversationMessage], conversationId: Data) throws -> Bool {
        guard !messages.isEmpty else { return false }
        return try write { writer in
            let m = ConversationMessageTable()
            var stored = try storedMessageStates(ids: messages.map(\.id.value), conversationId: conversationId, writer: writer)
            var insert: (sql: String, statement: Statement)?
            var changed = false

            for incoming in messages {
                let scoped = m.table.filter(m.conversationId == conversationId && m.id == incoming.id.value)
                var message = incoming

                if let existing = stored[message.id.value] {
                    switch Self.mergeDecision(for: message, over: existing) {
                    case .keep(let reactions, let adoptClientMessageID):
                        // Stale or equal version: the stored row stays, taking only what merges outside
                        // the event log.
                        var setters: [Setter] = []
                        if let reactions {
                            setters.append(m.reactionsJson <- Self.encodeReactions(reactions))
                            stored[message.id.value]?.reactions = reactions
                        }
                        if let adoptClientMessageID {
                            setters.append(m.clientMessageID <- adoptClientMessageID)
                            stored[message.id.value]?.clientMessageID = adoptClientMessageID
                        }
                        if !setters.isEmpty {
                            try writer.run(scoped.update(setters))
                            changed = true
                        }
                        continue
                    case .replace(let reactions, let clientMessageID):
                        message.reactionState = reactions
                        message.clientMessageID = clientMessageID
                    }
                }

                let (columns, kind) = try Self.messageColumns(message, conversationId: conversationId)
                let sql = Self.insertMessageSQL(columns.map(\.name))
                if insert?.sql != sql {
                    insert = (sql, try writer.prepare(sql))
                }
                try insert!.statement.run(columns.map(\.value))
                stored[message.id.value] = StoredMessageState(
                    eventSequence: message.eventSequence,
                    reactions: message.reactionState,
                    clientMessageID: message.clientMessageID,
                    kind: kind,
                    decryptFailure: message.decryptFailure?.rawValue
                )
                changed = true
            }
            return changed
        }
    }

    /// The parts of a stored message row that decide how an incoming copy of it merges.
    private struct StoredMessageState {
        var eventSequence: UInt64
        var reactions: ReactionState?
        var clientMessageID: UUID?
        var kind: Int
        var decryptFailure: Int?

        init(eventSequence: UInt64, reactions: ReactionState?, clientMessageID: UUID?, kind: Int, decryptFailure: Int?) {
            self.eventSequence = eventSequence
            self.reactions = reactions
            self.clientMessageID = clientMessageID
            self.kind = kind
            self.decryptFailure = decryptFailure
        }
    }

    /// The stored state of each of `ids` this conversation already holds, keyed by id. Reads in
    /// chunks to stay under SQLite's bound-variable limit.
    private func storedMessageStates(ids: [UInt64], conversationId: Data, writer: Connection) throws -> [UInt64: StoredMessageState] {
        let m = ConversationMessageTable()
        var states: [UInt64: StoredMessageState] = [:]
        let unique = Array(Set(ids))
        for start in stride(from: 0, to: unique.count, by: 500) {
            let chunk = Array(unique[start..<min(start + 500, unique.count)])
            let query = m.table
                .select(m.id, m.eventSequence, m.reactionsJson, m.clientMessageID, m.kind, m.decryptFailure)
                .filter(m.conversationId == conversationId && chunk.contains(m.id))
            let rows = try writer.prepareRowIterator(query)
            while let row = try rows.failableNext() {
                states[row[m.id]] = StoredMessageState(
                    eventSequence: row[m.eventSequence],
                    reactions: Self.decodeReactions(row[m.reactionsJson]),
                    clientMessageID: row[m.clientMessageID],
                    kind: row[m.kind],
                    decryptFailure: row[m.decryptFailure]
                )
            }
        }
        return states
    }

    /// What writing an incoming copy over a stored row does.
    private enum MergeDecision {
        /// Keep the stored row. Write `reactions` and adopt `adoptClientMessageID` when non-nil.
        case keep(reactions: ReactionState?, adoptClientMessageID: UUID?)
        /// Replace the row with the incoming copy, carrying these reactions and client id.
        case replace(reactions: ReactionState?, clientMessageID: UUID?)
    }

    /// Last-writer-wins parity with the in-memory `ConversationStore`: never let a stale re-delivery
    /// (e.g. the deprecated `new_messages` overlay landing after the `events` tombstone, or a
    /// duplicate delta batch) overwrite a newer persisted version — that would resurrect a
    /// deleted/pre-edit message across a relaunch, since the cache is what hydrates on cold boot.
    nonisolated private static func mergeDecision(for message: ConversationMessage, over existing: StoredMessageState) -> MergeDecision {
        // Reactions sit outside the event log, so they merge on their own versions whatever the
        // copy's event sequence says.
        let reactions = mergedReactions(stored: existing.reactions, incoming: message.reactionState)
        let reactionsChanged = reactions != existing.reactions
        if existing.eventSequence > message.eventSequence {
            // Stale re-delivery: keep the newer stored version.
            return .keep(reactions: reactionsChanged ? reactions : nil, adoptClientMessageID: nil)
        }
        // A copy that settles a row stored as ciphertext (waiting on a key, or unsupported by the
        // build that stored it) is not a re-delivery. An unknown stored failure counts as final.
        let storedFailure = existing.decryptFailure.map { ConversationMessage.DecryptFailure(rawValue: $0) ?? .authentication }
        let opensStoredRow = existing.kind == 3 && message.settles(unopenedWith: storedFailure)
        if existing.eventSequence == message.eventSequence && !opensStoredRow {
            // Equal version: keep the stored row, adopting only a client id it lacks (a reconcile
            // copy landing after a stream echo, or vice versa) so identity stays stable.
            let adopt = existing.clientMessageID == nil ? message.clientMessageID : nil
            return .keep(reactions: reactionsChanged ? reactions : nil, adoptClientMessageID: adopt)
        }
        // Newer version wins; preserve the row's established identity if the newer copy lacks one.
        return .replace(reactions: reactions, clientMessageID: message.clientMessageID ?? existing.clientMessageID)
    }

    /// `INSERT OR REPLACE` into `conversation_message` over `columns`, in order.
    nonisolated private static func insertMessageSQL(_ columns: [String]) -> String {
        let placeholders = Array(repeating: "?", count: columns.count).joined(separator: ", ")
        return "INSERT OR REPLACE INTO \"\(ConversationMessageTable.name)\" (\(columns.joined(separator: ", "))) VALUES (\(placeholders))"
    }

    /// Every stored column of `message`'s row, as quoted column name and bound value, and the row's
    /// `kind`.
    nonisolated private static func messageColumns(_ message: ConversationMessage, conversationId: Data) throws -> (columns: [(name: String, value: Binding?)], kind: Int) {
        let m = ConversationMessageTable()
        let kind: Int
        var text: String?
        var quarks: UInt64?
        var nativeAmount: String?
        var currency: CurrencyCode?
        var mint: PublicKey?
        var deletedBy: UUID?
        var deletedAt: Double?
        var encryptedScheme: Int?
        var encryptedNonce: Data?
        var encryptedCiphertext: Data?
        var mediaJson: Data?
        var linkPreviewJson: Data?
        var systemUserId: UUID?
        var systemAdmittedBy: UUID?
        var systemInvitedBy: UUID?
        if let sealed = message.sealed {
            encryptedScheme = sealed.scheme
            encryptedNonce = sealed.nonce
            encryptedCiphertext = sealed.ciphertext
        }

        switch message.content {
        case .text(let value):
            kind = 0
            text = value
            linkPreviewJson = try message.linkPreview.map { try JSONEncoder().encode($0) }
        case .cash(let amount):
            kind = 1
            quarks = amount.onChainAmount.quarks
            nativeAmount = amount.nativeAmount.value.description
            currency = amount.nativeAmount.currency
            mint = amount.mint
        case .deleted(let deletion):
            kind = 2
            deletedBy = deletion.deletedBy
            deletedAt = deletion.deletedAt.timeIntervalSinceReferenceDate
        case .encrypted(let scheme, let nonce, let ciphertext):
            kind = 3
            encryptedScheme = scheme
            encryptedNonce = nonce
            encryptedCiphertext = ciphertext
        case .widget(let widget):
            // A profile share's username rides in `text`; a widget with none is one this client
            // can't draw. A payment request is its own kind, its id base64 in `text`.
            switch widget {
            case .shareProfile(let share):
                kind = 4
                text = share.username.value
            case .paymentRequest(let id):
                kind = 7
                text = id.data.base64EncodedString()
            case .unrecognized:
                kind = 4
                text = nil
            }
        case .system(let fallbackText, let event):
            kind = 6
            text = fallbackText
            switch event {
            case .userJoined(let userID, let admittedBy):
                systemUserId = userID
                systemAdmittedBy = admittedBy
            case .userJoinedViaInvite(let userID, let invitedBy):
                systemUserId = userID
                systemInvitedBy = invitedBy
            case nil:
                break
            }
        case .media(let attachments, let caption):
            kind = 5
            mediaJson = try JSONEncoder().encode(
                StoredMedia(attachments: attachments, caption: caption, redacted: message.redacted)
            )
        }

        let cashAction: Int? = switch message.cashAction {
        case .sent:   0
        case .tipped: 1
        case .none:   nil
        }

        func column<V: Value>(_ expression: SQLite.Expression<V>, _ value: V) -> (name: String, value: Binding?) {
            (expression.template, value.datatypeValue)
        }
        func column<V: Value>(_ expression: SQLite.Expression<V?>, _ value: V?) -> (name: String, value: Binding?) {
            (expression.template, value?.datatypeValue)
        }

        let columns = [
            column(m.conversationId, conversationId),
            column(m.id, message.id.value),
            column(m.senderId, message.senderID),
            column(m.kind, kind),
            column(m.text, text),
            column(m.quarks, quarks),
            column(m.nativeAmount, nativeAmount),
            column(m.currency, currency),
            column(m.mint, mint),
            column(m.cashAction, cashAction),
            column(m.date, message.date.timeIntervalSinceReferenceDate),
            column(m.unreadSeq, message.unreadSeq),
            column(m.eventSequence, message.eventSequence),
            column(m.clientMessageID, message.clientMessageID),
            column(m.repliedToId, message.repliedTo?.value),
            column(m.lastEditedTs, message.lastEditedTs?.timeIntervalSinceReferenceDate),
            column(m.deletedBy, deletedBy),
            column(m.deletedAt, deletedAt),
            column(m.encryptedScheme, encryptedScheme),
            column(m.encryptedNonce, encryptedNonce),
            column(m.encryptedCiphertext, encryptedCiphertext),
            column(m.decryptFailure, message.decryptFailure?.rawValue),
            column(m.reactionsJson, encodeReactions(message.reactionState)),
            column(m.mediaJson, mediaJson),
            column(m.linkPreviewJson, linkPreviewJson),
            column(m.systemUserId, systemUserId),
            column(m.systemAdmittedBy, systemAdmittedBy),
            column(m.systemInvitedBy, systemInvitedBy),
            column(m.cashPaymentsJson, encodeCashPayments(message.cashPayments)),
            column(m.cashReceiverId, message.cashReceiverID),
            column(m.cashReturnOffer, message.cashReturn.map(\.hasOffer)),
            column(m.cashReturnOfId, message.cashReturn?.returnOf?.messageID.value),
            column(m.paymentRequestId, message.paymentRequestID?.data),
        ]
        return (columns, kind)
    }

    /// Replaces a stored message's reactions with `transform` applied to them, returning the new
    /// state; nil when the message is not stored, in which case nothing is written.
    @discardableResult
    public func updateReactions(messageID: MessageID, conversationID: ConversationID, _ transform: (inout ReactionState) -> Void) throws -> ReactionState? {
        try withoutActuallyEscaping(transform) { transform in
            try updateReactions([messageID: transform], conversationID: conversationID)[messageID]
        }
    }

    /// Applies each transform to its stored message's reactions in one transaction, returning the
    /// new states; messages that are not stored are skipped.
    @discardableResult
    public func updateReactions(_ transforms: [MessageID: (inout ReactionState) -> Void], conversationID: ConversationID) throws -> [MessageID: ReactionState] {
        return try write { writer in
            let m = ConversationMessageTable()
            var updated: [MessageID: ReactionState] = [:]
            try writer.transaction(.immediate) {
                for (messageID, transform) in transforms {
                    let scoped = m.table.filter(m.conversationId == conversationID.data && m.id == messageID.value)
                    guard let row = try writer.pluck(scoped) else { continue }
                    var state = Self.decodeReactions(row[m.reactionsJson]) ?? ReactionState()
                    transform(&state)
                    try writer.run(scoped.update(m.reactionsJson <- Self.encodeReactions(state)))
                    updated[messageID] = state
                }
            }
            return updated
        }
    }

    /// Merges fresh reaction summaries into the stored messages they belong to, returning how many
    /// changed; messages that are not stored are skipped.
    @discardableResult
    public func mergeReactions(_ summaries: [MessageID: ReactionState], conversationID: ConversationID) throws -> Int {
        return try write { writer in
            let m = ConversationMessageTable()
            var changed = 0
            try writer.transaction(.immediate) {
                for (messageID, summary) in summaries {
                    let scoped = m.table.filter(m.conversationId == conversationID.data && m.id == messageID.value)
                    guard let row = try writer.pluck(scoped) else { continue }
                    let stored = Self.decodeReactions(row[m.reactionsJson])
                    let merged = Self.mergedReactions(stored: stored, incoming: summary)
                    guard merged != stored else { continue }
                    try writer.run(scoped.update(m.reactionsJson <- Self.encodeReactions(merged)))
                    changed += 1
                }
            }
            return changed
        }
    }

    /// A stored state absorbing an incoming copy's summary; the stored state stands when the copy
    /// carries none.
    static func mergedReactions(stored: ReactionState?, incoming: ReactionState?) -> ReactionState? {
        guard let incoming else { return stored }
        var state = stored ?? ReactionState()
        state.applySummary(incoming.summaryEntries)
        return state
    }

    nonisolated private static func encodeReactions(_ state: ReactionState?) -> Data? {
        state.flatMap { try? JSONEncoder().encode($0) }
    }

    nonisolated private static func encodeCashPayments(_ payments: [CashPayment]) -> Data? {
        payments.isEmpty ? nil : try? JSONEncoder().encode(payments)
    }

    nonisolated private static func decodeCashPayments(_ data: Data?) -> [CashPayment] {
        data.flatMap { try? JSONDecoder().decode([CashPayment].self, from: $0) } ?? []
    }

    /// The `CashReturn` a cash row's two columns hold; nil when the row neither offers a return nor
    /// is one.
    nonisolated static func decodeCashReturn(offer: Bool?, returnOf: UInt64?) -> CashReturn? {
        let returnOf = returnOf.map { CashReturn.ReturnOf(messageID: MessageID(value: $0)) }
        guard offer == true || returnOf != nil else { return nil }
        return CashReturn(hasOffer: offer == true, returnOf: returnOf)
    }

    nonisolated private static func decodeReactions(_ data: Data?) -> ReactionState? {
        data.flatMap { try? JSONDecoder().decode(ReactionState.self, from: $0) }
    }

    /// The `mediaJson` payload of a `.media` row. `redacted` rides here rather than in a column of
    /// its own because only media acts on it: a redacted photo must reload redacted, or its bytes
    /// would be fetched after a relaunch.
    nonisolated private struct StoredMedia: Codable {
        let attachments: [MediaAttachment]
        let caption: String?
        let redacted: Bool
    }

    // MARK: - Decode -

    /// Returns nil unless both rendition columns are present — the pair is
    /// written together, so a lone column is treated as no picture. Group chats
    /// only; a DM never carries a chat picture.
    private func conversationPicture(from row: RowIterator.Element) -> ProfilePicture? {
        let c = ConversationTable()
        guard let blobID = row[c.pictureBlobID],
              let thumbnailBlobID = row[c.pictureThumbnailBlobID] else {
            return nil
        }
        return ProfilePicture(
            blobID: BlobID(data: blobID),
            thumbnailBlobID: BlobID(data: thumbnailBlobID),
            thumbnailBlurhash: row[c.pictureThumbnailBlurhash]
        )
    }

    /// Same pair rule as ``conversationPicture(from:)``, for the cover columns.
    private func conversationCoverPicture(from row: RowIterator.Element) -> ProfilePicture? {
        let c = ConversationTable()
        guard let blobID = row[c.coverPictureBlobID],
              let thumbnailBlobID = row[c.coverPictureThumbnailBlobID] else {
            return nil
        }
        return ProfilePicture(
            blobID: BlobID(data: blobID),
            thumbnailBlobID: BlobID(data: thumbnailBlobID),
            thumbnailBlurhash: row[c.coverPictureThumbnailBlurhash]
        )
    }

    /// Returns nil when the chat has no rules, and also when the stored JSON
    /// names a rule this build doesn't know. An unreadable rule set degrades to
    /// "no rules" rather than failing the whole conversation row; the next
    /// metadata fetch replaces it.
    private func conversationRules(from row: RowIterator.Element) -> ConversationRules? {
        let c = ConversationTable()
        guard let data = row[c.rules] else { return nil }
        return try? JSONDecoder().decode(ConversationRules.self, from: data)
    }

    /// Nil for a row that has never held a summary (count 0, version 0, no pin), which is what every
    /// row reads as before its first pin write. A blob that no longer decodes loads as no latest pin.
    private func conversationPinSummary(from row: RowIterator.Element) -> ConversationPinSummary? {
        let c = ConversationTable()
        let latest = row[c.pinLatest].flatMap { ConversationPin(serializedBytes: $0) }
        let count = row[c.pinCount]
        let version = row[c.pinVersion]
        guard latest != nil || count > 0 || version > 0 else { return nil }
        return ConversationPinSummary(latest: latest, count: UInt32(clamping: count), version: version)
    }

    /// Returns nil when the chat carries no viewer state, and also when the
    /// stored JSON doesn't decode. Degrading to "nothing known" is safe: it
    /// renders as unmuted for the moment it takes the next metadata fetch to
    /// replace it, and notification suppression reads the push payload rather
    /// than this.
    private func conversationViewerState(from row: RowIterator.Element) -> ConversationViewerState? {
        let c = ConversationTable()
        guard let data = row[c.viewerState] else { return nil }
        return try? JSONDecoder().decode(ConversationViewerState.self, from: data)
    }

    /// A `conversation` row with `members`, and its newest visible stored message as the preview.
    private func conversation(from row: RowIterator.Element, members: [ConversationMember]) throws -> Conversation {
        let c = ConversationTable()
        let id = row[c.id]
        let lastMessage = try latestMessage(conversationId: id)
        // The row's activity only moves when the app writes the conversation. The notification
        // extension writes message rows alone while the app is closed, so a chat that received a
        // push would otherwise launch with its new preview at its old position. The live stream
        // advances activity to a message's date the same way.
        let storedActivity = Date(timeIntervalSinceReferenceDate: row[c.lastActivity])
        return Conversation(
            id: ConversationID(data: id),
            members: members,
            lastMessage: lastMessage,
            lastActivity: max(storedActivity, lastMessage?.date ?? storedActivity),
            type: ConversationType(rawValue: row[c.type]) ?? .contactDm,
            isHidden: row[c.isHidden],
            title: row[c.title],
            picture: conversationPicture(from: row),
            rosterSummary: ConversationRosterSummary(
                memberCount: row[c.rosterMemberCount],
                version: row[c.rosterVersion]
            ),
            rules: conversationRules(from: row),
            viewerState: conversationViewerState(from: row),
            creator: row[c.creator],
            useE2Ee: row[c.useE2Ee],
            isPrivate: row[c.isPrivate],
            coverPicture: conversationCoverPicture(from: row),
            pinSummary: conversationPinSummary(from: row)
        )
    }

    private func conversationMember(from row: RowIterator.Element) -> ConversationMember {
        let m = ConversationMemberTable()
        return ConversationMember(
            userID: row[m.userId],
            displayName: row[m.displayName],
            phoneE164: row[m.phoneE164],
            readPointer: row[m.readPointer].map(MessageID.init(value:)),
            readPointerTimestamp: row[m.readPointerTimestamp].map { Date(timeIntervalSinceReferenceDate: $0) },
            readPointerUnreadSeq: row[m.readPointerUnreadSeq],
            profilePicture: memberProfilePicture(from: row),
            username: row[m.username].flatMap(Username.init)
        )
    }

    /// Returns nil unless both rendition columns are present — the pair is
    /// written together, so a lone column is treated as no picture.
    func memberProfilePicture(from row: RowIterator.Element) -> ProfilePicture? {
        let m = ConversationMemberTable()
        guard let blobID = row[m.profilePictureBlobID],
              let thumbnailBlobID = row[m.profilePictureThumbnailBlobID] else {
            return nil
        }
        return ProfilePicture(
            blobID: BlobID(data: blobID),
            thumbnailBlobID: BlobID(data: thumbnailBlobID),
            thumbnailBlurhash: row[m.profilePictureThumbnailBlurhash]
        )
    }

    /// Returns nil for rows this client can't represent (unknown kind, a text
    /// row missing its text, or a cash row missing its amount columns).
    func conversationMessage(from row: RowIterator.Element) -> ConversationMessage? {
        let m = ConversationMessageTable()

        let cashAction: CashAction? = switch row[m.cashAction] {
        case 1:  .tipped
        case 0:  .sent
        default: nil
        }

        let date = Date(timeIntervalSinceReferenceDate: row[m.date])

        let content: ConversationMessage.Content
        var redacted = false
        var linkPreview: MessageLinkPreview?
        switch row[m.kind] {
        case 0:
            guard let text = row[m.text] else { return nil }
            content = .text(text)
            linkPreview = row[m.linkPreviewJson].flatMap { try? JSONDecoder().decode(MessageLinkPreview.self, from: $0) }
        case 1:
            guard let quarks = row[m.quarks],
                  let nativeAmount = row[m.nativeAmount].flatMap({ Decimal(string: $0) }),
                  let currency = row[m.currency],
                  let mint = row[m.mint] else {
                return nil
            }
            let onChain = TokenAmount(quarks: quarks, mint: mint)
            let native = FiatAmount(value: nativeAmount, currency: currency)
            // Synthesize the FX rate from the stored amounts, mirroring the
            // activity table's ExchangedFiat decomposition.
            let fx: Decimal = onChain.decimalValue > 0
                ? native.value / onChain.decimalValue
                : 1
            content = .cash(ExchangedFiat(
                onChainAmount: onChain,
                nativeAmount: native,
                currencyRate: Rate(fx: fx, currency: currency)
            ))
        case 2:
            content = .deleted(
                ConversationMessage.Deletion(
                    deletedBy: row[m.deletedBy],
                    // A row written before the deletion columns existed falls back to its own date.
                    deletedAt: row[m.deletedAt].map(Date.init(timeIntervalSinceReferenceDate:)) ?? date
                )
            )
        case 3:
            guard let scheme = row[m.encryptedScheme],
                  let nonce = row[m.encryptedNonce],
                  let ciphertext = row[m.encryptedCiphertext] else {
                return nil
            }
            content = .encrypted(scheme: scheme, nonce: nonce, ciphertext: ciphertext)
        case 4:
            content = .widget(
                row[m.text].flatMap(Username.init).map { .shareProfile(ShareProfileWidget(username: $0)) } ?? .unrecognized
            )
        case 7:
            guard let id = row[m.text].flatMap({ Data(base64Encoded: $0) }) else { return nil }
            content = .widget(.paymentRequest(PaymentRequestID(data: id)))
        case 5:
            guard let data = row[m.mediaJson],
                  let media = try? JSONDecoder().decode(StoredMedia.self, from: data) else {
                return nil
            }
            content = .media(media.attachments, caption: media.caption)
            redacted = media.redacted
        case 6:
            guard let text = row[m.text] else { return nil }
            let event = row[m.systemUserId].map { userID in
                if let invitedBy = row[m.systemInvitedBy] {
                    ConversationMessage.SystemEvent.userJoinedViaInvite(userID: userID, invitedBy: invitedBy)
                } else {
                    ConversationMessage.SystemEvent.userJoined(userID: userID, admittedBy: row[m.systemAdmittedBy])
                }
            }
            content = .system(fallbackText: text, event: event)
        default:
            return nil
        }

        let sealed: ConversationMessage.Sealed? = switch (row[m.encryptedScheme], row[m.encryptedNonce], row[m.encryptedCiphertext]) {
        case let (scheme?, nonce?, ciphertext?): ConversationMessage.Sealed(scheme: scheme, nonce: nonce, ciphertext: ciphertext)
        default: nil
        }

        return ConversationMessage(
            id: MessageID(value: row[m.id]),
            senderID: row[m.senderId],
            content: content,
            cashAction: cashAction,
            cashReceiverID: row[m.cashReceiverId],
            cashPayments: Self.decodeCashPayments(row[m.cashPaymentsJson]),
            paymentRequestID: row[m.paymentRequestId].map(PaymentRequestID.init(data:)),
            cashReturn: Self.decodeCashReturn(offer: row[m.cashReturnOffer], returnOf: row[m.cashReturnOfId]),
            date: date,
            unreadSeq: row[m.unreadSeq],
            eventSequence: row[m.eventSequence],
            lastEditedTs: row[m.lastEditedTs].map(Date.init(timeIntervalSinceReferenceDate:)),
            repliedTo: row[m.repliedToId].map(MessageID.init(value:)),
            linkPreview: linkPreview,
            clientMessageID: row[m.clientMessageID],
            redacted: redacted,
            reactionState: Self.decodeReactions(row[m.reactionsJson]),
            sealed: sealed,
            decryptFailure: row[m.decryptFailure].flatMap(ConversationMessage.DecryptFailure.init(rawValue:))
        )
    }
}

/// A break in a conversation's stored history: `below` is the newest stored id under it, `above` the
/// oldest id of the contiguous run the transcript reads.
nonisolated public struct HistoryGap: Equatable, Sendable {
    public let below: MessageID
    public let above: MessageID

    public init(below: MessageID, above: MessageID) {
        self.below = below
        self.above = above
    }
}
