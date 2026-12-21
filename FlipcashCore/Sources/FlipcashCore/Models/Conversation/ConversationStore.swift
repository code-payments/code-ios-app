//
//  ConversationStore.swift
//  FlipcashCore
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation

/// Pure, value-semantic store of the in-memory conversation state that is NOT the persisted transcript:
/// the feed (sorted by last activity), the optimistic (pending) send overlay, and the event-log
/// catch-up cursor. Confirmed messages live in the database — the transcript reads a bounded window
/// from there and the store's overlay is interleaved onto it at read time. Kept free of a controller,
/// network, or actor so the overlay + cursor logic stays unit-testable in isolation.
public struct ConversationStore: Sendable {

    public private(set) var conversations: [Conversation] = []
    /// Each held conversation's position in `conversations`, so a per-id lookup is O(1) instead of a
    /// linear scan. Every mutation that inserts, removes or reorders rows must call `reindex()`; a
    /// `didSet` can't do it, since element writes fire it too and would make each one O(n).
    private var indexByID: [ConversationID: Int] = [:]
    /// Optimistic messages not yet confirmed by the server. Each carries the server id it was sent
    /// after (its `anchor`) and a monotonic send `sequence`, so the transcript orders it relative to
    /// confirmed rows without comparing client and server wall-clock times.
    private var pendingByConversation: [ConversationID: [PendingEntry]] = [:]
    /// Optimistic edits and deletes, keyed by message so reissuing one replaces it.
    private var mutationsByConversation: [ConversationID: [MessageID: MutationEntry]] = [:]
    /// Monotonic counter stamped on each optimistic send, breaking ties among rows that share an anchor
    /// and keeping send order stable across out-of-order reconciles.
    private var pendingSequence: UInt64 = 0
    /// The highest contiguous event-log `sequence` applied per conversation — the frontier passed to
    /// `GetDelta` as `after_sequence`. Zero means "not yet established"; a catch-up seeds it, after
    /// which live events advance it and gap-detect against it. Distinct from a message's `MessageId`
    /// and from any per-message `eventSequence`.
    private var appliedCursorByConversation: [ConversationID: UInt64] = [:]
    /// The groups the signed-in user has joined. Derived by the client rather than carried on
    /// ``Conversation``: the chat metadata has no "am I a member" field, so membership is learned from
    /// where the chat came from (the group feed returns only joined chats) and from roster updates
    /// naming the user. Held here rather than on the conversation so a metadata refresh — which
    /// replaces the whole row — cannot clobber it.
    private var joinedGroupIDs: Set<ConversationID> = []
    /// Counts the membership changes the client has recorded itself (joins and leaves), and stamps
    /// each group with the count its latest change reached. A group feed requested before a change
    /// cannot have seen it, so ``setGroupFeed(_:requestedAt:)`` compares against these stamps rather
    /// than trusting the feed.
    private var membershipGeneration: UInt64 = 0
    private var membershipChangedAt: [ConversationID: UInt64] = [:]
    /// Stamps each chat whose archive state a viewer-state update flipped, on the same count, so a
    /// feed's ``groupFeedMark`` orders these too. See ``archiveMoved(since:)``.
    private var archiveChangedAt: [ConversationID: UInt64] = [:]

    /// An optimistic send plus the keys that place it in the transcript: `anchor` is the newest
    /// confirmed server id at send time (the row this send sits after), `sequence` is its send order.
    private struct PendingEntry: Sendable {
        var message: ConversationMessage
        /// Re-anchored upward when an earlier-but-later-confirming sibling reconciles, so send order
        /// holds regardless of which concurrent send the server confirms first.
        var anchor: UInt64
        let sequence: UInt64
        /// The server answered this send DENIED, so no server copy is it; cleared when it's sent again.
        var refused = false
    }

    /// The signed-in user, whose READ pointer a server copy is never allowed to lower. Nil in tests
    /// that don't exercise read pointers.
    public let selfUserID: UserID?
    /// Self READ pointers the server has not acknowledged yet, keyed by conversation: a local advance
    /// whose `AdvancePointer` hasn't succeeded, or a server copy found behind the local one.
    public private(set) var unsyncedSelfReadPointers: [ConversationID: MessageID] = [:]

    public init(selfUserID: UserID? = nil) {
        self.selfUserID = selfUserID
    }

    /// Replace the feed from a paged load, sorted most-recent-activity first.
    public mutating func setFeed(_ conversations: [Conversation]) {
        let merged = conversations.map { keepingPinSummary(keepingCoverPicture(keepingNewerActivity(keepingSelfReadPointer(seated($0))))) }
        self.conversations = merged.sorted { $0.lastActivity > $1.lastActivity }
        reindex()
    }

    /// Replace one type's conversations from that type's paged feed load,
    /// leaving the other types' conversations in place. Rows of a different
    /// type are ignored — the call describes exactly one type's set.
    ///
    /// Viewer state is ordered by version, as the group feed's upsert orders it: a feed row older
    /// than a stream event or an archive reply would otherwise undo it.
    public mutating func setFeed(_ conversations: [Conversation], type: ConversationType) {
        // Only the incoming rows are merged: re-merging the other types against themselves would
        // read the store's own copy as the server acknowledging an unsynced READ pointer.
        let incoming = conversations.filter { $0.type == type }.map { keepingViewerState(keepingPinSummary(keepingCoverPicture(keepingNewerActivity(keepingSelfReadPointer(seated($0)))))) }
        self.conversations = (self.conversations.filter { $0.type != type } + incoming)
            .sorted { $0.lastActivity > $1.lastActivity }
        reindex()
    }

    /// Upserts one type's conversations, dropping none. Rows of a different type are ignored.
    ///
    /// For a feed read that may omit chats the user still has, such as an inbox read whose archived
    /// folder failed to load: ``setFeed(_:type:)`` would delete every held chat it omits.
    public mutating func mergeFeed(_ conversations: [Conversation], type: ConversationType) {
        for conversation in conversations where conversation.type == type {
            upsert(conversation)
        }
    }

