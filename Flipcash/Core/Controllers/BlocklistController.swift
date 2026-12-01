//
//  BlocklistController.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashCore
import FlipcashStore

nonisolated private let logger = Logger(label: "flipcash.blocklist-controller")

/// The backend the controller talks to — abstracted so tests inject a fake.
@MainActor
protocol BlocklistFetching: Sendable {
    /// The server's blocklist resolved to display profiles. A user whose profile can't be read
    /// keeps their entry in `cached`, the list as last shown.
    func getBlockedUserProfiles(cached: [BlockedUserProfile]) async throws -> [BlockedUserProfile]
    func block(userID: UserID) async throws
    func unblock(userID: UserID) async throws
}

/// Owns the user's blocklist: an in-memory list backing the Blocked screen and a
/// persistent cache, refreshed from the server on foreground. Exposes `isBlocked`
/// and optimistic `block`/`unblock`.
@MainActor
@Observable
final class BlocklistController {

    /// Blocked users, most-recently-blocked first.
    private(set) var blockedUsers: [BlockedUserProfile] = []

    @ObservationIgnored private let fetching: any BlocklistFetching
    @ObservationIgnored private let database: Database

    /// Invoked after any change to the blocklist so the conversation feed can
    /// reconcile which chats are hidden.
    @ObservationIgnored var onBlocklistChanged: () -> Void = {}

    /// Whether a refresh has replaced the list with the server's since this controller was made.
    @ObservationIgnored private(set) var hasRefreshed = false

    /// The pass currently in flight, so concurrent callers share one instead of each
    /// opening its own.
    @ObservationIgnored private var refreshTask: Task<Void, Never>?

    init(fetching: any BlocklistFetching, database: Database) {
        self.fetching = fetching
        self.database = database
        blockedUsers = (try? database.getBlockedUsers()) ?? []
    }

    /// Returns whether `userID` is currently in the blocklist.
    func isBlocked(_ userID: UserID) -> Bool {
        blockedUsers.contains { $0.userID == userID }
    }

    /// Pull the authoritative blocklist, resolve display profiles, and atomically
    /// replace both memory and the cache. Best-effort — keeps the cached list on failure.
    ///
    /// A caller arriving while a pass is in flight joins it rather than starting a second.
    /// Bootstrap and the foreground transition both refresh, and on a cold launch they land
    /// close enough together that two passes duplicate every profile round trip the list costs.
    func refresh() async {
        if let refreshTask {
            return await refreshTask.value
        }
        let task = Task { await self.performRefresh() }
        refreshTask = task
        await task.value
        refreshTask = nil
    }

    private func performRefresh() async {
        do {
            let users = try await fetching.getBlockedUserProfiles(cached: blockedUsers)
            blockedUsers = users
            hasRefreshed = true
            onBlocklistChanged()
            try database.replaceBlocklist(users)
        } catch {
            logger.error("Failed to refresh blocklist", metadata: ["error": "\(error)"])
            ErrorReporting.captureError(error, reason: "Failed to refresh blocklist")
        }
    }

    /// Block a user, then optimistically add them so the list + `isBlocked` update
    /// without waiting for a refresh.
    func block(userID: UserID, displayName: String, avatarBlurhash: String?) async throws {
        try await fetching.block(userID: userID)
        // Note: Date() is an approximate local timestamp; it is corrected to the server's blockedAt on the next refresh(), which replaces the whole list.
        let entry = BlockedUserProfile(userID: userID, blockedAt: Date(), displayName: displayName, avatarBlurhash: avatarBlurhash)
        if !isBlocked(userID) {
            blockedUsers.insert(entry, at: 0)
        }
        try? database.upsertBlockedUser(entry)
        onBlocklistChanged()
    }

    /// Unblock a user, then optimistically remove them.
    func unblock(userID: UserID) async throws {
        try await fetching.unblock(userID: userID)
        blockedUsers.removeAll { $0.userID == userID }
        try? database.deleteBlockedUser(userID: userID)
        onBlocklistChanged()
    }
}

// MARK: - Production backend

/// Resolves the server blocklist (userID + blockedAt) into display profiles through
/// `GetProfiles`, and forwards block/unblock to `FlipClient`.
@MainActor
struct FlipBlocklisting: BlocklistFetching {

    let flipClient: FlipClient
    let owner: KeyPair

    func getBlockedUserProfiles(cached: [BlockedUserProfile]) async throws -> [BlockedUserProfile] {
        let blocked = try await flipClient.getBlocklist(owner: owner)
        return await Self.resolve(blocked, cached: cached) { [flipClient, owner] userIDs in
            try await flipClient.fetchProfiles(userIDs: userIDs, owner: owner)
        }
    }

    /// Resolves blocked entries to the display profiles the Blocked list shows, in the
    /// order the server returned them, with one `fetch` per ``ProfileBatch/maxUserIDs`` users.
    ///
    /// A user whose profile can't be read — a failed request, or one the response leaves
    /// out — keeps their name and avatar from `cached`, or the fallback name when it has
    /// none: a blocked user must stay blocked and visible either way.
    static func resolve(
        _ blocked: [BlockedUserEntry],
        cached: [BlockedUserProfile],
        fetch: ([UserID]) async throws -> [Profile]
    ) async -> [BlockedUserProfile] {
        guard !blocked.isEmpty else { return [] }
        let batch = await ProfileBatch.fetch(blocked.map(\.userID), using: fetch)
        let shown = Dictionary(cached.map { ($0.userID, $0) }) { first, _ in first }
        return blocked.map { entry in
            if batch.profiles[entry.userID] == nil, let previous = shown[entry.userID] {
                return BlockedUserProfile(
                    userID: entry.userID,
                    blockedAt: entry.blockedAt,
                    displayName: previous.displayName,
                    avatarBlurhash: previous.avatarBlurhash
                )
            }
            return displayProfile(for: entry, profile: batch.profiles[entry.userID])
        }
    }

    private static func displayProfile(for entry: BlockedUserEntry, profile: Profile?) -> BlockedUserProfile {
        BlockedUserProfile(
            userID: entry.userID,
            blockedAt: entry.blockedAt,
            displayName: profile?.displayName.flatMap { $0.isEmpty ? nil : $0 } ?? ConversationController.fallbackCounterpartName,
            avatarBlurhash: profile?.profilePicture?.thumbnailBlurhash
        )
    }

    func block(userID: UserID) async throws { try await flipClient.blockUser(userID: userID, owner: owner) }
    func unblock(userID: UserID) async throws { try await flipClient.unblockUser(userID: userID, owner: owner) }
}
