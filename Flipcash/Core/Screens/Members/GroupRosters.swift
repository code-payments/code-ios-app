//
//  GroupRosters.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Observation
import FlipcashCore

nonisolated private let logger = Logger(label: "flipcash.group-rosters")

/// Whether a person is on a group's roster, which a private group's host actions wait on.
enum MembershipCheck: Equatable {
    /// On the roster, or in a public group, which has no check.
    case confirmed
    /// A private group's roster hasn't answered yet.
    case pending
    /// The roster was read and the person isn't on it.
    case notMember
    /// The roster couldn't be read.
    case failed
}

/// The members of each private group whose roster has been read this session.
///
/// Read with `GetRoster` when a member opens the group's profile or member list, and kept live with
/// the stream's `RosterUpdate`s. A page can trail the stream, so it never brings back a member the
/// stream already saw leave, and never replaces an entry the stream delivered at a newer version.
/// Both carry the roster version, which moves up by one per change, and nothing older than the
/// newest version seen from either is applied.
@MainActor
@Observable
final class GroupRosters {

    /// One whole read of a group's roster: the members it listed and the roster version it was read at.
    struct RosterRead: Sendable {
        let members: [ConversationMember]
        let version: UInt64
    }

    typealias GetRoster = @MainActor @Sendable (ConversationID) async throws -> RosterRead

    private var members: [ConversationID: [UserID: ConversationMember]] = [:]
    /// The roster version at which each departed member left, so a trailing page can't resurrect them.
    private var departures: [ConversationID: [UserID: UInt64]] = [:]

    /// How many reads of each chat are in flight. The stream's changes apply to a chat being read for
    /// the first time, so its page can be checked against them.
    private var readsInFlight: [ConversationID: Int] = [:]

    /// The sequence number the next read takes; reads of every chat share it.
    private var nextRead = 0
    /// The sequence number of the newest read of each chat whose page has landed. An older read
    /// that lands after it is dropped, so a trailing page can't bring back a member a newer one
    /// left out.
    private var landedRead: [ConversationID: Int] = [:]
    /// Chats whose held roster may still list someone who has been removed, mapped to what a read
    /// must reach to confirm it again: a `membershipChanged` named no one, or the stream skipped a
    /// version, and no read started after it, at that version or newer, has landed yet. The list
    /// still shows; ``membership(of:in:)`` answers ``MembershipCheck/pending`` until then.
    private var unconfirmedUntil: [ConversationID: (read: Int, version: UInt64)] = [:]
    /// The newest roster version each chat's stream or a landed page has reached. The stream can
    /// deliver an update late or out of order, and one at or below this is stale.
    private var rosterVersion: [ConversationID: UInt64] = [:]

    @ObservationIgnored private let getRoster: GetRoster

    init(getRoster: @escaping GetRoster) {
        self.getRoster = getRoster
    }

    /// Whether `conversationID`'s roster has been read at least once.
    func isLoaded(_ conversationID: ConversationID) -> Bool {
        members[conversationID] != nil
    }

    /// What the roster says about `userID` in `conversation`, without reading anything.
    ///
    /// A public group has no check: its roster can be long and paged, so everyone counts as
    /// confirmed there. A private group is pending until its roster has been read.
    func membership(of userID: UserID, in conversation: Conversation?) -> MembershipCheck {
        guard let conversation, conversation.isPrivate else { return .confirmed }
        guard let roster = members[conversation.id], unconfirmedUntil[conversation.id] == nil else { return .pending }
        return roster[userID] != nil ? .confirmed : .notMember
    }

    /// Like ``membership(of:in:)``, reading the roster first when a private group's isn't held. A
    /// read that fails answers ``MembershipCheck/failed``. There is no timeout.
    func checkMembership(of userID: UserID, in conversation: Conversation?) async -> MembershipCheck {
        var result = membership(of: userID, in: conversation)
        if result == .pending, let conversation {
            await refresh(conversation.id)
            result = membership(of: userID, in: conversation)
        }
        return result == .pending ? .failed : result
    }

    /// `conversationID`'s members, `creator` first, then the most recently joined.
    func members(for conversationID: ConversationID, creator: UserID?) -> [ConversationMember] {
        Self.ordered(Array((members[conversationID] ?? [:]).values), creator: creator)
    }