    /// Merge the group feed in, and returns the groups the user is no longer in.
    ///
    /// Deliberately not ``setFeed(_:type:)``: the group feed carries only the groups the user has
    /// *joined*, so it is authoritative for membership but not for presence. A group reached by link
    /// and not joined sits in the store legitimately — it is the chat the join screen is showing — and
    /// a type-scoped replace would delete it out from under that screen. So the feed's groups are
    /// upserted and marked joined, and only a group that was previously joined and is absent from this
    /// feed is dropped: the user left it somewhere else, and the contract says to remove it from the
    /// chat list. The returned ids are those drops, for the caller to mirror in the cache.
    ///
    /// `requestedAt` is the ``groupFeedMark`` read before the feed was requested. A group whose
    /// membership the client changed after that point is newer than the feed's snapshot, so local
    /// membership wins. One joined since stays a member and is left out of the returned drops even if
    /// the feed omits it. One left since stays un-joined even if the feed lists it; its row is kept,
    /// because the screen the user left from still renders its gate from it. Omitting `requestedAt`
    /// treats the feed as requested now.
    @discardableResult
    public mutating func setGroupFeed(_ groups: [Conversation], requestedAt mark: UInt64? = nil) -> Set<ConversationID> {
        let mark = mark ?? membershipGeneration
        let changedSince = Set(membershipChangedAt.filter { $0.value > mark }.keys)
        let joinedSince = changedSince.intersection(joinedGroupIDs)
        let leftSince = changedSince.subtracting(joinedGroupIDs)
        let joined = Set(groups.map(\.id))
        let departed = joinedGroupIDs.subtracting(joined).subtracting(joinedSince)
        conversations.removeAll { $0.type == .group && departed.contains($0.id) }
        reindex()
        joinedGroupIDs = joined.subtracting(leftSince).union(joinedSince)
        for group in groups {
            upsert(group)
        }
        return departed
    }

    /// Upserts `groups` and marks each joined, dropping nothing.
    ///
    /// For a read that lists only some joined groups, such as the archived folder on its own: it says
    /// nothing about the groups it omits, so ``setGroupFeed(_:requestedAt:)`` would read their absence
    /// as departures. A group left after `requestedAt` stays un-joined, as there.
    public mutating func mergeGroupFeed(_ groups: [Conversation], requestedAt mark: UInt64? = nil) {
        let mark = mark ?? membershipGeneration
        let leftSince = Set(membershipChangedAt.filter { $0.value > mark }.keys).subtracting(joinedGroupIDs)
        for group in groups where group.type == .group {
            // Before the upsert, which keeps the viewer from an older roster only when they are a member.
            if !leftSince.contains(group.id) {
                joinedGroupIDs.insert(group.id)
            }
            upsert(group)
        }
    }

    /// How far apart an incoming server copy and a pending optimistic send may be (in either
    /// direction, to absorb client/server clock skew) and still be treated as the same message. Wide
    /// enough for skew, tight enough that an unrelated old history message with identical text never
    /// reconciles a fresh pending send.
    private static let pendingReconcileWindow: TimeInterval = 5 * 60

    // MARK: - Transcript overlay

    /// Interleaves the conversation's optimistic overlay onto a caller-supplied confirmed window (read
    /// from the database) — each pending row right after the confirmed row it was sent after (its
    /// anchor), ties by send sequence, trailing pending after the last confirmed row. Ordering by the
    /// server `MessageId` anchor — not wall-clock dates — means a fresh send lands at the tail (immune
    /// to clock skew), a failed send keeps its place as newer messages arrive, and out-of-order
    /// reconciles never reshuffle.
    public func displayedMessages(for conversationID: ConversationID, over confirmed: [ConversationMessage]) -> [ConversationMessage] {
        let confirmed = overlaid(confirmed, in: conversationID)
        guard let pending = pendingByConversation[conversationID], !pending.isEmpty else { return confirmed }

        // An anchor of 0 means the send predates any loaded history — it is the newest thing the user
        // did, so it belongs at the tail with the other unmatched fresh sends, not above history that
        // lands afterward. Sorting it as +∞ places it after every real anchor.
        let effectiveAnchor: (PendingEntry) -> UInt64 = { $0.anchor == 0 ? .max : $0.anchor }
        let ordered = pending.sorted { (effectiveAnchor($0), $0.sequence) < (effectiveAnchor($1), $1.sequence) }
        var result: [ConversationMessage] = []
        result.reserveCapacity(confirmed.count + ordered.count)
        var p = 0
        // A pending anchored older than this window (its anchor row scrolled out of the newest-N slice)
        // belongs above the window, not at the tail — surface it at the head in send order.
        let windowFloor = confirmed.first?.id.value ?? .max
        while p < ordered.count, effectiveAnchor(ordered[p]) < windowFloor {
            result.append(ordered[p].message)
            p += 1
        }
        for message in confirmed {
            result.append(message)
            while p < ordered.count, ordered[p].anchor == message.id.value {
                result.append(ordered[p].message)
                p += 1
            }
        }
        // Anything anchored beyond the last confirmed row (the common fresh-send case, or a send made
        // when no messages were loaded) trails at the end, in send order.
        while p < ordered.count {
            result.append(ordered[p].message)
            p += 1
        }
        return result
    }

    // MARK: - Optimistic (pending) sends

    /// Whether the conversation has an in-flight optimistic send. (Confirmed emptiness is a database
    /// question, answered by the controller.)
    public func hasPendingMessages(for conversationID: ConversationID) -> Bool {
        !(pendingByConversation[conversationID]?.isEmpty ?? true)
    }

    /// Records an optimistic edit or delete. One per message — reissuing replaces the previous entry.
    public mutating func applyMutation(_ entry: MutationEntry, in conversationID: ConversationID) {
        mutationsByConversation[conversationID, default: [:]][entry.messageID] = entry
    }

    /// Removes the overlay, whether because the server confirmed it, overrode it, or refused it.
    public mutating func dropMutation(for messageID: MessageID, in conversationID: ConversationID) {
        mutationsByConversation[conversationID]?.removeValue(forKey: messageID)
        if mutationsByConversation[conversationID]?.isEmpty == true {
            mutationsByConversation.removeValue(forKey: conversationID)
        }
    }

