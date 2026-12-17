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
/// the stream's `RosterUpdate`s. Both carry the roster version, which moves up by one per change.
/// The held roster is the newest whole page plus the stream's changes above that page's version,
/// replayed in version order. It confirms anyone only while those changes run unbroken from the
/// page's version and each names who joined or left; a skipped version or an unnamed
/// `membershipChanged` leaves it unconfirmed until a page at or above that version lands from a read
/// that started after the change arrived.
@MainActor
@Observable
final class GroupRosters {

    /// One whole read of a group's roster: the members it listed and the roster version it was read at.
    struct RosterRead: Sendable {
        let members: [ConversationMember]
        let version: UInt64
    }

    typealias GetRoster = @MainActor @Sendable (ConversationID) async throws -> RosterRead

    /// Each chat's newest page, replayed with `changes` into `members`.
    private var members: [ConversationID: [UserID: ConversationMember]] = [:]
    /// The newest page landed for each chat, with the sequence number of the read that fetched it.
    /// A page below it, or at its version from a read that started earlier, is dropped whole.
    private var pages: [ConversationID: (read: Int, page: RosterRead)] = [:]
    /// The stream's changes above each chat's page version, by roster version. Kept for chats not
    /// read yet too, so their first page can be checked against what the stream already saw.
    private var changes: [ConversationID: [UInt64: RosterChange]] = [:]
    /// For each unnamed change, the sequence number of the first read that started after it arrived. A
    /// page at or above that change's version from an earlier read may still list whoever it removed,
    /// so it is dropped whole. Kept while the change is above the held page or an earlier read is
    /// still in flight.
    private var unnamedCoveredFrom: [ConversationID: [UInt64: Int]] = [:]
    /// Members this device removed, at the version they had joined at, so a page that trails the
    /// removal can't bring them back.
    private var removedHere: [ConversationID: [UserID: UInt64]] = [:]