    /// Reads `conversationID`'s roster and merges it into what the stream has delivered. A failed
    /// read keeps what was held, and a roster awaiting a re-read stays unconfirmed.
    ///
    /// The read pages to exhaustion, so it is the whole roster as of its version: a held member it
    /// leaves out is gone unless held from a join above that version (a ban reaches the other members
    /// as an undisclosed `membershipChanged`, which moves the count and nothing else), and is dropped
    /// here. A page from a read older than one already landed is dropped whole, and one below the
    /// version that unconfirmed the roster can't confirm it.
    func refresh(_ conversationID: ConversationID) async {
        let read = nextRead
        nextRead += 1
        readsInFlight[conversationID, default: 0] += 1
        defer {
            readsInFlight[conversationID, default: 1] -= 1
            if readsInFlight[conversationID] == 0 { readsInFlight[conversationID] = nil }
        }
        do {
            let page = try await getRoster(conversationID)
            if let landed = landedRead[conversationID], landed > read { return }
            landedRead[conversationID] = read
            merge(page.members, into: conversationID)
            dropMembers(missingFrom: page, in: conversationID)
            if page.version > rosterVersion[conversationID] ?? 0 {
                rosterVersion[conversationID] = page.version
            }
            if let unconfirmed = unconfirmedUntil[conversationID], read >= unconfirmed.read, page.version >= unconfirmed.version {
                unconfirmedUntil[conversationID] = nil
            }
        } catch {
            logger.warning("Failed to read a group roster", metadata: [
                "conversationID": "\(conversationID)",
                "error": "\(error)",
            ])
        }
    }

    /// Applies the stream's roster changes to any roster already read or being read; others are
    /// left for their first read.
    ///
    /// While a first read is in flight its page may predate a change, so a departure is kept to
    /// filter that page and an unnamed change leaves it unconfirmed. A join waits for a read to
    /// list it, so the roster never becomes a partial list the stream started.
    ///
    /// Each update carries the chat's roster version, which moves up by one per change. An update at
    /// or below the newest version seen from the stream or a landed page is stale and changes
    /// nothing, even for a chat not read yet. One that skips a version means a change never arrived,
    /// so the roster is unconfirmed and read again, as for a `membershipChanged`.
    func apply(_ event: ConversationStreamEvent) {
        guard case .rosterChanged(let conversationID, let updates) = event else { return }
        var reread = false
        for update in updates.sorted(by: { $0.rosterSummary.version < $1.rosterSummary.version }) {
            let version = update.rosterSummary.version
            let previous = rosterVersion[conversationID]
            if let previous, version <= previous { continue }
            rosterVersion[conversationID] = version
            guard members[conversationID] != nil || readsInFlight[conversationID] != nil else { continue }
            if let previous, version > previous + 1 { reread = true }
            switch update.change {
            case .joined(let member, _):
                guard members[conversationID] != nil, let userID = member.userID else { continue }
                departures[conversationID]?[userID] = nil
                insert(member, userID: userID, into: conversationID)
            case .left(let userID):
                members[conversationID]?[userID] = nil
                departures[conversationID, default: [:]][userID] = update.rosterSummary.version
            case .membershipChanged:
                // The update names no one, so the list can't be patched. The count has moved, and a
                // list left as it was would still show whoever was removed: stop confirming anyone
                // from it now, and read it again. Only a read started from here can confirm it.
                reread = true
            }
        }
        if reread, let version = rosterVersion[conversationID] {
            unconfirmedUntil[conversationID] = (read: nextRead, version: version)
            Task { await refresh(conversationID) }
        }
    }

    /// Drops `userID` at once, for a removal this device just made. The server sends the host no
    /// departure for it, and the list should change in the same beat as the count.
    func remove(_ userID: UserID, from conversationID: ConversationID) {
        guard let held = members[conversationID]?[userID] else { return }
        members[conversationID]?[userID] = nil
        departures[conversationID, default: [:]][userID] = held.version
    }

    private func dropMembers(missingFrom page: RosterRead, in conversationID: ConversationID) {
        let pageIDs = Set(page.members.compactMap(\.userID))
        for (userID, held) in members[conversationID] ?? [:] where !pageIDs.contains(userID) && held.version <= page.version {
            members[conversationID]?[userID] = nil
        }
    }

    private func merge(_ page: [ConversationMember], into conversationID: ConversationID) {
        if members[conversationID] == nil {
            members[conversationID] = [:]
        }
        let departed = departures[conversationID] ?? [:]
        for member in page {
            guard let userID = member.userID else { continue }
            if let leftAt = departed[userID], leftAt >= member.version { continue }
            insert(member, userID: userID, into: conversationID)
        }
    }

    private func insert(_ member: ConversationMember, userID: UserID, into conversationID: ConversationID) {
        if let held = members[conversationID]?[userID], held.version > member.version { return }
        members[conversationID, default: [:]][userID] = member
    }

    nonisolated static func ordered(_ members: [ConversationMember], creator: UserID?) -> [ConversationMember] {
        members.sorted { lhs, rhs in
            let lhsIsCreator = creator != nil && lhs.userID == creator
            let rhsIsCreator = creator != nil && rhs.userID == creator
            if lhsIsCreator != rhsIsCreator { return lhsIsCreator }
            return (lhs.joinedAt ?? .distantPast) > (rhs.joinedAt ?? .distantPast)
        }
    }
}