    /// Replaces each stored message that has a live mutation with its optimistic form. A mutation
    /// whose message has already advanced past `expectedSequence` no longer applies: the server's
    /// answer has landed, and whatever it says wins.
    private func overlaid(_ confirmed: [ConversationMessage], in conversationID: ConversationID) -> [ConversationMessage] {
        guard let mutations = mutationsByConversation[conversationID], !mutations.isEmpty else { return confirmed }

        return confirmed.map { message in
            guard let entry = mutations[message.id], message.eventSequence <= entry.expectedSequence else {
                return message
            }
            switch entry.kind {
            case .edited(let text):
                // The stamp only drives the "Edited" marker, so the message's own date stands in for
                // the server's — using a live clock here would make the store's output time-dependent.
                // A photo's edit is its caption: the photo stays.
                if case .media(let attachments, _) = message.content {
                    return message.replacingContent(
                        .media(attachments, caption: text),
                        lastEditedTs: message.lastEditedTs ?? message.date
                    )
                }
                return message.replacingContent(
                    .text(text),
                    lastEditedTs: message.lastEditedTs ?? message.date,
                    linkPreview: message.linkPreview?.kept(for: text)
                )
            case .deleted:
                // Delete is only ever offered on your own message, so its sender is its deleter.
                return message.replacingContent(
                    .deleted(.init(deletedBy: message.senderID, deletedAt: message.date)),
                    lastEditedTs: message.lastEditedTs
                )
            }
        }
    }

    /// Add an optimistic message the server hasn't confirmed yet, anchored to the caller-supplied
    /// newest confirmed id at send time so the transcript can position it without a wall-clock compare.
    public mutating func insertPending(_ message: ConversationMessage, anchoredTo anchor: UInt64, into conversationID: ConversationID) {
        pendingByConversation[conversationID, default: []].append(PendingEntry(message: message, anchor: anchor, sequence: pendingSequence))
        pendingSequence += 1
    }

    /// The in-flight optimistic message for a client id, if still pending.
    public func pendingMessage(clientMessageID: UUID, in conversationID: ConversationID) -> ConversationMessage? {
        pendingByConversation[conversationID]?.first { $0.message.clientMessageID == clientMessageID }?.message
    }

    /// Move a pending message between sending and failed; `refused` records that the server answered
    /// the send DENIED, which a client-id echo then can't match.
    public mutating func markPending(clientMessageID: UUID, status: SendStatus, refused: Bool = false, in conversationID: ConversationID) {
        guard let index = pendingByConversation[conversationID]?.firstIndex(where: { $0.message.clientMessageID == clientMessageID }) else { return }
        pendingByConversation[conversationID]?[index].message.status = status
        pendingByConversation[conversationID]?[index].refused = refused
    }

    /// Removes a pending message the server never confirmed, so it leaves the transcript instead of
    /// staying as a retryable failure.
    public mutating func discardPending(clientMessageID: UUID, in conversationID: ConversationID) {
        pendingByConversation[conversationID]?.removeAll { $0.message.clientMessageID == clientMessageID }
    }

    /// Match a server copy against the pending optimistic sends WITHOUT removing anything, returning
    /// the matched send's client id so the caller can carry that identity onto the persisted confirmed
    /// row (the echo collapses onto the send instead of duplicating it). The pending row is removed
    /// separately — via ``dropPending(clientMessageID:confirmedAt:in:)`` — only after the write that
    /// persists the copy succeeds, so a failed write never loses the send from the transcript. Returns
    /// nil when nothing matches (a counterpart message, or an unrelated history message); `claimed`
    /// excludes sends already matched earlier in the same batch.
    ///
    /// A copy carrying `senderClientMessageID` matches only the send with that client id, whatever its
    /// content or age, and otherwise nothing; a send the server refused is never it. A copy without
    /// one falls back to sender, content and send time; the caller gates that fallback on the id being
    /// a *fresh* server id (not already persisted) so an old identical re-delivery never steals a send.
    public func pendingMatch(for serverCopy: ConversationMessage, in conversationID: ConversationID, excluding claimed: Set<UUID>) -> UUID? {
        guard let pending = pendingByConversation[conversationID] else { return nil }
        if let sentWith = serverCopy.senderClientMessageID {
            // The id isn't unique across senders, so the sender must match too. A miss stores the copy
            // as its own message: content can't overrule the id the server says it was sent with.
            let isOwnSend = pending.contains {
                $0.message.clientMessageID == sentWith && $0.message.senderID == serverCopy.senderID && !$0.refused
            }
            return isOwnSend && !claimed.contains(sentWith) ? sentWith : nil
        }
        let matches = pending.filter {
            $0.message.senderID == serverCopy.senderID
                && $0.message.content == serverCopy.content
                && abs($0.message.date.timeIntervalSince(serverCopy.date)) < Self.pendingReconcileWindow
                && $0.message.clientMessageID.map { !claimed.contains($0) } ?? false
        }
        // Reconcile only an unambiguous match. Two in-flight sends with identical text can't be told
        // apart by content, so leave them for their own send-RPC responses — which key on the exact
        // client id — rather than cross-wiring one send's id onto the other's row.
        guard matches.count == 1 else { return nil }
        return matches[0].message.clientMessageID
    }

    /// Drop a pending send confirmed by the send RPC's own response (keyed on the exact client id) and
    /// re-anchor any later still-pending send to the now-confirmed id, so send order holds even when an
    /// earlier send confirms after a later one.
    public mutating func dropPending(clientMessageID: UUID, confirmedAt confirmedID: MessageID, in conversationID: ConversationID) {
        let reconciledSequence = pendingByConversation[conversationID]?.first { $0.message.clientMessageID == clientMessageID }?.sequence
        pendingByConversation[conversationID]?.removeAll { $0.message.clientMessageID == clientMessageID }
        if let reconciledSequence {
            reanchorLaterSends(after: reconciledSequence, toAtLeast: confirmedID.value, in: conversationID)
        }
    }

    /// After an optimistic send (`sequence`) confirms at `confirmedID`, any still-pending send made
    /// after it (higher sequence) was sent after that now-confirmed row, so re-anchor it to at least
    /// `confirmedID`.
    private mutating func reanchorLaterSends(after sequence: UInt64, toAtLeast confirmedID: UInt64, in conversationID: ConversationID) {
        guard var pending = pendingByConversation[conversationID] else { return }
        for i in pending.indices where pending[i].sequence > sequence && pending[i].anchor < confirmedID {
            pending[i].anchor = confirmedID
        }
        pendingByConversation[conversationID] = pending
    }

    // MARK: - Feed

    /// The signed-in user's READ watermark for a conversation: the higher of the server's copy and
    /// the local advances made since.
    public func selfReadPointer(for conversationID: ConversationID, selfUserID: UserID) -> MessageID? {
        conversation(withID: conversationID)?.selfReadPointer(for: selfUserID)
    }

