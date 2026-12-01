//
//  BlocklistControllerTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import Foundation
import FlipcashCore
@testable import Flipcash

@Suite("BlocklistController")
@MainActor
struct BlocklistControllerTests {

    /// A fake blocklist backend capturing calls and returning canned pages.
    final class FakeBlocklisting: BlocklistFetching {
        var page: [BlockedUserProfile] = []
        var blocked: [UserID] = []
        var unblocked: [UserID] = []
        /// When set, `getBlockedUserProfiles(cached:)` throws this instead of returning `page`.
        var error: Error?
        /// How many times the list has been pulled from the backend.
        private(set) var calls = 0
        /// The list the controller showed when it last pulled.
        private(set) var lastCached: [BlockedUserProfile] = []

        /// When true, each pull parks until ``open()``. The latch stays open afterwards so
        /// a pull that arrives late resumes rather than hanging the test.
        var gated = false
        private var isOpen = false
        private var waiting: [CheckedContinuation<Void, Never>] = []

        func open() {
            isOpen = true
            let resuming = waiting
            waiting = []
            resuming.forEach { $0.resume() }
        }

        func getBlockedUserProfiles(cached: [BlockedUserProfile]) async throws -> [BlockedUserProfile] {
            calls += 1
            lastCached = cached
            if gated, !isOpen {
                await withCheckedContinuation { waiting.append($0) }
            }
            if let error { throw error }
            return page
        }
        func block(userID: UserID) async throws { blocked.append(userID) }
        func unblock(userID: UserID) async throws { unblocked.append(userID) }
    }

    private func makeController(_ fake: FakeBlocklisting) -> BlocklistController {
        BlocklistController(fetching: fake, database: .mock)
    }

    @Test("refresh loads the blocklist into memory + cache")
    func refreshPopulates() async {
        let fake = FakeBlocklisting()
        let id = UUID()
        fake.page = [BlockedUserProfile(userID: id, blockedAt: .init(timeIntervalSince1970: 1), displayName: "Fred", avatarBlurhash: nil)]
        let controller = makeController(fake)
        await controller.refresh()
        #expect(controller.blockedUsers.map(\.userID) == [id])
        #expect(controller.isBlocked(id))
    }

    @Test("block calls the backend and inserts optimistically")
    func blockOptimistic() async throws {
        let fake = FakeBlocklisting()
        let controller = makeController(fake)
        let id = UUID()
        try await controller.block(userID: id, displayName: "Fred", avatarBlurhash: "L6")
        #expect(fake.blocked == [id])
        #expect(controller.isBlocked(id))
    }

    @Test("unblock calls the backend and removes optimistically")
    func unblockOptimistic() async throws {
        let fake = FakeBlocklisting()
        let id = UUID()
        fake.page = [BlockedUserProfile(userID: id, blockedAt: .init(timeIntervalSince1970: 1), displayName: "Fred", avatarBlurhash: nil)]
        let controller = makeController(fake)
        await controller.refresh()
        try await controller.unblock(userID: id)
        #expect(fake.unblocked == [id])
        #expect(!controller.isBlocked(id))
    }

    @Test("refresh failure keeps the existing list")
    func refreshFailureKeepsExistingList() async {
        let fake = FakeBlocklisting()
        let id = UUID()
        fake.page = [BlockedUserProfile(userID: id, blockedAt: .init(timeIntervalSince1970: 1), displayName: "Fred", avatarBlurhash: nil)]
        let controller = makeController(fake)
        await controller.refresh()
        #expect(controller.isBlocked(id))

        // Make the next refresh fail — the existing list must survive unchanged.
        fake.error = URLError(.notConnectedToInternet)
        await controller.refresh()
        #expect(controller.blockedUsers.map(\.userID) == [id])
        #expect(controller.isBlocked(id))
    }

    @Test("concurrent refreshes share one backend pass")
    func refreshCoalescesConcurrentCallers() async {
        let fake = FakeBlocklisting()
        fake.gated = true
        let controller = makeController(fake)

        async let first: Void = controller.refresh()
        async let second: Void = controller.refresh()

        // Hold the gate until the first pass has reached the backend and the second has
        // had every chance to open a pass of its own, so a pass it never started is the
        // coalescing working rather than the test releasing too early.
        while fake.calls == 0 { await Task.yield() }
        for _ in 0..<32 { await Task.yield() }
        fake.open()
        _ = await (first, second)

        #expect(fake.calls == 1)
    }

