//
//  KnownAuthorDirectory.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import os
import FlipcashCore
import FlipcashStore

nonisolated private let logger = Logger(label: "flipcash.known-authors")

/// Identities for chat senders whose own chat cannot name them.
///
/// A large group embeds only a subset of its roster — `chat.v1.Metadata.members` documents it as
/// one — and the contract carries no roster RPC, so a sender outside that subset arrives as a bare
/// user id and their rows would draw unattributed. ``reload()`` answers from what the device already
/// holds: every chat roster row in the store, and every profile it has fetched. ``resolve(_:)``
/// covers the rest by user id through `Profile.GetProfiles`, which is public for any user, and caches
/// what it gets so the next launch names that sender without a round trip.
@MainActor
@Observable
final class KnownAuthorDirectory {

    /// The loaded table. Replaced wholesale, and only when its contents actually changed.
    private(set) var snapshot: Snapshot = .empty

    /// Reads the local cache. Injected because `Database` opens a real SQLite connection, so there
    /// is no fake to hand a test.
    @ObservationIgnored private let read: @Sendable () throws -> [UserID: ConversationMember]

    /// Sends one `GetProfiles` request for up to ``ProfileBatch/maxUserIDs`` users. Injected for the
    /// same reason `read` is — `FlipClient` holds a live gRPC channel.
    @ObservationIgnored private let fetch: ([UserID]) async throws -> [Profile]

    /// Merges fetched profiles into the local cache, which is what ``reload()`` then reads them back
    /// out of — the fetch and the table stay one source rather than two.
    @ObservationIgnored private let cache: @Sendable ([UserID: Profile]) throws -> Void

    /// Senders already asked about, so a transcript that re-maps mid-fetch does not ask again and a
    /// user the server has no name for, or doesn't know, is asked once rather than on every tick. A
    /// failed request is removed again, and its senders wait out ``retryBackoff`` in ``retryAt``.
    @ObservationIgnored private var requested: Set<UserID> = []

    /// When each sender whose request failed may be asked about again. A view that asks on every
    /// evaluation would otherwise resend them on every redraw for as long as the server fails.
    @ObservationIgnored private var retryAt: [UserID: ContinuousClock.Instant] = [:]

    /// Senders waiting for the next request, in the order they were first asked about.
    @ObservationIgnored private(set) var pending: [UserID] = []

    /// The fetch in flight. Senders asked about while it runs join ``pending`` and go out in its
    /// next request, so a transcript that asks one row at a time still costs one request a window.
    @ObservationIgnored private var drainTask: Task<Void, Never>?

    /// Senders whose profile came back with no display name, held for this launch only. They still
    /// need a row attributed to them — under their handle or the generic fallback — but caching them
    /// would stop a later launch asking again once they have picked a name.
    @ObservationIgnored private var nameless: [UserID: ConversationMember] = [:]

    /// The launch-time read's result, held for ``hydrateIfReady()``; set off the main actor.
    @ObservationIgnored private let preloaded = OSAllocatedUnfairLock<[UserID: ConversationMember]?>(initialState: nil)

    /// The reload in flight, so concurrent requests collapse onto one read of the same store.
    @ObservationIgnored private var reloadTask: Task<Void, Never>?

    /// The current time. Injected so a test can move past ``retryBackoff`` without waiting it out.
    @ObservationIgnored private let now: () -> ContinuousClock.Instant

    /// How long a sender whose request failed waits before it can be asked about again.
    nonisolated static let retryBackoff: Duration = .seconds(30)

    init(
        read: @escaping @Sendable () throws -> [UserID: ConversationMember],
        fetch: @escaping ([UserID]) async throws -> [Profile],
        cache: @escaping @Sendable ([UserID: Profile]) throws -> Void,
        now: @escaping () -> ContinuousClock.Instant = { .now }
    ) {
        self.read = read
        self.fetch = fetch
        self.cache = cache
        self.now = now
    }

    convenience init(database: Database, flipClient: FlipClient, owner: KeyPair) {
        self.init(
            read: { try database.knownMembers() },
            fetch: { try await flipClient.fetchProfiles(userIDs: $0, owner: owner) },
            cache: { try database.mergeUserProfiles($0) }
        )
    }

    /// Starts the first read off the main actor and lands it in ``snapshot`` as soon as it finishes,
    /// so the Chats list takes the table in the same frame it paints the cached feed. Without it the
    /// snapshot is empty until a `.task` runs after that paint, and every group preview redraws with
    /// its sender prefix a moment later.
    ///
    /// The landing is pushed from here rather than left to the screen's `onAppear`, which can fire
    /// before the read has finished and then never asks again.
    func preload() {
        Task.detached { [weak self, read, preloaded] in
            guard let members = try? read() else { return }
            preloaded.withLock { $0 = members }
            await self?.hydrateIfReady()
        }
    }