    /// Advances the signed-in user's READ watermark ahead of the server, and records it as unsynced
    /// until ``didSyncSelfReadPointer(_:in:)`` hears the server took it. Never moves it backward. A
    /// chat the feed hasn't delivered yet still records the unsynced pointer, so it gets sent.
    ///
    /// `unreadSeq` is the stamp of the message at `messageID`, stored with the pointer; nil when the
    /// caller doesn't have that message.
    public mutating func advanceSelfReadPointer(to messageID: MessageID, unreadSeq: UInt64?, in conversationID: ConversationID, selfUserID: UserID) {
        // Self's read time is never surfaced — only the counterpart's receipt shows one — so advance
        // the watermark without a timestamp.
        advanceReadPointer(to: ReadPointerState(value: messageID, unreadSeq: unreadSeq), for: selfUserID, at: nil, in: conversationID)
        if let unsynced = unsyncedSelfReadPointers[conversationID], unsynced >= messageID { return }
        unsyncedSelfReadPointers[conversationID] = messageID
    }

    /// Records that the server holds the self READ pointer at `messageID`, clearing the unsynced
    /// entry unless a later local advance has moved past it.
    public mutating func didSyncSelfReadPointer(_ messageID: MessageID, in conversationID: ConversationID) {
        guard let unsynced = unsyncedSelfReadPointers[conversationID], unsynced <= messageID else { return }
        unsyncedSelfReadPointers[conversationID] = nil
    }

    /// Monotonically advance a member's READ watermark by ``ReadPointerState/merged(_:over:)``; never
    /// moves it backward. `date` is when the pointer was advanced (for the read receipt); it is stored
    /// only when the watermark actually moves.
    private mutating func advanceReadPointer(to pointer: ReadPointerState, for userID: UserID, at date: Date?, in conversationID: ConversationID) {
        guard let convoIndex = position(of: conversationID),
              let memberIndex = conversations[convoIndex].members.firstIndex(where: { $0.userID == userID }) else {
            return
        }
        let held = conversations[convoIndex].members[memberIndex].readPointerState
        let merged = ReadPointerState.merged(pointer, over: held)
        guard merged != held else { return }
        conversations[convoIndex].members[memberIndex].readPointerState = merged
        // A copy that only fills the stamp leaves the watermark, and so its read time, where it was.
        if merged.value != held?.value {
            conversations[convoIndex].members[memberIndex].readPointerTimestamp = date
        }
    }

    /// Flips the hidden flag for a conversation in place, retaining it in the store; no-ops for a conversation not in the feed.
    public mutating func setHidden(_ hidden: Bool, in conversationID: ConversationID) {
        guard let index = position(of: conversationID) else { return }
        conversations[index].isHidden = hidden
    }

    /// Bump a conversation's last activity and re-sort the feed. No-ops for a conversation not in the
    /// feed, and for a date that is not later than the one it holds.
    public mutating func advanceLastActivity(to date: Date, in conversationID: ConversationID) {
        guard let index = position(of: conversationID),
              date > conversations[index].lastActivity else { return }
        conversations[index].lastActivity = date
        sort()
    }

    /// Set the feed row's preview to the caller-supplied newest visible message (computed from the
    /// database), never regressing: an older or equal-versioned candidate is ignored, unless it decrypts
    /// the current one, so a stale re-delivery can't overwrite a newer preview. `force` bypasses the guard for the one legitimate
    /// regression — the newest message was tombstoned, so the preview must fall back to the previous
    /// visible one instead of showing deleted content. Advances `lastActivity` to the new preview's date
    /// when that is later, re-sorting the feed; never moves it back.
    public mutating func setFeedPreview(_ newest: ConversationMessage?, in conversationID: ConversationID, force: Bool = false) {
        guard let newest, let index = position(of: conversationID) else { return }
        if !force,
           let current = conversations[index].lastMessage,
           (current.id, current.eventSequence) >= (newest.id, newest.eventSequence),
           !(current.isUnopened && newest.settles(unopenedWith: current.decryptFailure)
             && (current.id, current.eventSequence) == (newest.id, newest.eventSequence)) { return }
        conversations[index].lastMessage = newest
        // A resume re-reads previews the notification extension wrote, and the row must move with
        // them, as a cold load's `max(storedActivity, lastMessage.date)` does; otherwise it sits at
        // its old position until the feed lands.
        advanceLastActivity(to: newest.date, in: conversationID)
    }

    // MARK: - Live events (cursor + gap detection + feed activity)

    /// Signals whether applying a live event exposed a hole in the sequenced log that must be filled
    /// from `GetDelta`. Only `.chatEvents` can raise `.needsCatchUp`; every other event returns `.none`.
    public enum GapSignal: Sendable, Equatable {
        case none
        case needsCatchUp(ConversationID, after: UInt64)
    }

    /// Apply a live event's non-message effects: catch-up cursor + gap detection, feed activity, read
    /// pointers, and metadata. The confirmed messages themselves are persisted to the database by the
    /// controller — the store no longer holds them. Returns a gap signal so the controller can trigger a
    /// `GetDelta` catch-up when the sequenced log skipped ahead.
    @discardableResult
    public mutating func apply(_ event: ConversationStreamEvent) -> GapSignal {
        switch event {
        case .chatEvents(let conversationID, let events):
            return applyChatEvents(events, into: conversationID)
        case .metadataRefresh(let conversation):
            upsert(conversation)
            return .none
        case .lastActivityChanged(let conversationID, let date):
            advanceLastActivity(to: date, in: conversationID)
            return .none
        case .readPointersChanged(let conversationID, let pointers):
            for pointer in pointers {
                advanceReadPointer(
                    to: ReadPointerState(value: pointer.value, unreadSeq: pointer.unreadSeq),
                    for: pointer.userID,
                    at: pointer.date,
                    in: conversationID
                )
                if pointer.userID == selfUserID {
                    didSyncSelfReadPointer(pointer.value, in: conversationID)
                }
            }
            return .none
        case .typingChanged:
            // Typing is ephemeral UI state held by the controller, never the persisted message store.
            return .none
        case .reactionsChanged:
            // Reactions live on the persisted message rows, which the controller updates; the
            // store holds only the pending overlay.
            return .none
        case .rosterChanged(let conversationID, let updates):
            applyRosterUpdates(updates, in: conversationID)
            return .none
        case .viewerStateChanged(let conversationID, let viewerState):
            applyViewerStateChanged(viewerState, in: conversationID)
            return .none
        case .titleChanged(let conversationID, let title):
            applyTitleChanged(title, in: conversationID)
            return .none
        case .descriptionChanged(let conversationID, let description):
            applyDescriptionChanged(description, in: conversationID)
            return .none
        case .pictureChanged(let conversationID, let picture):
            applyPictureChanged(picture, in: conversationID)
            return .none
        case .coverPictureChanged(let conversationID, let coverPicture):
            applyCoverPictureChanged(coverPicture, in: conversationID)
            return .none
        case .lobbyChanged:
            // Lobby membership is not part of the feed; no consumer holds it yet.
            return .none
        case .rulesChanged(let conversationID, let rules):
            applyRulesChanged(rules, in: conversationID)
            return .none
        case .pinsChanged(let conversationID, _, let summary):
            applyPinsChanged(summary, in: conversationID)
            return .none
        case .paymentRequestsChanged:
            // Request state lives in the app's `PaymentRequests` store, not here; the controller
            // hands the event to it.
            return .none
        }
    }