    @Test("a refresh after one finishes runs its own pass")
    func refreshAfterCompletionRefetches() async {
        let fake = FakeBlocklisting()
        let controller = makeController(fake)
        await controller.refresh()
        await controller.refresh()
        #expect(fake.calls == 2)
    }
}

@Suite("FlipBlocklisting profile resolution")
@MainActor
struct BlocklistResolutionTests {

    /// Answers `GetProfiles` requests with canned profiles, recording each request.
    @MainActor
    final class Resolver {
        private(set) var requests: [[UserID]] = []

        /// When set, every request throws.
        var failsEveryRequest = false
        /// Users the server doesn't know, which the response leaves out.
        var omitted: Set<UserID> = []

        /// Returns the profiles in reverse, so a resolver that matched them by position
        /// would put names on the wrong rows.
        func fetch(_ userIDs: [UserID]) async throws -> [Profile] {
            requests.append(userIDs)
            await Task.yield()
            if failsEveryRequest { throw URLError(.timedOut) }
            return userIDs.reversed().filter { !omitted.contains($0) }.map {
                Profile(displayName: Self.name(for: $0), phone: Optional<Phone>.none, email: nil, userID: $0)
            }
        }

        static func name(for userID: UserID) -> String {
            "name-\(userID.uuidString.prefix(8))"
        }
    }

    private func entries(_ count: Int) -> [BlockedUserEntry] {
        (0..<count).map {
            BlockedUserEntry(userID: UUID(), blockedAt: Date(timeIntervalSince1970: TimeInterval(1_000 - $0)))
        }
    }

    private func shown(_ entry: BlockedUserEntry, as name: String) -> BlockedUserProfile {
        BlockedUserProfile(userID: entry.userID, blockedAt: entry.blockedAt, displayName: name, avatarBlurhash: "LEHV6n")
    }

    @Test("101 blocked users resolve in two requests")
    func resolve_101Users_twoRequests() async {
        let resolver = Resolver()
        let blocked = entries(101)

        let profiles = await FlipBlocklisting.resolve(blocked, cached: []) { try await resolver.fetch($0) }

        #expect(resolver.requests.map(\.count) == [100, 1])
        #expect(profiles.count == 101)
    }

    @Test("Each blocked user is asked about once, even when listed twice")
    func resolve_repeatedUser_askedOnce() async {
        let resolver = Resolver()
        let blocked = entries(3)

        _ = await FlipBlocklisting.resolve(blocked + [blocked[0]], cached: []) { try await resolver.fetch($0) }

        #expect(resolver.requests == [blocked.map(\.userID)])
    }

    @Test("Names land on their own rows, in the server's order, whatever order the response uses")
    func resolve_matchesProfilesByUserID() async {
        let resolver = Resolver()
        let blocked = entries(6)

        let profiles = await FlipBlocklisting.resolve(blocked, cached: []) { try await resolver.fetch($0) }

        #expect(profiles.map(\.userID) == blocked.map(\.userID))
        #expect(profiles.map(\.blockedAt) == blocked.map(\.blockedAt))
        #expect(profiles.map(\.displayName) == blocked.map { Resolver.name(for: $0.userID) })
    }

    @Test("A failed request keeps the names already shown and falls back only where there are none")
    func resolve_failedRequest_keepsShownNames() async {
        let resolver = Resolver()
        resolver.failsEveryRequest = true
        let blocked = entries(3)
        let cached = [shown(blocked[0], as: "Ada"), shown(blocked[2], as: "Grace")]

        let profiles = await FlipBlocklisting.resolve(blocked, cached: cached) { try await resolver.fetch($0) }

        #expect(resolver.requests.count == 1)
        #expect(profiles.map(\.userID) == blocked.map(\.userID))
        #expect(profiles.map(\.displayName) == ["Ada", ConversationController.fallbackCounterpartName, "Grace"])
        #expect(profiles[0].avatarBlurhash == "LEHV6n")
    }

    @Test("A user the response leaves out keeps the name already shown")
    func resolve_omittedUser_keepsShownName() async {
        let resolver = Resolver()
        let blocked = entries(2)
        resolver.omitted = [blocked[1].userID]

        let profiles = await FlipBlocklisting.resolve(blocked, cached: [shown(blocked[1], as: "Grace")]) {
            try await resolver.fetch($0)
        }

        #expect(profiles[0].displayName == Resolver.name(for: blocked[0].userID))
        #expect(profiles[1].displayName == "Grace")
    }
}