    /// Lands the ``preload()`` result if it has finished and nothing newer has landed. Never waits.
    func hydrateIfReady() {
        guard snapshot === Snapshot.empty, let members = preloaded.withLock({ $0 }), !members.isEmpty else { return }
        snapshot = Snapshot(membersByUserID: members.merging(nameless) { cached, _ in cached })
    }

    /// Re-reads the local cache off the main thread, landing a new ``snapshot`` only if the table
    /// changed. Safe to call whenever a roster might have moved; a repeat while one is running is
    /// dropped rather than queued.
    func reload() async {
        if let reloadTask {
            await reloadTask.value
            return
        }
        let task = Task { [read] in
            let members = await Task.detached {
                do {
                    return try read()
                } catch {
                    // The transcript falls back to the chat's own roster without it.
                    logger.info("Failed to read known chat authors", metadata: ["error": "\(error)"])
                    return [UserID: ConversationMember]()
                }
            }.value.merging(nameless) { cached, _ in cached }
            guard members != snapshot.membersByUserID else { return }
            snapshot = Snapshot(membersByUserID: members)
        }
        reloadTask = task
        await task.value
        reloadTask = nil
    }

    /// Names the senders ``reload()`` could not, by fetching their profiles and caching them.
    ///
    /// Each sender is asked about once per launch: a chat roster is the cheaper source and wins, so
    /// only the ids it leaves out or holds with no name are fetched, and an id that comes back
    /// nameless is not asked again. A failed request is retried no sooner than ``retryBackoff``
    /// after it failed. Senders go out in `GetProfiles` requests of up to
    /// ``ProfileBatch/maxUserIDs``, one request at a time; a call made while one is in flight waits
    /// for it, and its senders join the next.
    func resolve(_ userIDs: some Sequence<UserID>) async {
        var added = false
        // A cached row with no name is a sender who had none when it was written — the push
        // extension caches those — so it is asked about again rather than trusted for good.
        for userID in userIDs where snapshot.membersByUserID[userID]?.displayName.isEmpty ?? true {
            if let retryAt = retryAt[userID], now() < retryAt { continue }
            guard requested.insert(userID).inserted else { continue }
            retryAt[userID] = nil
            pending.append(userID)
            added = true
        }
        guard added else { return }
        let task = drainTask ?? Task { await drain() }
        drainTask = task
        await task.value
    }

    /// Fetches ``pending`` until it is empty, including senders that join while a request runs.
    private func drain() async {
        while !pending.isEmpty {
            let asked = pending
            pending = []
            await land(ProfileBatch.fetch(asked, using: fetch), asked: asked)
        }
        drainTask = nil
    }

    /// Caches the named profiles in `batch` and reloads, holding nameless ones for this launch.
    private func land(_ batch: ProfileBatch, asked: [UserID]) async {
        if let error = batch.error {
            // Their rows stay unattributed until a request after the backoff names them.
            logger.info("Failed to fetch chat authors' profiles", metadata: [
                "count": "\(batch.failed.count)",
                "error": "\(error)",
            ])
        }
        let failedAt = now()
        var named: [UserID: Profile] = [:]
        var foundNameless = false
        for userID in asked {
            if batch.failed.contains(userID) {
                requested.remove(userID)
                retryAt[userID] = failedAt + Self.retryBackoff
                continue
            }
            guard let profile = batch.profiles[userID] else {
                // A user the server doesn't know, held nameless like one it has no name for, so
                // the transcript doesn't ask again on every tick.
                nameless[userID] = ConversationMember(userID: userID, displayName: "")
                foundNameless = true
                continue
            }
            guard profile.displayName?.isEmpty == false else {
                nameless[userID] = ConversationMember(
                    userID: userID,
                    displayName: "",
                    profilePicture: profile.profilePicture,
                    username: profile.username
                )
                foundNameless = true
                continue
            }
            named[userID] = profile
        }
        guard !named.isEmpty else {
            if foundNameless { await reload() }
            return
        }

        let landed = named
        await Task.detached { [cache] in
            do {
                try cache(landed)
            } catch {
                logger.info("Failed to cache chat authors' profiles", metadata: ["error": "\(error)"])
            }
        }.value

        await reload()
    }

    /// An immutable identity table, compared by identity rather than by contents.
    ///
    /// It is replaced wholesale and only when the underlying rows changed, so two snapshots hold
    /// the same table exactly when they are the same object. That is what makes it cheap enough to
    /// carry in `ConversationLoadCoordinator.Inputs`, which is compared on every observation tick.
    nonisolated final class Snapshot: Equatable, Sendable {

        static let empty = Snapshot(membersByUserID: [:])

        let membersByUserID: [UserID: ConversationMember]

        init(membersByUserID: [UserID: ConversationMember]) {
            self.membersByUserID = membersByUserID
        }

        static func == (lhs: Snapshot, rhs: Snapshot) -> Bool { lhs === rhs }
    }
}