    /// Returns whether ``apply(_:)`` can change the store for this kind of event, so a caller
    /// holding the store in observed state can skip the kinds that never do.
    public static func canChange(from event: ConversationStreamEvent) -> Bool {
        switch event {
        case .typingChanged, .reactionsChanged, .lobbyChanged, .paymentRequestsChanged:
            false
        case .chatEvents, .metadataRefresh, .lastActivityChanged, .readPointersChanged, .rosterChanged,
             .viewerStateChanged, .titleChanged, .descriptionChanged, .pictureChanged,
             .coverPictureChanged, .rulesChanged, .pinsChanged:
            true
        }
    }

    /// Drops a conversation from the feed entirely — used when the signed-in user leaves (or is
    /// removed from) a group chat. No-ops when the conversation isn't held.
    public mutating func remove(_ conversationID: ConversationID) {
        conversations.removeAll { $0.id == conversationID }
        reindex()
    }

    /// Advance the contiguous event-log frontier while events arrive gapless and flag a gap the moment
    /// one is skipped so the caller catches up via `GetDelta`; bump the feed activity to the newest
    /// `.sent` mutation (an edit/delete carries the message's original low id and must not move the row).
    private mutating func applyChatEvents(_ events: [DecodedChatEvent], into conversationID: ConversationID) -> GapSignal {
        var cursor = appliedCursorByConversation[conversationID] ?? 0
        var newestSent: ConversationMessage?
        var gapAfter: UInt64?

        for event in events.sorted(by: { $0.sequence < $1.sequence }) {
            for case .sent(let message) in event.mutations {
                if newestSent.map({ message.id > $0.id }) ?? true { newestSent = message }
            }

            // Gap-detect only once the frontier is established (a catch-up seeds it); before that, live
            // events are applied by the DB and the initial GetDelta owns the cursor.
            guard gapAfter == nil, cursor > 0 else { continue }
            if event.sequence <= cursor {
                continue // already applied — a duplicate/stale re-delivery, persisted harmlessly
            }
            if event.sequence == cursor + event.count {
                cursor = event.sequence // contiguous — advance the frontier
            } else {
                gapAfter = cursor // hole below this event; stop advancing and catch up from here
            }
        }

        appliedCursorByConversation[conversationID] = cursor
        if let newestSent {
            advanceLastActivity(to: newestSent.date, in: conversationID)
        }
        return gapAfter.map { .needsCatchUp(conversationID, after: $0) } ?? .none
    }

    // MARK: - Event-log catch-up cursor

    /// The frontier to pass as `GetDelta.after_sequence` for a conversation (zero = fetch from the
    /// beginning of the retained log).
    public func appliedCursor(for conversationID: ConversationID) -> UInt64 {
        appliedCursorByConversation[conversationID] ?? 0
    }

    /// Seat the frontier to the head reported by a cleanly-completed `GetDelta` — authoritative even
    /// though the client never observed the intervening contiguous events. Never regresses it.
    public mutating func setAppliedCursor(_ value: UInt64, for conversationID: ConversationID) {
        if value > appliedCursor(for: conversationID) {
            appliedCursorByConversation[conversationID] = value
        }
    }

    /// Discard the frontier (a `RESET_REQUIRED`): the next catch-up re-syncs history and re-establishes
    /// the cursor from a fresh floor.
    public mutating func resetCursor(for conversationID: ConversationID) {
        appliedCursorByConversation[conversationID] = 0
    }

    /// Force the in-memory cursor to a value regardless of monotonicity — used to recover from a failed
    /// message persist by re-seating from the (rolled-back) DB value, so a catch-up refetches the
    /// un-persisted window instead of skipping it.
    public mutating func reseatCursor(_ value: UInt64, for conversationID: ConversationID) {
        appliedCursorByConversation[conversationID] = value
    }

    /// Seed frontiers from the persisted cache at hydrate time. Ignores zero (unestablished) cursors
    /// and never regresses a frontier a sync already moved past the cached one.
    public mutating func seedAppliedCursors(_ cursors: [ConversationID: UInt64]) {
        for (conversationID, cursor) in cursors {
            setAppliedCursor(cursor, for: conversationID)
        }
    }

    // MARK: - Group membership

    /// Whether the signed-in user is a member of this conversation. Always true for a DM — both
    /// parties are members by construction — so callers can ask it of any conversation.
    public func isMember(of conversation: Conversation) -> Bool {
        switch conversation.type {
        case .contactDm, .tipDm: true
        case .group:             joinedGroupIDs.contains(conversation.id)
        }
    }

    /// Read this before requesting a group feed and pass it to ``setGroupFeed(_:requestedAt:)`` when
    /// the response is applied.
    public var groupFeedMark: UInt64 { membershipGeneration }

    /// The chats whose archive state changed after `mark`, a ``groupFeedMark`` read before a feed was
    /// requested. The feed reads the inbox and the archived folder separately, so it may list such a
    /// chat in neither: the inbox read after it moved, the archived read before. A replace must keep
    /// them rather than read their absence as a departure.
    public func archiveMoved(since mark: UInt64) -> Set<ConversationID> {
        Set(archiveChangedAt.filter { $0.value > mark }.keys)
    }

    /// Records that `conversationID` may have changed folder on the server: an archive write for it
    /// came back, whatever the outcome, so a reply lost after the server applied it still counts.
    public mutating func noteArchiveMayHaveMoved(_ conversationID: ConversationID) {
        membershipGeneration += 1
        archiveChangedAt[conversationID] = membershipGeneration
    }

    /// The groups the user has joined, for the caller to persist.
    public var joinedGroups: Set<ConversationID> {
        joinedGroupIDs
    }