    /// The sequence numbers of each chat's reads in flight. A chat being read for the first time takes
    /// the stream's changes as one already read does.
    private var readsInFlight: [ConversationID: Set<Int>] = [:]
    /// The sequence number the next read takes; reads of every chat share it.
    private var nextRead = 0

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
    /// confirmed there. A private group is pending until its roster has been read, and while the
    /// stream's changes since that read leave it unconfirmed.
    func membership(of userID: UserID, in conversation: Conversation?) -> MembershipCheck {
        guard let conversation, conversation.isPrivate else { return .confirmed }
        guard let roster = members[conversation.id], isConfirmed(conversation.id) else { return .pending }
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

    /// Reads `conversationID`'s roster and holds it with the stream's changes above its version. A
    /// failed read keeps what was held.
    ///
    /// The read pages to exhaustion, so it is the whole roster as of its version, and a held member
    /// it leaves out is gone unless a change above that version brings them back (a ban reaches the
    /// other members as an undisclosed `membershipChanged`, which moves the count and nothing
    /// else). A page below the one held, at its version from a read that started before the held
    /// page's, or at or above an unnamed change from a read that started before that change arrived,
    /// is dropped whole. A first page that can't cover the changes the stream already delivered reads
    /// once more when no other read is in flight.
    func refresh(_ conversationID: ConversationID) async {
        let read = nextRead
        nextRead += 1
        readsInFlight[conversationID, default: []].insert(read)
        defer {
            readsInFlight[conversationID]?.remove(read)
            if readsInFlight[conversationID]?.isEmpty == true { readsInFlight[conversationID] = nil }
            pruneCoverage(conversationID)
        }
        do {
            let page = try await getRoster(conversationID)
            let isFirst = pages[conversationID] == nil
            if let unnamed = unnamedCoveredFrom[conversationID],
               unnamed.contains(where: { version, coveredFrom in version <= page.version && read < coveredFrom }) {
                return
            }
            if let held = pages[conversationID],
               page.version < held.page.version || (page.version == held.page.version && read < held.read) {
                return
            }
            pages[conversationID] = (read, page)
            changes[conversationID] = changes[conversationID]?.filter { $0.key > page.version }
            rebuild(conversationID)
            if isFirst, !isConfirmed(conversationID), readsInFlight[conversationID]?.count == 1 {
                Task { await refresh(conversationID) }
            }
        } catch {
            logger.warning("Failed to read a group roster", metadata: [
                "conversationID": "\(conversationID)",
                "error": "\(error)",
            ])
        }
    }

    /// Records the stream's roster changes and applies them to a roster already read.
    ///
    /// An update at or below the held page's version, or at a version already recorded, is stale
    /// and changes nothing. A later one is replayed onto the page in version order, so one that
    /// arrives late fills the gap it left. An unnamed change, or one that skips a version, leaves
    /// the roster unconfirmed and reads it again if it is read or being read; others are left for
    /// their first read.
    func apply(_ event: ConversationStreamEvent) {
        guard case .rosterChanged(let conversationID, let updates) = event else { return }
        let base = pages[conversationID]?.page.version
        var top = max(base ?? 0, changes[conversationID]?.keys.max() ?? 0)
        var recorded = false
        var reread = false
        for update in updates.sorted(by: { $0.rosterSummary.version < $1.rosterSummary.version }) {
            let version = update.rosterSummary.version
            if let base, version <= base { continue }
            if changes[conversationID]?[version] != nil { continue }
            changes[conversationID, default: [:]][version] = update.change
            recorded = true
            switch update.change {
            case .joined, .left:
                break
            case .membershipChanged:
                // The update names no one, so the list can't be patched. The count has moved, and a
                // list left as it was would still show whoever was removed: stop confirming anyone
                // from it until a page at this version or newer lands from a read started after now.
                unnamedCoveredFrom[conversationID, default: [:]][version] = nextRead
                reread = true
            }
            if top > 0 || base != nil, version > top + 1 { reread = true }
            top = max(top, version)
        }
        guard recorded else { return }
        if members[conversationID] != nil { rebuild(conversationID) }
        if reread, members[conversationID] != nil || readsInFlight[conversationID] != nil {
            Task { await refresh(conversationID) }
        }
    }

    /// Drops `userID` at once, for a removal this device just made. The server sends the host no
    /// departure for it, and the list should change in the same beat as the count.
    func remove(_ userID: UserID, from conversationID: ConversationID) {
        guard let held = members[conversationID]?[userID] else { return }
        members[conversationID]?[userID] = nil
        removedHere[conversationID, default: [:]][userID] = held.version
    }

    /// Whether the held page and the changes above it account for every version up to the newest.
    private func isConfirmed(_ conversationID: ConversationID) -> Bool {
        guard let page = pages[conversationID]?.page else { return false }
        let above = changes[conversationID] ?? [:]
        guard let newest = above.keys.max() else { return true }
        let named = above.values.allSatisfy { change in
            switch change {
            case .joined, .left: true
            case .membershipChanged: false
            }
        }
        return named && UInt64(above.count) == newest - page.version
    }

    /// Drops each unnamed change's read cutoff once the held page covers the change and no read that
    /// started before the change is still in flight; reads that start later are past the cutoff.
    private func pruneCoverage(_ conversationID: ConversationID) {
        let held = pages[conversationID]?.page.version
        let oldestInFlight = readsInFlight[conversationID]?.min()
        unnamedCoveredFrom[conversationID] = unnamedCoveredFrom[conversationID]?.filter { version, coveredFrom in
            guard let held, version <= held else { return true }
            guard let oldestInFlight else { return false }
            return oldestInFlight < coveredFrom
        }
        if unnamedCoveredFrom[conversationID]?.isEmpty == true { unnamedCoveredFrom[conversationID] = nil }
    }

    private func rebuild(_ conversationID: ConversationID) {
        guard let page = pages[conversationID]?.page else { return }
        let removed = removedHere[conversationID] ?? [:]
        var roster: [UserID: ConversationMember] = [:]
        func admit(_ member: ConversationMember) {
            guard let userID = member.userID else { return }
            if let joinedAt = removed[userID], joinedAt >= member.version { return }
            // A page can list someone twice; the entry from their latest join is the one that counts.
            if let held = roster[userID], held.version >= member.version { return }
            roster[userID] = member
        }
        page.members.forEach(admit)
        for (_, change) in (changes[conversationID] ?? [:]).sorted(by: { $0.key < $1.key }) {
            switch change {
            case .joined(let member, _):
                admit(member)
            case .left(let userID):
                roster[userID] = nil
            case .membershipChanged:
                break
            }
        }
        members[conversationID] = roster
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
