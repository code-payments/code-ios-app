//
//  ExtensionStoreTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import SQLite
import FlipcashCore
import FlipcashStore
@testable import Flipcash

@Suite("Extension store writes")
struct ExtensionStoreTests: StoreTesting {

    private let owner = try! PublicKey(Data(repeating: 9, count: 32))

    /// A location standing in for the App Group container. Both directories are the same here:
    /// these tests are about what happens once the store has arrived, not about the move.
    private func makeLocation() throws -> StoreLocation {
        let root = FileManager.default.temporaryDirectory
            .appendingPathComponent("extension-store-\(UUID().uuidString)")
        let group = root.appendingPathComponent("group")
        let support = root.appendingPathComponent("support")
        try FileManager.default.createDirectory(at: group, withIntermediateDirectories: true)
        try FileManager.default.createDirectory(at: support, withIntermediateDirectories: true)
        return StoreLocation(directory: group, legacyDirectory: support, isShared: true)
    }

    /// Creates the store the way a logged-in app leaves it: every unit built and stamped current.
    private func seedStore(at location: StoreLocation) throws {
        let database = try Database(url: location.files(owner: owner).database)
        try database.close()
    }

    /// Puts a copy of the v71 fixture where the extension looks for the owner's store.
    private func seedFixture(at location: StoreLocation) throws {
        let fixture = try StoreFixtureCopy()
        defer { fixture.remove() }
        try FileManager.default.copyItem(at: fixture.url, to: location.files(owner: owner).database)
    }

    /// Opens the store the way the app does at login, so its bootstrap stamps every unit, then closes it.
    private func openAsApp(at location: StoreLocation) throws {
        try Database(url: location.files(owner: owner).database).close()
    }

    /// The store's table names, read without a bootstrap. Read-write: a WAL store with no `-shm` can't be opened read-only.
    private func storeTables(at location: StoreLocation) throws -> Set<String> {
        Set(try tables(in: Connection(location.files(owner: owner).database.path)))
    }

    private func recorded(_ unit: StoreUnit, at location: StoreLocation) throws -> Int? {
        let raw = try Connection(location.files(owner: owner).database.path)
        guard try tables(in: raw).contains(StoreBootstrap.versionTable) else { return nil }
        return try recordedVersion(of: unit, in: raw)
    }

    private func message(id: UInt64, text: String, sequence: UInt64 = 1) -> ConversationMessage {
        ConversationMessage(
            id: MessageID(value: id),
            senderID: UUID(),
            content: .text(text),
            date: Date(timeIntervalSince1970: TimeInterval(id)),
            unreadSeq: id,
            eventSequence: sequence
        )
    }

    private func exists(_ url: URL) -> Bool {
        FileManager.default.fileExists(atPath: url.path)
    }

    // MARK: - The guards -

    @Test("no store at the shared location is a no-op, and creates nothing")
    func missingStoreCreatesNothing() throws {
        let location = try makeLocation()
        let files = location.files(owner: owner)

        let outcome = ExtensionStore.perform(owner: owner, units: [.chat], location: location) { _ in
            Issue.record("the body must not run without a store")
        }

        #expect(outcome == .noStore)
        // The point of the guard. An empty store here reads to `StoreMigration` as a finished
        // migration, which would make it delete the legacy store the user's history is still in.
        #expect(!exists(files.database))
        #expect(!exists(files.wal))
        #expect(!exists(files.version))
    }

    @Test("a store with no version file still serves a current unit")
    func versionFileIsNotAnInput() throws {
        let location = try makeLocation()
        try seedStore(at: location)
        try? FileManager.default.removeItem(at: location.files(owner: owner).version)

        let outcome = ExtensionStore.perform(owner: owner, units: [.chat], location: location) { database in
            try database.persistMessages([message(id: 1, text: "kept")], cursor: 0, conversationID: .test(2))
        }

        #expect(outcome == .wrote)
    }

    // MARK: - Units -

    @Test("on a v71 store the extension adopts chat alone, and the app adopts the rest without touching it")
    func extensionAdoptsChatThenAppAdoptsTheRest() throws {
        let location = try makeLocation()
        try seedFixture(at: location)
        let before = try storeTables(at: location)
        let conversationID = ConversationID.test(0x77)

        let outcome = ExtensionStore.perform(owner: owner, units: [.chat], location: location) { database in
            try database.persistMessages([message(id: 1, text: "pushed")], cursor: 0, conversationID: conversationID)
        }

        #expect(outcome == .wrote)
        #expect(try recorded(.chat, at: location) == shippedChat)
        for unit in StoreUnit.allCases where unit != .chat {
            #expect(try recorded(unit, at: location) == nil, "\(unit) has no row until the app opens")
        }
        #expect(try storeTables(at: location) == before.union([StoreBootstrap.versionTable]))

        let app = try Database(url: location.files(owner: owner).database)
        defer { try? app.close() }
        #expect(app.bootstrap.rebuilt == cacheUnits)
        #expect(app.bootstrap.unrecognized.isEmpty)
        #expect(app.bootstrap.versions == shippedVersions)
        #expect(try app.messagesWindow(conversationID: conversationID, limit: 10).map(\.id.value) == [1])
        #expect(try app.getConversationMessages(conversationID: StoreFixtureV71.groupID) == StoreFixtureV71.expectedGroupMessages)
        #expect(try app.getGroupMemberships() == StoreFixtureV71.expectedMemberships)
    }