    /// Record a join or a leave the client just learned about — from its own Join/Leave call, or from
    /// a roster update naming the user.
    public mutating func setMembership(_ isMember: Bool, in conversationID: ConversationID) {
        if isMember {
            joinedGroupIDs.insert(conversationID)
        } else {
            joinedGroupIDs.remove(conversationID)
        }
        membershipGeneration += 1
        membershipChangedAt[conversationID] = membershipGeneration
    }

    /// Seed memberships from the persisted cache at hydrate time, so a member isn't shown their own
    /// chat gated for as long as the group feed takes to land — or for the whole session offline.
    public mutating func seedMemberships(_ conversationIDs: Set<ConversationID>) {
        joinedGroupIDs.formUnion(conversationIDs)
    }

    // MARK: - Roster updates

    /// Apply roster changes to a chat's cached roster, convergently: in ascending summary version,
    /// dropping any whose version the cache already holds, so delivery order and re-delivery don't
    /// matter. Sorting matters within a batch — applying it in delivery order would drop a lower
    /// version's member change while claiming the higher version's count. No-ops for a chat the store
    /// doesn't hold — a fresh self-join arrives instead via the chat snapshot embedded in
    /// ``RosterChange/joined(member:chat:)``, which the controller inserts as a metadata refresh
    /// because it alone knows whether the signed-in user is the one who joined.
    ///
    /// A joiner the server couldn't identify still advances the summary: `memberCount` is
    /// authoritative regardless of whether the member list could be updated.
    public mutating func applyRosterUpdates(_ updates: [DecodedRosterUpdate], in conversationID: ConversationID) {
        guard let index = position(of: conversationID) else { return }

        for update in updates.sorted(by: { $0.rosterSummary.version < $1.rosterSummary.version }) {
            guard update.rosterSummary.version > conversations[index].rosterSummary.version else { continue }
            switch update.change {
            case .joined(let member, _):
                // Matching on a nil id would overwrite the first unidentified member on the roster.
                if let userID = member.userID {
                    if let existing = conversations[index].members.firstIndex(where: { $0.userID == userID }) {
                        let held = conversations[index].members[existing]
                        conversations[index].members[existing] = userID == selfUserID
                            ? member.keepingReadPointer(of: held)
                            : member
                    } else {
                        conversations[index].members.append(member)
                    }
                }
            case .left(let userID):
                conversations[index].members.removeAll { $0.userID == userID }
            case .membershipChanged:
                // The summary below is the whole change: the member list stays as cached.
                break
            }
            conversations[index].rosterSummary = update.rosterSummary
        }
    }

    /// Apply a viewer-state update convergently: only if the incoming version is greater than the
    /// cached one, mirroring `applyRosterUpdates` — delivery order and re-delivery don't matter.
    /// No-ops for a chat the store doesn't hold.
    public mutating func applyViewerStateChanged(_ viewerState: ConversationViewerState, in conversationID: ConversationID) {
        guard let index = position(of: conversationID) else { return }
        guard viewerState.version > (conversations[index].viewerState?.version ?? 0) else { return }
        let wasArchived = conversations[index].viewerState?.isArchived ?? false
        conversations[index].viewerState = viewerState
        if viewerState.isArchived != wasArchived {
            membershipGeneration += 1
            archiveChangedAt[conversationID] = membershipGeneration
        }
    }

    /// Takes the viewer's permissions from a freshly fetched chat, leaving mute, silence and version as
    /// they are. Permissions are computed by the server and do not advance the viewer-state version, so
    /// ``applyViewerStateChanged(_:in:)`` drops a fetch whose version has not moved. That left a chat
    /// stored before the moderation permissions existed with `canSilence` and `canBan` false for good.
    /// Returns whether anything changed, so the caller knows to persist.
    @discardableResult
    public mutating func refreshViewerPermissions(from fetched: ConversationViewerState, in conversationID: ConversationID) -> Bool {
        guard let index = position(of: conversationID) else { return false }
        let current = conversations[index].viewerState ?? ConversationViewerState()
        guard current.canEdit != fetched.canEdit || current.canSilence != fetched.canSilence || current.canBan != fetched.canBan || current.canInvite != fetched.canInvite || current.canPin != fetched.canPin else {
            return false
        }
        conversations[index].viewerState = ConversationViewerState(
            mute: current.mute,
            canEdit: fetched.canEdit,
            version: current.version,
            silence: current.silence,
            canSilence: fetched.canSilence,
            canBan: fetched.canBan,
            canInvite: fetched.canInvite,
            canPin: fetched.canPin,
            archive: current.archive
        )
        return true
    }

    /// Apply a title change delivered via `MetadataUpdate.TitleChanged`. Best-effort and applied as
    /// received — the update carries no version to compare, unlike ``applyRosterUpdates(_:in:)`` and
    /// ``applyViewerStateChanged(_:in:)`` — so a delayed or reordered delivery can in principle
    /// overwrite a newer title with an older one until the next full refresh corrects it. No-ops for
    /// a chat the store doesn't hold.
    public mutating func applyTitleChanged(_ title: String, in conversationID: ConversationID) {
        guard let index = position(of: conversationID) else { return }
        conversations[index].title = title
    }

    /// Apply a description change delivered via `MetadataUpdate.DescriptionChanged`. An empty string
    /// clears it, matching how ``Conversation/init(_:)`` normalizes the wire's empty string to `nil`.
    /// Same best-effort, no-version caveat as ``applyTitleChanged(_:in:)``. No-ops for a chat the
    /// store doesn't hold.
    public mutating func applyDescriptionChanged(_ description: String, in conversationID: ConversationID) {
        guard let index = position(of: conversationID) else { return }
        conversations[index].description = description.isEmpty ? nil : description
    }

    /// Apply a picture change delivered via `MetadataUpdate.ProfilePictureChanged`. Same best-effort,
    /// no-version caveat as ``applyTitleChanged(_:in:)``. No-ops for a chat the store doesn't hold.
    public mutating func applyPictureChanged(_ picture: ProfilePicture, in conversationID: ConversationID) {
        guard let index = position(of: conversationID) else { return }
        conversations[index].picture = picture
    }

    /// Apply a cover picture change delivered via `MetadataUpdate.CoverPictureChanged`. Same
    /// best-effort, no-version caveat as ``applyTitleChanged(_:in:)``. No-ops for a chat the store
    /// doesn't hold.
    public mutating func applyCoverPictureChanged(_ coverPicture: ProfilePicture, in conversationID: ConversationID) {
        guard let index = position(of: conversationID) else { return }
        conversations[index].coverPicture = coverPicture
    }

