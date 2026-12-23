//
//  StoreBootstrapTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import SQLite
import Synchronization
@testable import FlipcashCore
import FlipcashStore

@Suite("Store bootstrap")
struct StoreBootstrapTests: StoreTesting {

    // MARK: - Upgrade keeps rows -

    @Test("a v71 store is adopted with its durable rows, and its cache units are rebuilt")
    func adoptsV71WithoutSteps() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }

        let database = try Database(url: copy.url)

        #expect(database.bootstrap.rebuilt == cacheUnits)
        #expect(database.bootstrap.unrecognized.isEmpty)
        #expect(database.bootstrap.available == Set(StoreUnit.allCases))
        #expect(database.bootstrap.versions == shippedVersions)
        try expectFixtureDurableRows(in: database)
        try expectFixtureTypedReads(in: database)
        for table in cacheUnits.flatMap(\.tables) {
            #expect(try rowCount(table, in: database.reader) == 0, "\(table) should be empty after its unit was rebuilt")
        }
    }

    @Test("a v71 store runs injected chat steps and keeps every row")
    func adoptsV71ThroughSteps() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }

        let database = try Database(url: copy.url, schema: registry(chat: twoChatSteps()))

        #expect(database.bootstrap.versions[.chat] == shippedChat + 2)
        #expect(!database.bootstrap.rebuilt.contains(.chat))
        #expect(try columns(of: "conversation_message", in: database.reader).contains("testFlag"))
        try expectFixtureDurableRows(in: database)
        try expectFixtureTypedReads(in: database)
    }

    @Test("The payer cache upgrade rebuilds only payment requests")
    func rebuildsRequestCache() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        try stampEveryUnit(at: copy.url, overriding: [.paymentRequest: (version: 1, compatible: 1)])

        let database = try Database(url: copy.url)
        #expect(database.bootstrap.rebuilt == [.paymentRequest])
        #expect(try columns(of: "paymentRequest", in: database.reader).contains("ticketPayers"))
        #expect(try rowCount("blocklist", in: database.reader) > 0)
        try expectFixtureDurableRows(in: database)
    }

    @Test("The withdrawal metadata upgrade rebuilds only the activity feed")
    func rebuildsActivityCache() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        try stampEveryUnit(at: copy.url, overriding: [.activity: (version: 1, compatible: 1)])

        let database = try Database(url: copy.url)
        #expect(database.bootstrap.rebuilt == [.activity])
        #expect(try rowCount("activity", in: database.reader) == 0)
        #expect(try rowCount("blocklist", in: database.reader) > 0)
        try expectFixtureDurableRows(in: database)
    }

    @Test("bumping one cache unit empties only that unit")
    func bumpedCacheUnitIsRebuiltAlone() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        try stampEveryUnit(at: copy.url)

        let database = try Database(url: copy.url, schema: registry(bumping: [.userProfile: 2]))

        #expect(database.bootstrap.rebuilt == [.userProfile])
        #expect(database.bootstrap.versions[.userProfile] == 2)
        #expect(try rowCount("user_profile", in: database.reader) == 0)
        #expect(try rowCount("blocklist", in: database.reader) > 0)
        try expectFixtureDurableRows(in: database)
    }

    @Test("a current store opens without taking the write lock")
    func currentStoreSkipsTheWriteLock() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        _ = try Database(url: copy.url)

        let holder = try Connection(copy.url.path)
        try holder.execute("BEGIN IMMEDIATE")
        defer { try? holder.execute("ROLLBACK") }

        let reopened = try Database(url: copy.url)

        #expect(!reopened.bootstrap.tookWriteLock)
        #expect(reopened.bootstrap.rebuilt.isEmpty)
        #expect(reopened.bootstrap.available == Set(StoreUnit.allCases))
    }

    // MARK: - Fresh equals migrated -

    @Test("a fresh store and a migrated v71 store have the same shape", arguments: [false, true])
    func freshEqualsMigrated(withSteps: Bool) throws {
        let schema = withSteps ? registry(chat: twoChatSteps()) : .current
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        let migrated = try Database(url: copy.url, schema: schema)
        let (directory, freshURL) = try temporaryStoreURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fresh = try Database(url: freshURL, schema: schema)

        #expect(fresh.bootstrap.created)
        #expect(fresh.bootstrap.versions == migrated.bootstrap.versions)
        for unit in StoreUnit.allCases {
            #expect(
                try StoreFingerprint.read(unit, from: fresh.reader) == StoreFingerprint.read(unit, from: migrated.reader),
                "\(unit) differs between a fresh and a migrated store"
            )
        }
    }

    @Test("a durable create that leaves out its steps' change doesn't match a migrated store")
    func createMissingAStepDiffersFromMigrated() throws {
        let schema = registry(chat: twoChatSteps(), createChat: createShippedChat)
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        let migrated = try Database(url: copy.url, schema: schema)
        let (directory, freshURL) = try temporaryStoreURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        let fresh = try Database(url: freshURL, schema: schema)

        let freshShape = try StoreFingerprint.read(.chat, from: fresh.reader)
        let migratedShape = try StoreFingerprint.read(.chat, from: migrated.reader)
        #expect(freshShape != migratedShape)
    }

    // MARK: - Legacy shapes -

    @Test("a durable unit whose legacy shape doesn't match is rebuilt alone")
    func unrecognizedDurableUnitIsRebuiltAlone() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        let raw = try Connection(copy.url.path)
        try raw.run("ALTER TABLE groupKeyEnvelope ADD COLUMN extra TEXT")

        let database = try Database(url: copy.url)

        #expect(database.bootstrap.unrecognized == [.groupKeys])
        #expect(database.bootstrap.rebuilt == cacheUnits.union([.groupKeys]))
        #expect(try rowCount("groupKeyEnvelope", in: database.reader) == 0)
        #expect(try rowCount("conversation_message", in: database.reader) == StoreFixtureV71.durableRowCounts["conversation_message"])
        #expect(try rowCount("contact_sync_state", in: database.reader) == 1)
        #expect(try StoreFingerprint.read(.groupKeys, from: database.reader) == StoreBaseline.fingerprint(of: .groupKeys, version: 1))

        let reopened = try Database(url: copy.url)
        #expect(reopened.bootstrap.unrecognized.isEmpty, "the mismatch is found once, not on every open")
        #expect(reopened.bootstrap.rebuilt.isEmpty)
    }

    @Test("an empty file is created as a fresh store", arguments: [false, true])
    func emptyFileIsFresh(withHeader: Bool) throws {
        let (directory, url) = try temporaryStoreURL()
        defer { try? FileManager.default.removeItem(at: directory) }
        if withHeader {
            // A valid database file with a header and no tables.
            let raw = try Connection(url.path)
            try raw.run("PRAGMA user_version = 7")
        } else {
            #expect(FileManager.default.createFile(atPath: url.path, contents: Data()))
        }

        let database = try Database(url: url)

        #expect(database.bootstrap.created)
        #expect(database.bootstrap.rebuilt.isEmpty)
        #expect(database.bootstrap.unrecognized.isEmpty)
        #expect(database.bootstrap.versions == shippedVersions)
        for unit in StoreUnit.allCases {
            #expect(try StoreFingerprint.read(unit, from: database.reader) == StoreBaseline.fingerprint(of: unit, version: StoreSchema.current.version(of: unit)))
        }
    }

    // MARK: - Failing steps -

    @Test("a step that throws partway leaves versions, shape and rows as they were")
    func interruptedStepRollsBack() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        let failing = StoreSchema.Step(shippedChat + 1, kind: .schema, compatible: 1) { db in
            try db.run("ALTER TABLE conversation_message ADD COLUMN halfDone INTEGER")
            throw StepError()
        }

        #expect {
            _ = try Database(url: copy.url, schema: registry(chat: [failing]))
        } throws: { error in
            (error as? StoreBootstrap.UnitFailed)?.unit == .chat
        }

        let raw = try openRaw(copy.url)
        #expect(try tables(in: raw).contains(StoreBootstrap.versionTable) == false, "the version table was created inside the rolled-back transaction")
        #expect(try columns(of: "conversation_message", in: raw).contains("halfDone") == false)
        #expect(try rowCount("conversation_message", in: raw) == StoreFixtureV71.durableRowCounts["conversation_message"])
        #expect(try rowCount("user_profile", in: raw) > 0, "cache units are dropped in the same transaction")

        let retried = try Database(url: copy.url)
        #expect(retried.bootstrap.versions == shippedVersions)
        try expectFixtureDurableRows(in: retried)
    }

    @Test("a throwing step on a stamped store leaves the unit at its recorded version")
    func interruptedStepKeepsRecordedVersion() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        try stampEveryUnit(at: copy.url)
        let failing = StoreSchema.Step(shippedChat + 1, kind: .schema, compatible: 1) { _ in throw StepError() }

        #expect(throws: StoreBootstrap.UnitFailed.self) {
            _ = try Database(url: copy.url, schema: registry(chat: [failing]))
        }

        let raw = try openRaw(copy.url)
        #expect(try recordedVersion(of: .chat, in: raw) == shippedChat)
    }

    // MARK: - Downgrades -

    @Test("a newer durable unit this build can still read is kept")
    func compatibleDowngradeKeepsUnit() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        try stampEveryUnit(at: copy.url, overriding: [.chat: (version: shippedChat + 2, compatible: shippedChat + 1)])
        let buildOneAhead = registry(chat: [StoreSchema.Step(shippedChat + 1, kind: .schema, compatible: 1) { _ in }])

        let database = try Database(url: copy.url, schema: buildOneAhead)

        #expect(database.bootstrap.rebuilt.isEmpty)
        #expect(database.bootstrap.versions[.chat] == shippedChat + 2, "the newer stamp stays")
        #expect(database.bootstrap.available.contains(.chat))
        try expectFixtureDurableRows(in: database)
    }

    @Test("a newer durable unit this build can't read is rebuilt alone")
    func incompatibleDowngradeRebuildsUnit() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        try stampEveryUnit(at: copy.url, overriding: [.chat: (version: shippedChat + 2, compatible: shippedChat + 2)])
        let buildOneAhead = registry(chat: [StoreSchema.Step(shippedChat + 1, kind: .schema, compatible: 1) { db in
            try db.run("ALTER TABLE conversation_message ADD COLUMN testFlag INTEGER NOT NULL DEFAULT 0")
        }])

        let database = try Database(url: copy.url, schema: buildOneAhead)

        #expect(database.bootstrap.rebuilt == [.chat])
        #expect(database.bootstrap.incompatible == [.chat])
        #expect(database.bootstrap.versions[.chat] == shippedChat + 1)
        #expect(try rowCount("conversation_message", in: database.reader) == 0)
        #expect(try columns(of: "conversation_message", in: database.reader).contains("testFlag"))
        #expect(try rowCount("groupKeyEnvelope", in: database.reader) == StoreFixtureV71.durableRowCounts["groupKeyEnvelope"])
    }

    @Test("a cache unit at any other version is rebuilt", arguments: [0, 2])
    func otherCacheVersionIsRebuilt(recorded: Int) throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        try stampEveryUnit(at: copy.url, overriding: [.userProfile: (version: recorded, compatible: recorded)])

        let database = try Database(url: copy.url)

        #expect(database.bootstrap.rebuilt == [.userProfile])
        #expect(database.bootstrap.versions[.userProfile] == 1)
    }

    // MARK: - Concurrency -

    @Test("two opens at once run each step once")
    func concurrentOpensRunStepsOnce() async throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        let runs = Mutex(0)
        let counted = StoreSchema.Step(shippedChat + 1, kind: .schema, compatible: 1) { db in
            runs.withLock { $0 += 1 }
            // Hold the lock long enough that the other open has to wait for it.
            Thread.sleep(forTimeInterval: 0.2)
            try db.run("ALTER TABLE conversation_message ADD COLUMN testFlag INTEGER NOT NULL DEFAULT 0")
        }
        let schema = registry(chat: [counted])
        let url = copy.url

        let reports = try await withThrowingTaskGroup(of: StoreBootstrap.Report.self) { group in
            for _ in 0..<2 {
                group.addTask { try Database(url: url, schema: schema).bootstrap }
            }
            return try await group.reduce(into: []) { $0.append($1) }
        }

        #expect(runs.withLock { $0 } == 1)
        #expect(reports.allSatisfy { $0.versions[.chat] == shippedChat + 1 })
        #expect(reports.filter { !$0.rebuilt.isEmpty }.count == 1, "only the first open rebuilds the cache units")
    }

    // MARK: - Units -

    @Test("bumping rates empties both of its tables")
    func ratesIsOneUnit() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        try stampEveryUnit(at: copy.url)
        let raw = try openRaw(copy.url)
        #expect(try rowCount("rate", in: raw) > 0)
        #expect(try rowCount("verified_rate", in: raw) > 0)

        let database = try Database(url: copy.url, schema: registry(bumping: [.rates: 2]))

        #expect(database.bootstrap.rebuilt == [.rates])
        #expect(try rowCount("rate", in: database.reader) == 0)
        #expect(try rowCount("verified_rate", in: database.reader) == 0)
    }

    // MARK: - Fingerprints -

    @Test("each unit of a fresh store matches the baseline recorded for its current version", arguments: StoreUnit.allCases)
    func freshStoreMatchesCurrentBaseline(unit: StoreUnit) throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }

        let version = StoreSchema.current.version(of: unit)
        let baseline = try #require(StoreBaseline.fingerprint(of: unit, version: version), "no baseline for \(unit) at version \(version)")
        #expect(try StoreFingerprint.read(unit, from: database.reader) == baseline)
    }

    // MARK: - Durable blobs -

    @Test("a photo written at v68, before renditions, reads with its fields and no renditions")
    func v68MediaDecodes() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        // StoredMedia as a v68 build wrote it: MediaAttachment had no `derived` key.
        let v68 = #"{"redacted":false,"caption":"A photo","attachments":[{"blobID":{"data":"QUFBQUFBQUFBQUFBQUFBQQ=="},"sealed":{"senderID":"00000000-0000-0000-0000-00000000000B","plaintextSize":4321},"height":4032,"width":3024,"blurhash":"LEHV6nWB2yk8"}]}"#
        try replaceBlob(in: copy.url, table: "conversation_message", column: "mediaJson", containing: #""caption":"A photo""#, with: v68)

        let database = try Database(url: copy.url)

        let messages = try database.getConversationMessages(conversationID: StoreFixtureV71.groupID)
        let expected = ConversationMessage(
            id: MessageID(value: 21), senderID: StoreFixtureV71.otherID,
            content: .media([
                MediaAttachment(
                    blobID: BlobID(data: Data(repeating: 0x41, count: 16)), width: 3024, height: 4032, blurhash: StoreFixtureV71.blurhash,
                    sealed: SealedBlob(senderID: StoreFixtureV71.otherID, plaintextSize: 4321)
                ),
            ], caption: "A photo"),
            date: StoreFixtureV71.at(210), unreadSeq: 21, eventSequence: 121
        )
        #expect(messages.first { $0.id == expected.id } == expected)
        #expect(messages.count == StoreFixtureV71.expectedGroupMessages.count)
    }

    @Test("viewer state written at v70, before archive, reads with every other field and no archive")
    func v70ViewerStateDecodes() throws {
        let copy = try StoreFixtureCopy()
        defer { copy.remove() }
        // ConversationViewerState as a v70 build wrote it: no `archive` key.
        let v70 = #"{"version":4,"canBan":true,"mute":{"until":{"_0":800000900}},"canInvite":true,"canSilence":true,"canEdit":true,"canPin":true,"silence":{"forever":{}}}"#
        try replaceBlob(in: copy.url, table: "conversation", column: "viewerState", containing: #""archive""#, with: v70)

        let database = try Database(url: copy.url)

        let group = try database.getConversations().first { $0.id == StoreFixtureV71.groupID }
        #expect(group?.viewerState == ConversationViewerState(
            mute: .until(StoreFixtureV71.at(900)), canEdit: true, version: 4, silence: .forever,
            canSilence: true, canBan: true, canInvite: true, canPin: true
        ))
    }

    // MARK: - Helpers -

    /// Overwrites the one `column` value in `table` whose text contains `marker` with `json`'s bytes.
    private func replaceBlob(in url: URL, table: String, column: String, containing marker: String, with json: String) throws {
        let raw = try Connection(url.path)
        try raw.run(
            "UPDATE \(table) SET \(column) = ? WHERE CAST(\(column) AS TEXT) LIKE ?",
            Blob(bytes: Array(json.utf8)), "%\(marker)%"
        )
        #expect(raw.changes == 1, "\(table).\(column) rows rewritten")
    }

    private struct StepError: Error {}

}
