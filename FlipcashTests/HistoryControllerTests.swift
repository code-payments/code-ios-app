//
//  HistoryControllerTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
import FlipcashStore
@testable import Flipcash

@MainActor
struct HistoryControllerTests {

    // MARK: - Helpers

    private static func makeCashLinkActivity(
        id: PublicKey = .jeffy,
        state: Activity.State,
        canCancel: Bool,
        title: String,
    ) -> Activity {
        Activity(
            id: id,
            state: state,
            kind: .cashLink,
            title: title,
            exchangedFiat: .mockOne,
            date: .now,
            metadata: .cashLink(
                Activity.CashLinkMetadata(vault: .usdc, canCancel: canCancel)
            )
        )
    }

    private static func makeController(database: Database) -> HistoryController {
        HistoryController(container: .mock, database: database, owner: .mock)
    }

    /// Unwrap the controller's loaded slice. Avoids full `Activity` equality —
    /// `Date` doesn't round-trip through SQLite with full nanosecond precision.
    private static func loadedActivities(_ controller: HistoryController) throws -> [Activity] {
        guard case .loaded(let activities) = controller.loadingState else {
            Issue.record("Expected .loaded state, got \(controller.loadingState)")
            throw TestFailure.notLoaded
        }
        return activities
    }

    private enum TestFailure: Error { case notLoaded }

    // MARK: - Initial state