    /// Apply a rules change delivered via `MetadataUpdate.RulesChanged`. `rules` replaces the whole set.
    /// Same best-effort, no-version caveat as ``applyTitleChanged(_:in:)``. No-ops for a chat the
    /// store doesn't hold.
    ///
    /// Rules that drop a listener rule this client can't read are refused, keeping the ones held: the
    /// dropped rule would leave a gated group reading as open, and a refetch decodes the same way.
    public mutating func applyRulesChanged(_ rules: ConversationRules, in conversationID: ConversationID) {
        guard !rules.dropsListenerRule,
              let index = position(of: conversationID) else { return }
        conversations[index].rules = rules
    }

    /// Apply a pin summary delivered via `MetadataUpdate.PinsChanged`, or fetched with the chat.
    /// Convergent like ``applyRosterUpdates(_:in:)``: only a version greater than the held one is
    /// kept, so delivery order and re-delivery don't matter. No-ops for a chat the store doesn't hold.
    public mutating func applyPinsChanged(_ summary: ConversationPinSummary, in conversationID: ConversationID) {
        guard let index = position(of: conversationID) else { return }
        guard summary.version > (conversations[index].pinSummary?.version ?? 0) else { return }
        conversations[index].pinSummary = summary
    }

    /// Drops the cached viewer state for a chat the signed-in user just left.
    ///
    /// The server clears mute on leave and restarts the version with it, so this discards the
    /// version too rather than keeping it: a retained higher version would make
    /// ``applyViewerStateChanged(_:in:)`` swallow every update the chat sends after a rejoin.
    public mutating func clearViewerState(in conversationID: ConversationID) {
        guard let index = position(of: conversationID) else { return }
        conversations[index].viewerState = nil
    }

    /// Clears the held lobby flag when the signed-in user withdraws a pending join request or the
    /// server reports they are no longer waiting in the lobby.
    public mutating func clearInLobby(in conversationID: ConversationID) {
        guard let index = position(of: conversationID) else { return }
        conversations[index].inLobby = false
    }

    private mutating func upsert(_ conversation: Conversation) {
        var conversation = keepingViewerState(keepingPinSummary(keepingCoverPicture(keepingNewerActivity(keepingSelfReadPointer(seated(conversation))))))
        if let index = position(of: conversation.id) {
            if conversation.type == .group {
                let held = conversations[index]
                if conversation.rosterSummary.version < held.rosterSummary.version {
                    conversation.members = heldMembers(of: held, refreshedBy: conversation)
                    conversation.rosterSummary = held.rosterSummary
                } else {
                    conversation.members = mergedMembers(conversation.members, over: held.members)
                }
            }
            conversations[index] = conversation
        } else {
            conversations.append(conversation)
        }
        sort()
    }

    /// A group's `incoming` roster laid over the one the store holds: incoming wins per user, and
    /// every other known member is kept. A large group's metadata embeds only a subset of its roster,
    /// so a member missing from it has not left — a departure arrives as a `.left` roster update.
    /// Replacing the list instead would drop members learned from `.joined` updates, and the chat
    /// list would stop naming them as the sender of the last message.
    ///
    /// Runs after ``keepingSelfReadPointer(_:)``, so a viewer entry kept from the stored list is never
    /// read as the server acknowledging the local READ pointer.
    private func mergedMembers(_ incoming: [ConversationMember], over existing: [ConversationMember]) -> [ConversationMember] {
        let incomingIDs = Set(incoming.compactMap(\.userID))
        let retained = existing.filter { member in
            guard let userID = member.userID else { return false }
            return !incomingIDs.contains(userID)
        }
        return incoming + retained
    }

    /// The members of a `held` group when `stale`, a server copy with an older roster version, lands
    /// over it. A roster update applied while the copy was in flight is newer than its member list, so
    /// a member only the copy lists may have left since and is not added. A member on both takes the
    /// copy's record, unless they joined after it was made.
    ///
    /// The viewer follows ``isMember(of:)`` instead: their own join response can be older than the
    /// held roster, and their entry carries the READ pointer.
    private func heldMembers(of held: Conversation, refreshedBy stale: Conversation) -> [ConversationMember] {
        let copies = Dictionary(stale.members.compactMap { member in member.userID.map { ($0, member) } }, uniquingKeysWith: { first, _ in first })
        var members = held.members.map { member in
            guard let userID = member.userID, let copy = copies[userID] else { return member }
            return userID == selfUserID || member.version <= stale.rosterSummary.version ? copy : member
        }
        if let selfUserID, let viewer = copies[selfUserID], isMember(of: held),
           !members.contains(where: { $0.userID == selfUserID }) {
            members.append(viewer)
        }
        return members
    }

    /// `conversation` with a feed preview the row can actually draw: the newest message that still
    /// has content. Server metadata reports the newest message whatever its state, so a delete
    /// arrives here as a tombstone — which renders as a blank row with an unread splat beside it.
    /// A blank system message has nothing to preview either. It falls back to the visible preview the row already carries, and to nothing when there is
    /// none; ``setFeedPreview(_:in:force:)`` then fills it from the database.
    ///
    /// The fallback is skipped when the tombstone replaces the very message the row was previewing,
    /// which would leave deleted content on screen.
    private func seated(_ conversation: Conversation) -> Conversation {
        guard let tombstone = conversation.lastMessage, tombstone.isDeleted || tombstone.isBlankSystem else {
            return conversation
        }
        var conversation = conversation
        let current = self.conversation(withID: conversation.id)?.lastMessage
        conversation.lastMessage = current.flatMap { current in
            !current.isDeleted && current.id != tombstone.id ? current : nil
        }
        return conversation
    }

    /// A server copy with the stored row's `lastActivity` and `lastMessage` kept when they are newer.
    /// A feed or metadata response can be older than a stream event that landed while it was in
    /// flight; taking it as-is would roll the row back, and a launch would show the list move twice.
    private func keepingNewerActivity(_ conversation: Conversation) -> Conversation {
        guard let stored = self.conversation(withID: conversation.id) else { return conversation }
        var conversation = conversation
        if stored.lastActivity > conversation.lastActivity {
            conversation.lastActivity = stored.lastActivity
        }
        if let held = stored.lastMessage, let incoming = conversation.lastMessage,
           (held.id, held.eventSequence) > (incoming.id, incoming.eventSequence) {
            conversation.lastMessage = held
        }
        return conversation
    }