    @Test("with chat behind by a schema step, the extension runs it and stores the message")
    func extensionRunsSchemaSteps() throws {
        let location = try makeLocation()
        try seedFixture(at: location)
        try openAsApp(at: location)
        let before = try storeTables(at: location)
        let schema = registry(chat: Array(twoChatSteps().prefix(1)))

        let outcome = ExtensionStore.perform(owner: owner, units: [.chat], location: location, schema: schema) { database in
            try database.persistMessages([message(id: 1, text: "pushed")], cursor: 0, conversationID: .test(0x78))
        }

        #expect(outcome == .wrote)
        #expect(try recorded(.chat, at: location) == shippedChat + 1)
        let raw = try Connection(location.files(owner: owner).database.path)
        #expect(try columns(of: "conversation_message", in: raw).contains("testFlag"))
        #expect(try storeTables(at: location) == before)
    }

    @Test("with a row-scanning step pending, the extension reports chat and writes nothing")
    func extensionSkipsScanningSteps() throws {
        let location = try makeLocation()
        try seedFixture(at: location)
        try openAsApp(at: location)
        let before = try storeTables(at: location)
        let conversationID = ConversationID.test(0x79)

        let outcome = ExtensionStore.perform(owner: owner, units: [.chat], location: location, schema: registry(chat: twoChatSteps())) { database in
            Issue.record("the body must not run against a unit this build can't use")
            try database.persistMessages([message(id: 1, text: "dropped")], cursor: 0, conversationID: conversationID)
        }

        #expect(outcome == .versionMismatch(unit: .chat))
        #expect(try recorded(.chat, at: location) == shippedChat)
        let raw = try Connection(location.files(owner: owner).database.path)
        #expect(!(try columns(of: "conversation_message", in: raw).contains("testFlag")))
        #expect(try storeTables(at: location) == before)
    }

    @Test("with user_profile stale, the message is stored and the profile write is skipped")
    func staleCacheUnitBlocksOnlyItsOwnWrites() throws {
        let location = try makeLocation()
        try seedFixture(at: location)
        try openAsApp(at: location)
        let before = try storeTables(at: location)
        let schema = registry(bumping: [.userProfile: 2])

        let stored = ExtensionStore.perform(owner: owner, units: [.chat], location: location, schema: schema) { database in
            try database.persistMessages([message(id: 1, text: "pushed")], cursor: 0, conversationID: .test(0x7A))
        }
        let profile = ExtensionStore.perform(owner: owner, units: [.userProfile], location: location, schema: schema) { _ in
            Issue.record("the body must not write a unit this build can't use")
        }

        #expect(stored == .wrote)
        #expect(profile == .versionMismatch(unit: .userProfile))
        #expect(try recorded(.userProfile, at: location) == 1)
        #expect(try storeTables(at: location) == before)
    }

    @Test("a durable unit that doesn't match its baseline is left for the app")
    func unrecognizedDurableUnitIsUnavailable() throws {
        let location = try makeLocation()
        try seedFixture(at: location)
        let raw = try Connection(location.files(owner: owner).database.path)
        try raw.run("ALTER TABLE conversation_message ADD COLUMN unknownColumn TEXT")
        let before = try storeTables(at: location)

        let outcome = ExtensionStore.perform(owner: owner, units: [.chat], location: location) { _ in
            Issue.record("the body must not run against a unit this build doesn't recognize")
        }

        #expect(outcome == .versionMismatch(unit: .chat))
        #expect(try storeTables(at: location) == before)
    }

    @Test("an empty store file stays empty")
    func emptyFileIsNotBuilt() throws {
        let location = try makeLocation()
        let files = location.files(owner: owner)
        #expect(FileManager.default.createFile(atPath: files.database.path, contents: Data()))

        let outcome = ExtensionStore.perform(owner: owner, units: [.chat], location: location) { _ in
            Issue.record("the body must not run against a store the app hasn't built")
        }

        #expect(outcome == .versionMismatch(unit: .chat))
        #expect(try storeTables(at: location).isEmpty)
    }

    // MARK: - Writing -

    @Test("messages written by the extension are there for the app to read")
    func writesAreVisibleToTheApp() throws {
        let location = try makeLocation()
        try seedStore(at: location)
        let conversationID = ConversationID.test(3)

        let outcome = ExtensionStore.perform(owner: owner, units: [.chat], location: location) { database in
            try database.persistMessages(
                [message(id: 1, text: "first"), message(id: 2, text: "second")],
                cursor: 0,
                conversationID: conversationID
            )
        }
        #expect(outcome == .wrote)

        // Reopened the way the app opens it at login, which is the only read that matters.
        let app = try Database(url: location.files(owner: owner).database)
        let stored = try app.messagesWindow(conversationID: conversationID, limit: 10)
        #expect(stored.count == 2)
        #expect(stored.map(\.id.value).sorted() == [1, 2])
        try app.close()
    }