    @Test("Initial loadingState is .loading before any mint is active")
    func initialStateIsLoading() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let controller = Self.makeController(database: database)
        #expect(controller.loadingState == .loading)
    }

    /// An empty local cache means "we haven't looked yet" until a sync says
    /// otherwise — the wallet withholds its new-user Add Money row on this.
    @Test("Initial syncState is .unknown before the first sync")
    func initialSyncStateIsUnknown() throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let controller = Self.makeController(database: database)
        #expect(controller.syncState == .unknown)
    }

    // MARK: - setActiveMint

    @Test("setActiveMint loads the mint's activities from the local DB")
    func setActiveMintLoadsActivities() async throws {
        let (db, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let pending = Self.makeCashLinkActivity(
            state: .pending, canCancel: true, title: "Sending $1.00",
        )
        try db.insertActivities(activities: [pending])

        let controller = Self.makeController(database: db)
        await controller.setActiveMint(.usdf)

        let activities = try Self.loadedActivities(controller)
        #expect(activities.count == 1)
        #expect(activities[0].id == .jeffy)
        #expect(activities[0].state == .pending)
        #expect(activities[0].cancellableCashLinkMetadata != nil)
    }

    @Test("setActiveMint with the same mint is a no-op — sync() is the refresh path")
    func setActiveMintSameMintDoesNotReload() async throws {
        let (db, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let pending = Self.makeCashLinkActivity(
            state: .pending, canCancel: true, title: "Sending $1.00",
        )
        try db.insertActivities(activities: [pending])

        let controller = Self.makeController(database: db)
        await controller.setActiveMint(.usdf)
        try #require(Self.loadedActivities(controller).first?.state == .pending)

        // Mutate the DB directly. The controller's slice must NOT pick this
        // up from a same-mint setActiveMint call — that's the re-mount-as-no-op
        // contract that prevents redundant DB reads.
        let completed = Self.makeCashLinkActivity(
            state: .completed, canCancel: false, title: "Cancelled $1.00",
        )
        try db.insertActivities(activities: [completed])

        await controller.setActiveMint(.usdf)

        let activities = try Self.loadedActivities(controller)
        #expect(activities.first?.state == .pending)
    }

    @Test("setActiveMint with a different mint switches the slice")
    func setActiveMintSwitchesSlice() async throws {
        let (db, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let usdfActivity = Self.makeCashLinkActivity(
            state: .pending, canCancel: true, title: "Sending $1.00",
        )
        try db.insertActivities(activities: [usdfActivity])

        let controller = Self.makeController(database: db)
        await controller.setActiveMint(.usdf)
        try #require(Self.loadedActivities(controller).count == 1)

        // Switch to a mint with no activities.
        await controller.setActiveMint(.usdc)

        let activities = try Self.loadedActivities(controller)
        #expect(activities.isEmpty)
    }

    // MARK: - reload

    @Test("reload picks up DB writes for the active mint — the post-sync refresh path")
    func reloadReflectsDBWrite() async throws {
        let (db, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let pending = Self.makeCashLinkActivity(
            state: .pending, canCancel: true, title: "Sending $1.00",
        )
        try db.insertActivities(activities: [pending])

        let controller = Self.makeController(database: db)
        await controller.setActiveMint(.usdf)

        // What HistoryController.sync() writes after the backend confirms a
        // cancel — same id, terminal state, no longer cancellable.
        let completed = Self.makeCashLinkActivity(
            state: .completed, canCancel: false, title: "Cancelled $1.00",
        )
        try db.insertActivities(activities: [completed])

        await controller.reload()

        let activities = try Self.loadedActivities(controller)
        #expect(activities.count == 1)
        #expect(activities[0].state == .completed)
        #expect(activities[0].cancellableCashLinkMetadata == nil)
        #expect(activities[0].title == "Cancelled $1.00")
    }

    // MARK: - sync

    private static let pendingEntry = makeCashLinkActivity(state: .pending, canCancel: true, title: "Sending $1.00")
    private static let settledEntry = makeCashLinkActivity(state: .completed, canCancel: false, title: "Sent $1.00")

    /// A controller over one stored pending entry, which `stub` answers for.
    private static func makePendingController(stub: StubHistoryFeed) throws -> (HistoryController, Database) {
        let database = try Database(inMemory: .current)
        try database.insertActivities(activities: [pendingEntry])
        return (HistoryController(database: database, feed: stub.feed), database)
    }

    @Test("Syncs asked for during a slow one run once after it, and its stale answer never replaces the settled entry")
    func sync_duringSlowSync_runsOnceAfter() async throws {
        let stub = StubHistoryFeed(items: [Self.pendingEntry])
        stub.holdsItems = true
        let (controller, database) = try Self.makePendingController(stub: stub)

        controller.sync()
        try await waitUntil { stub.itemRequests == 1 }

        stub.items = [Self.settledEntry]
        controller.sync()
        controller.sync()
        try await Task.sleep(for: .milliseconds(100))
        #expect(stub.itemRequests == 1)

        stub.release()
        try await waitUntil { stub.itemRequests == 2 }
        try await Task.sleep(for: .milliseconds(100))

        #expect(stub.entryRequests == 2)
        #expect(stub.itemRequests == 2)
        #expect(stub.mostItemRequestsAtOnce == 1)
        #expect(try database.getActivity(id: Self.pendingEntry.id)?.state == .completed)
    }

    @Test("A sync after one has finished runs on its own")
    func sync_afterFinishedSync_runsAgain() async throws {
        let stub = StubHistoryFeed(items: [Self.pendingEntry])
        let (controller, _) = try Self.makePendingController(stub: stub)

        controller.sync()
        try await waitUntil { stub.itemRequests == 1 && controller.syncState == .synced }
        controller.sync()
        try await waitUntil { stub.itemRequests == 2 }
    }

    @Test("Repeated syncs share one in flight and wait for a slow one instead of stacking up")
    func repeatedSync_slowServer_neverOverlaps() async throws {
        let stub = StubHistoryFeed(items: [Self.pendingEntry])
        stub.holdsItems = true
        let (controller, _) = try Self.makePendingController(stub: stub)

        controller.sync()
        let polling = Task { await controller.sync(every: .milliseconds(10)) { true } }
        try await waitUntil { stub.itemRequests == 1 }
        try await Task.sleep(for: .milliseconds(200))
        #expect(stub.itemRequests == 1)

        stub.release()
        try await waitUntil { stub.itemRequests >= 3 }
        polling.cancel()
        await polling.value
        #expect(stub.mostItemRequestsAtOnce == 1)
    }

    @Test("Repeated syncs stop once the entry settles")
    func repeatedSync_settled_stops() async throws {
        let stub = StubHistoryFeed(items: [Self.settledEntry])
        let (controller, database) = try Self.makePendingController(stub: stub)

        await controller.sync(every: .milliseconds(10)) {
            (try? database.getActivity(id: Self.pendingEntry.id)?.state) == .pending
        }

        #expect(stub.entryRequests == 1)
        #expect(try database.getActivity(id: Self.pendingEntry.id)?.state == .completed)
    }

    @Test("Cancelling repeated syncs asks for nothing more and lets the one in flight finish")
    func repeatedSync_cancelled_stops() async throws {
        let stub = StubHistoryFeed(items: [Self.settledEntry])
        stub.holdsItems = true
        let (controller, database) = try Self.makePendingController(stub: stub)

        let polling = Task { await controller.sync(every: .milliseconds(10)) { true } }
        try await waitUntil { stub.itemRequests == 1 }
        polling.cancel()
        stub.release()
        await polling.value
        try await Task.sleep(for: .milliseconds(100))

        #expect(stub.entryRequests == 1)
        #expect(try database.getActivity(id: Self.pendingEntry.id)?.state == .completed)
    }
}