    /// `conversation` with the stored viewer state kept where the incoming copy is not newer. A feed or
    /// metadata response is applied as a whole, so an older one would roll back a mute or silence a
    /// stream event just set, and a feed row that omits the permissions would reset `canSilence` and
    /// `canBan` to false. At an equal version the incoming mute and silence stand, but a permission the
    /// store already holds is not dropped: it is server-computed and does not advance the version, so
    /// only ``refreshViewerPermissions(from:in:)`` lowers one.
    private func keepingViewerState(_ conversation: Conversation) -> Conversation {
        guard let held = self.conversation(withID: conversation.id)?.viewerState else {
            return conversation
        }
        guard let incoming = conversation.viewerState else {
            var conversation = conversation
            conversation.viewerState = held
            return conversation
        }
        var conversation = conversation
        if incoming.version < held.version {
            conversation.viewerState = held
        } else if incoming.version == held.version {
            conversation.viewerState = ConversationViewerState(
                mute: incoming.mute,
                canEdit: incoming.canEdit || held.canEdit,
                version: incoming.version,
                silence: incoming.silence,
                canSilence: incoming.canSilence || held.canSilence,
                canBan: incoming.canBan || held.canBan,
                canInvite: incoming.canInvite || held.canInvite,
                canPin: incoming.canPin || held.canPin,
                archive: incoming.archive
            )
        }
        return conversation
    }

    /// `conversation` with the stored row's cover picture kept when the incoming copy carries none.
    /// The feed RPCs may omit the cover even when one is set, so an unset cover there is "not
    /// reported", not "cleared"; `GetChat` and `coverPictureChanged` are what change it.
    private func keepingCoverPicture(_ conversation: Conversation) -> Conversation {
        guard conversation.coverPicture == nil,
              let held = self.conversation(withID: conversation.id)?.coverPicture else {
            return conversation
        }
        var conversation = conversation
        conversation.coverPicture = held
        return conversation
    }

    /// `conversation` with the stored pin summary kept when the incoming copy carries none or an older
    /// one. Feed and list RPCs may omit the summary, so an unset one there is "not reported", not
    /// "cleared"; `GetChat` and `pinsChanged` are what change it.
    private func keepingPinSummary(_ conversation: Conversation) -> Conversation {
        guard let held = self.conversation(withID: conversation.id)?.pinSummary else {
            return conversation
        }
        if let incoming = conversation.pinSummary, incoming.version >= held.version {
            return conversation
        }
        var conversation = conversation
        conversation.pinSummary = held
        return conversation
    }

    /// `conversation` with the self READ pointer merged over the one the store already holds, by
    /// ``ReadPointerState/merged(_:over:)``. The server never lowers a pointer, so a lower copy means
    /// an advance it hasn't taken yet; that advance is kept and recorded as unsynced for the caller to
    /// re-send. Android's `FeedSyncDelegate` keeps the same max.
    private mutating func keepingSelfReadPointer(_ conversation: Conversation) -> Conversation {
        guard let result = mergedSelfReadPointer(conversation) else { return conversation }
        if let server = result.server, server.value >= result.kept.value {
            didSyncSelfReadPointer(server.value, in: conversation.id)
        } else if unsyncedSelfReadPointers[conversation.id].map({ $0 < result.kept.value }) ?? true {
            unsyncedSelfReadPointers[conversation.id] = result.kept.value
        }
        return result.conversation
    }

    /// `conversation` with the signed-in user's READ pointer as the store will hold it once this copy
    /// is applied. The store itself doesn't change.
    public func mergingSelfReadPointer(into conversation: Conversation) -> Conversation {
        mergedSelfReadPointer(conversation)?.conversation ?? conversation
    }

    /// The signed-in user's READ pointer once `conversation`'s copy is merged over the store's, with
    /// `conversation` carrying it. Nil when the copy has no viewer entry or neither side has a pointer.
    private func mergedSelfReadPointer(_ conversation: Conversation) -> (conversation: Conversation, server: ReadPointerState?, kept: ReadPointerState)? {
        guard let selfUserID,
              let index = conversation.members.firstIndex(where: { $0.userID == selfUserID }) else {
            return nil
        }
        let server = conversation.members[index].readPointerState
        let held = self.conversation(withID: conversation.id)?.members.first { $0.userID == selfUserID }?.readPointerState
        guard let kept = server.map({ ReadPointerState.merged($0, over: held) }) ?? held else { return nil }
        var conversation = conversation
        if kept != server {
            conversation.members[index].readPointerState = kept
            if kept.value != server?.value {
                conversation.members[index].readPointerTimestamp = nil
            }
        }
        return (conversation, server, kept)
    }

    private mutating func sort() {
        conversations.sort { $0.lastActivity > $1.lastActivity }
        reindex()
    }

    // MARK: - Lookup by id

    /// The held conversation with this id, or nil when the store doesn't hold it.
    public func conversation(withID id: ConversationID) -> Conversation? {
        position(of: id).map { conversations[$0] }
    }

    /// Whether the store holds a conversation with this id.
    public func contains(_ id: ConversationID) -> Bool {
        position(of: id) != nil
    }

    private func position(of id: ConversationID) -> Int? {
        guard let index = indexByID[id] else { return nil }
        guard index < conversations.count, conversations[index].id == id else {
            // A mutation that moved rows skipped `reindex()`. Answer correctly anyway.
            assertionFailure("ConversationStore.indexByID is stale")
            return conversations.firstIndex { $0.id == id }
        }
        return index
    }

    private mutating func reindex() {
        indexByID = Dictionary(conversations.enumerated().map { ($1.id, $0) }, uniquingKeysWith: { first, _ in first })
    }
}

private extension ConversationMember {
    /// This server copy with its READ pointer merged over `held`'s by ``ReadPointerState/merged(_:over:)``,
    /// so a copy behind the held pointer doesn't undo an advance the server hasn't taken yet.
    func keepingReadPointer(of held: ConversationMember) -> ConversationMember {
        guard let heldState = held.readPointerState else { return self }
        let kept = readPointerState.map { ReadPointerState.merged($0, over: heldState) } ?? heldState
        guard kept != readPointerState else { return self }
        var member = self
        if kept.value != readPointerState?.value {
            member.readPointerTimestamp = held.readPointerTimestamp
        }
        member.readPointerState = kept
        return member
    }
}