    @Test("the catch-up cursor does not move")
    func cursorIsNotAdvanced() throws {
        let location = try makeLocation()
        try seedStore(at: location)
        let conversationID = ConversationID.test(4)

        #expect(
            ExtensionStore.perform(owner: owner, units: [.chat], location: location) { database in
                try database.persistMessages([message(id: 9, text: "preview")], cursor: 0, conversationID: conversationID)
            } == .wrote
        )

        // The extension fetched a bounded preview, not a delta. A cursor advanced to it would tell
        // the app it has everything up to that point and make the next sync skip the gap.
        let app = try Database(url: location.files(owner: owner).database)
        #expect(try app.catchupCursor(conversationID: conversationID) == 0)
        try app.close()
    }

    @Test("writing the same preview twice changes nothing")
    func repeatedWritesMerge() throws {
        let location = try makeLocation()
        try seedStore(at: location)
        let conversationID = ConversationID.test(5)
        let batch = [message(id: 1, text: "once"), message(id: 2, text: "twice")]

        for _ in 0..<3 {
            #expect(
                ExtensionStore.perform(owner: owner, units: [.chat], location: location) { database in
                    try database.persistMessages(batch, cursor: 0, conversationID: conversationID)
                } == .wrote
            )
        }

        let app = try Database(url: location.files(owner: owner).database)
        #expect(try app.messagesWindow(conversationID: conversationID, limit: 10).count == 2)
        try app.close()
    }

    @Test("a stale re-delivery does not overwrite a newer stored message")
    func staleDeliveryLoses() throws {
        let location = try makeLocation()
        try seedStore(at: location)
        let conversationID = ConversationID.test(6)

        _ = ExtensionStore.perform(owner: owner, units: [.chat], location: location) { database in
            try database.persistMessages([message(id: 1, text: "edited", sequence: 5)], cursor: 0, conversationID: conversationID)
        }
        _ = ExtensionStore.perform(owner: owner, units: [.chat], location: location) { database in
            try database.persistMessages([message(id: 1, text: "original", sequence: 2)], cursor: 0, conversationID: conversationID)
        }

        let app = try Database(url: location.files(owner: owner).database)
        let stored = try app.messagesWindow(conversationID: conversationID, limit: 10)
        #expect(stored.count == 1)
        if case .text(let text) = stored.first?.content {
            #expect(text == "edited")
        } else {
            Issue.record("expected a text message")
        }
        try app.close()
    }

    // MARK: - Closing -

    @Test("the cycle leaves no write-ahead log behind")
    func storeIsCheckpointedAndClosed() throws {
        let location = try makeLocation()
        try seedStore(at: location)
        let files = location.files(owner: owner)

        #expect(
            ExtensionStore.perform(owner: owner, units: [.chat], location: location) { database in
                try database.persistMessages([message(id: 1, text: "flushed")], cursor: 0, conversationID: .test(7))
            } == .wrote
        )

        // A truncating checkpoint ran and both connections were dropped, so anything left is empty.
        // A log with bytes in it would mean the extension went away still holding the store open —
        // the shape that gets a process killed with `0xdead10cc`.
        let walSize = (try? FileManager.default.attributesOfItem(atPath: files.wal.path)[.size] as? Int) ?? 0
        #expect(walSize == 0)
    }

    @Test("a throwing body still closes the store, and commits nothing")
    func failureStillCloses() throws {
        let location = try makeLocation()
        try seedStore(at: location)
        let conversationID = ConversationID.test(8)

        struct Boom: Error {}
        let outcome = ExtensionStore.perform(owner: owner, units: [.chat], location: location) { database in
            try database.persistMessages([message(id: 1, text: "rolled back")], cursor: 0, conversationID: conversationID)
            throw Boom()
        }

        guard case .failed = outcome else {
            Issue.record("expected a failure, got \(outcome)")
            return
        }

        // `persistMessages` committed its own transaction before the throw, so the row is there.
        // What matters is that the store reopens at all, which it cannot if the cycle leaked a
        // connection or left the file locked.
        let app = try Database(url: location.files(owner: owner).database)
        #expect(try app.messagesWindow(conversationID: conversationID, limit: 10).count == 1)
        try app.close()
    }

    // MARK: - Contention -

    @Test("another process holding the write lock ends the cycle instead of waiting")
    func busyLockGivesUp() throws {
        let location = try makeLocation()
        try seedStore(at: location)
        let files = location.files(owner: owner)

        // Stands in for the app mid-transaction. `BEGIN EXCLUSIVE` takes the write lock and holds
        // it for as long as this connection is alive.
        let holder = try Connection(files.database.path)
        try holder.run("PRAGMA journal_mode = WAL;")
        try holder.run("BEGIN EXCLUSIVE;")
        defer { try? holder.run("ROLLBACK;") }

        let outcome = ExtensionStore.perform(owner: owner, units: [.chat], location: location) { database in
            try database.persistMessages([message(id: 1, text: "contended")], cursor: 0, conversationID: .test(9))
        }

        #expect(outcome == .busy)
    }
}
