//
//  PendingMediaPersistenceTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
import UIKit
import SharedCore
@testable import FlipcashCore
import FlipcashStore
@testable import Flipcash

@MainActor
@Suite("Pending photo persistence")
struct PendingMediaPersistenceTests {

    private let owner = try! PublicKey(Data(repeating: 7, count: 32))
    private let conversationID = ConversationID.test(1)
    private let selfUserID = UUID()

    private func makeDirectory() throws -> URL {
        let url = FileManager.default.temporaryDirectory.appendingPathComponent("pending-media-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: url, withIntermediateDirectories: true)
        return url
    }

    private func jpeg() -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 8, height: 6), format: format).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 6))
        }
    }

    private func blobID(_ name: String) -> BlobID { BlobID(data: Data(name.utf8)) }

    private func entry(stored: UploadedPhoto? = nil, caption: String? = nil, createdAt: Date = .now) -> PendingMediaStore.Entry {
        .init(clientMessageID: UUID(), conversationID: conversationID, createdAt: createdAt, caption: caption, replyTo: MessageID(value: 9), stored: stored)
    }

    private func makeController(
        _ mock: MockConversations,
        database: Database,
        store: PendingMediaStore,
        blob: MockChatMediaBlobStore
    ) -> ConversationController {
        let controller = ConversationController(
            fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
            contactNaming: MockDMContactNaming(),
            database: database,
            owner: .generate()!, selfUserID: selfUserID,
            typingHeartbeatInterval: .seconds(3), incomingTypingExpiry: .seconds(10)
        )
        controller.pendingMedia = store
        controller.restoredPhotoUploader = { _ in ChatMediaUploader(blob: blob) }
        return controller
    }

    private func pendingRows(_ controller: ConversationController) -> [ConversationMessage] {
        controller.messages(for: conversationID).filter { $0.clientMessageID != nil && $0.id == .unassigned }
    }

    private func yield(until condition: () -> Bool) async {
        for _ in 0..<500 where !condition() {
            await Task.yield()
        }
    }

    // MARK: - Store

    @Test("Entries, their photo and their stored state survive a new store over the same directory")
    func roundTrips() throws {
        let directory = try makeDirectory()
        let store = PendingMediaStore(directory: directory, owner: owner)
        let plain = entry(stored: .plain(blobID("a")), caption: "hi")
        let sealed = entry(stored: .sealed(SealedPhoto(blobID: blobID("b"), mimeType: "image/jpeg", sizeBytes: 10, width: 8, height: 6, blurhash: "LEHV6n")))
        let bare = entry()
        for item in [plain, sealed, bare] {
            store.add(item)
            store.writeImage(jpeg(), for: item.clientMessageID)
        }
        store.setStored(.plain(blobID("c")), for: bare.clientMessageID)

        let reloaded = PendingMediaStore(directory: directory, owner: owner)

        #expect(reloaded.entries.map(\.clientMessageID) == [plain, sealed, bare].map(\.clientMessageID))
        #expect(reloaded.entries[0].caption == "hi")
        #expect(reloaded.entries[0].replyTo == MessageID(value: 9))
        #expect(reloaded.entries[0].chatID == conversationID)
        #expect(reloaded.entries[1].stored == sealed.stored)
        #expect(reloaded.entries[2].stored == .plain(blobID("c")))
        #expect(reloaded.imageData(for: reloaded.entries[0]) == store.imageData(for: plain))
    }

    @Test("Another owner's store does not see the entries")
    func ownerScoped() throws {
        let directory = try makeDirectory()
        let store = PendingMediaStore(directory: directory, owner: owner)
        store.add(entry())

        let other = PendingMediaStore(directory: directory, owner: try PublicKey(Data(repeating: 8, count: 32)))

        #expect(other.entries.isEmpty)
    }

    @Test("Removing an entry deletes its photo")
    func removeDeletesFile() throws {
        let store = PendingMediaStore(directory: try makeDirectory(), owner: owner)
        let item = entry()
        store.add(item)
        store.writeImage(jpeg(), for: item.clientMessageID)

        store.remove(clientMessageID: item.clientMessageID)

        #expect(store.entries.isEmpty)
        #expect(store.imageData(for: item) == nil)
    }

    @Test("Sweeping drops an entry with no photo and a photo with no entry")
    func sweepsOrphans() throws {
        let directory = try makeDirectory()
        let store = PendingMediaStore(directory: directory, owner: owner)
        let kept = entry()
        let noFile = entry()
        store.add(kept)
        store.writeImage(jpeg(), for: kept.clientMessageID)
        store.add(noFile)
        let orphan = directory
            .appendingPathComponent("flipcash-\(owner.base58)-pending-media")
            .appendingPathComponent("\(UUID().uuidString).jpg")
        try jpeg().write(to: orphan)

        store.sweepOrphans()

        #expect(store.entries.map(\.clientMessageID) == [kept.clientMessageID])
        #expect(!FileManager.default.fileExists(atPath: orphan.path))
        #expect(PendingMediaStore(directory: directory, owner: owner).entries.count == 1)
    }

    @Test("A manifest that cannot be read is an empty store")
    func unreadableManifestIsEmpty() throws {
        let directory = try makeDirectory()
        try Data("not json".utf8).write(to: directory.appendingPathComponent("flipcash-\(owner.base58)-pending-media.json"))

        #expect(PendingMediaStore(directory: directory, owner: owner).entries.isEmpty)
    }

    // MARK: - Restore

    @Test("A send whose bytes never landed comes back as a failed, retryable row")
    func unstoredEntryRestoresFailed() async throws {
        let store = PendingMediaStore(directory: try makeDirectory(), owner: owner)
        let item = entry(caption: "hi")
        store.add(item)
        let bytes = jpeg()
        store.writeImage(bytes, for: item.clientMessageID)
        let mock = MockConversations()
        let blob = MockChatMediaBlobStore()
        let controller = makeController(mock, database: try Database.makeTemp().database, store: store, blob: blob)

        controller.restorePendingMedia()

        let rows = pendingRows(controller)
        #expect(rows.map(\.status) == [.failed])
        #expect(rows.first?.clientMessageID == item.clientMessageID)
        if case .media(_, let caption) = try #require(rows.first).content {
            #expect(caption == "hi")
        } else {
            Issue.record("expected a media row")
        }
        #expect(rows.first?.repliedTo == MessageID(value: 9))
        #expect(controller.pendingMediaImage(forMessageID: try #require(rows.first?.stableID)) != nil)
        #expect(blob.storeAttempts == 0)

        // Retrying uploads the held bytes as they are.
        await controller.retry(clientMessageID: item.clientMessageID, in: conversationID)

        #expect(blob.storedData == [bytes])
        #expect(mock.sentMedia.count == 1)
        #expect(mock.sentMedia.first?.clientMessageID == item.clientMessageID)
        #expect(pendingRows(controller).isEmpty)
        #expect(store.entries.isEmpty, "confirmed sends leave the store")
    }

    @Test("A first DM photo still requires a seal, and its DM's checks, when retried after relaunch", arguments: [true, false])
    func strictPhotoRetryAfterRestore(checksPass: Bool) async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PendingMediaStore(directory: directory, owner: owner)
        let mock = MockConversations()
        let blob = MockChatMediaBlobStore()
        let database = try Database.makeTemp().database
        let controller = makeController(mock, database: database, store: store, blob: blob)
        let bytes = jpeg()
        let chip = ComposerChip(image: try #require(UIImage(data: bytes)))
        let uploader = ChatMediaUploader(blob: blob, seal: { throw ErrorGetChat.transportFailure })
        chip.restore(encoded: bytes, stored: nil, uploader: uploader)
        let sealed = ConversationController.SealedDMSend(recipient: UUID(), startedWith: .test(7))
        #expect(!(await controller.sendMedia([chip], caption: "hi", to: conversationID, sealedFor: sealed)))

        let reloaded = PendingMediaStore(directory: directory, owner: owner)
        let held = try #require(reloaded.entries.first)
        #expect(held.requiresSeal == true)
        #expect(held.recipient == sealed.recipient)
        #expect(held.startedWith == ConversationID.test(7).data)
        let retryBlob = MockChatMediaBlobStore()
        let restored = makeController(mock, database: database, store: reloaded, blob: retryBlob)
        var checked: [ConversationController.SealedDMSend] = []
        restored.sealedDMSendMayGo = { send, chatID in
            #expect(chatID == conversationID)
            checked.append(send)
            return checksPass
        }
        var sealReads = 0
        restored.restoredPhotoUploader = { _ in
            ChatMediaUploader(blob: retryBlob, seal: {
                sealReads += 1
                return nil
            })
        }
        restored.restorePendingMedia()
        #expect(pendingRows(restored).map(\.clientMessageID) == [held.clientMessageID])

        await restored.retry(clientMessageID: held.clientMessageID, in: conversationID)

        #expect(pendingRows(restored).map(\.status) == [.failed])
        // A DM that stopped passing is refused before its seal is even read.
        #expect(sealReads == (checksPass ? 1 : 0))
        #expect(checked == [sealed])
        #expect(retryBlob.storeAttempts == 0)
        #expect(mock.sentMedia.isEmpty)
    }

    @Test("A first DM photo is checked where it posts, and one refused there is checked again after relaunch", arguments: [true, false])
    func strictPhotoRechecksAtPost(checksPass: Bool) async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PendingMediaStore(directory: directory, owner: owner)
        let mock = MockConversations()
        let database = try Database.makeTemp().database
        let controller = makeController(mock, database: database, store: store, blob: MockChatMediaBlobStore())
        let sealed = ConversationController.SealedDMSend(recipient: UUID(), startedWith: nil)
        var checks = 0
        controller.sealedDMSendMayGo = { send, chatID in
            #expect(send == sealed)
            #expect(chatID == conversationID)
            checks += 1
            return checksPass
        }
        let bytes = jpeg()
        let chip = ComposerChip(image: try #require(UIImage(data: bytes)))
        chip.restore(encoded: bytes, stored: nil, uploader: ChatMediaUploader(blob: MockChatMediaBlobStore()))

        #expect(await controller.sendMedia([chip], caption: "hi", to: conversationID, sealedFor: sealed) == checksPass)
        // Once before the post, and once more inside the send after its seal is ready.
        #expect(checks == (checksPass ? 2 : 1))
        #expect(mock.sentMedia.count == (checksPass ? 1 : 0))
        guard !checksPass else {
            #expect(store.entries.isEmpty)
            return
        }
        #expect(pendingRows(controller).map(\.status) == [.failed])

        // The upload landed, so a relaunch resumes the post, which is checked again and refused.
        let reloaded = PendingMediaStore(directory: directory, owner: owner)
        let held = try #require(reloaded.entries.first)
        #expect(held.stored != nil)
        let restored = makeController(mock, database: database, store: reloaded, blob: MockChatMediaBlobStore())
        var restoredChecks = 0
        restored.sealedDMSendMayGo = { send, _ in
            #expect(send == sealed)
            restoredChecks += 1
            return false
        }
        restored.restorePendingMedia()
        await yield { restoredChecks > 0 && pendingRows(restored).map(\.status) == [.failed] }
        #expect(restoredChecks >= 1)
        #expect(pendingRows(restored).map(\.status) == [.failed])
        #expect(mock.sentMedia.isEmpty)
        #expect(reloaded.entries.map(\.clientMessageID) == [held.clientMessageID])
    }

    /// A first DM photo from a pending DM a private group proved, kept on disk before a relaunch.
    private func coldRosterEntry(stored: UploadedPhoto?) -> PendingMediaStore.Entry {
        var item = entry(stored: stored, caption: "hi")
        item.requiresSeal = true
        item.recipient = UUID()
        item.startedWith = ConversationID.test(7).data
        return item
    }

    private let encryptingPolicy = UploadPolicy(version: "v1", ttl: nil, constraints: [
        .init(pattern: "image/*", maxSizeBytes: 5_000_000, image: .init(maxWidth: 2048, maxHeight: 2048, maxPixels: 0)),
    ], encrypted: .init(maxSizeBytes: 2_000_000, image: .init(maxWidth: 1000, maxHeight: 1000, maxPixels: 0)))

    @Test("A cold-launched first DM photo reads its group's roster before uploading, and a failed read keeps it for a retry")
    func coldRosterRetryLoadsProof() async throws {
        let store = PendingMediaStore(directory: try makeDirectory(), owner: owner)
        let item = coldRosterEntry(stored: nil)
        store.add(item)
        store.writeImage(jpeg(), for: item.clientMessageID)
        let mock = MockConversations()
        let blob = MockChatMediaBlobStore(policy: encryptingPolicy)
        let controller = makeController(mock, database: try Database.makeTemp().database, store: store, blob: blob)
        let seal = ChatSeal(cipher: DefaultChatCipher.shared, groupKey: Data(repeating: 9, count: 32), conversationID: conversationID, selfUserID: selfUserID)
        controller.restoredPhotoUploader = { _ in ChatMediaUploader(blob: blob, seal: { seal }, backoff: []) }
        // After a cold launch nothing holds the group's roster, so the check passes only once it's read.
        var rosterHeld = false
        var readSucceeds = false
        var reads = 0
        controller.sealedDMSendMayGo = { send, _ in
            #expect(send.startedWith == .test(7))
            return rosterHeld
        }
        controller.sealedDMProofLoad = { [conversationID] send, chatID in
            #expect(send.recipient == item.recipient)
            #expect(chatID == conversationID)
            reads += 1
            if readSucceeds { rosterHeld = true }
        }
        controller.restorePendingMedia()
        #expect(pendingRows(controller).map(\.status) == [.failed])

        // The read fails: nothing uploads, and the photo stays on disk for another try.
        await controller.retry(clientMessageID: item.clientMessageID, in: conversationID)
        #expect(reads == 1)
        #expect(blob.encryptedStores.isEmpty)
        #expect(blob.storeAttempts == 0)
        #expect(mock.sentMedia.isEmpty)
        #expect(pendingRows(controller).map(\.status) == [.failed])
        #expect(store.entries.map(\.clientMessageID) == [item.clientMessageID])
        #expect(store.imageData(for: item) != nil)

        // The next retry reads it, uploads sealed and posts.
        readSucceeds = true
        await controller.retry(clientMessageID: item.clientMessageID, in: conversationID)
        // Read before the seal and again before the post.
        #expect(reads == 3)
        #expect(blob.encryptedStores.count == 1)
        #expect(mock.sentMedia.map(\.clientMessageID) == [item.clientMessageID])
        #expect(store.entries.isEmpty)
        #expect(pendingRows(controller).isEmpty)
    }

    @Test("A cold-launched first DM photo whose bytes landed posts only once its group's roster is read", arguments: [true, false])
    func coldRosterResumeWaitsForProof(readsOnResume: Bool) async throws {
        let store = PendingMediaStore(directory: try makeDirectory(), owner: owner)
        let landed = UploadedPhoto.sealed(SealedPhoto(blobID: blobID("landed"), mimeType: "image/jpeg", sizeBytes: 10, width: 8, height: 6, blurhash: "LEHV6n"))
        let item = coldRosterEntry(stored: landed)
        store.add(item)
        store.writeImage(jpeg(), for: item.clientMessageID)
        let mock = MockConversations()
        let blob = MockChatMediaBlobStore()
        let controller = makeController(mock, database: try Database.makeTemp().database, store: store, blob: blob)
        var rosterHeld = false
        var readSucceeds = readsOnResume
        var reads = 0
        controller.sealedDMSendMayGo = { _, _ in rosterHeld }
        controller.sealedDMProofLoad = { _, _ in
            reads += 1
            if readSucceeds { rosterHeld = true }
        }

        controller.restorePendingMedia()

        if readsOnResume {
            await yield { !mock.sentMedia.isEmpty && store.entries.isEmpty }
            #expect(reads == 1)
            #expect(mock.sentMedia.map(\.blobID) == [blobID("landed")])
            #expect(store.entries.isEmpty)
            return
        }
        await yield { reads > 0 && pendingRows(controller).map(\.status) == [.failed] }
        #expect(mock.sentMedia.isEmpty)
        #expect(pendingRows(controller).map(\.status) == [.failed])
        #expect(store.entries.map(\.clientMessageID) == [item.clientMessageID])
        #expect(store.entries.first?.stored == landed)

        // Once the roster can be read, a retry posts the landed bytes without storing them again.
        readSucceeds = true
        await controller.retry(clientMessageID: item.clientMessageID, in: conversationID)
        #expect(mock.sentMedia.map(\.blobID) == [blobID("landed")])
        #expect(blob.storeAttempts == 0)
        #expect(store.entries.isEmpty)
        #expect(pendingRows(controller).isEmpty)
    }

    @Test("A first DM photo kept before its recipient was recorded never posts, even once its bytes landed")
    func strictPhotoWithoutRecipientFailsClosed() async throws {
        let store = PendingMediaStore(directory: try makeDirectory(), owner: owner)
        var item = entry(stored: .plain(blobID("landed")))
        item.requiresSeal = true
        store.add(item)
        store.writeImage(jpeg(), for: item.clientMessageID)
        let mock = MockConversations()
        let blob = MockChatMediaBlobStore()
        let controller = makeController(mock, database: try Database.makeTemp().database, store: store, blob: blob)
        var checks = 0
        controller.sealedDMSendMayGo = { _, _ in
            checks += 1
            return true
        }

        controller.restorePendingMedia()
        await yield { pendingRows(controller).map(\.status) == [.failed] }

        #expect(pendingRows(controller).map(\.status) == [.failed])
        #expect(mock.sentMedia.isEmpty)
        #expect(checks == 0)
        #expect(store.entries.map(\.clientMessageID) == [item.clientMessageID])
    }

    @Test(
        "A retried first DM photo kept before its recipient was recorded stays failed with its JPEG on disk, and never uploads or posts",
        arguments: [false, true]
    )
    func photoWithoutRecipientKeptOnRetry(landed: Bool) async throws {
        let store = PendingMediaStore(directory: try makeDirectory(), owner: owner)
        var item = entry(stored: landed ? .plain(blobID("landed")) : nil, caption: "hi")
        item.requiresSeal = true
        item.startedWith = ConversationID.test(7).data
        store.add(item)
        let bytes = jpeg()
        store.writeImage(bytes, for: item.clientMessageID)
        let mock = MockConversations()
        let blob = MockChatMediaBlobStore(policy: encryptingPolicy)
        let controller = makeController(mock, database: try Database.makeTemp().database, store: store, blob: blob)
        let seal = ChatSeal(cipher: DefaultChatCipher.shared, groupKey: Data(repeating: 9, count: 32), conversationID: conversationID, selfUserID: selfUserID)
        controller.restoredPhotoUploader = { _ in ChatMediaUploader(blob: blob, seal: { seal }, backoff: []) }
        var checks = 0
        var reads = 0
        controller.sealedDMSendMayGo = { _, _ in
            checks += 1
            return true
        }
        controller.sealedDMProofLoad = { _, _ in reads += 1 }
        controller.restorePendingMedia()
        await yield { pendingRows(controller).map(\.status) == [.failed] }

        await controller.retry(clientMessageID: item.clientMessageID, in: conversationID)

        #expect(checks == 0)
        #expect(reads == 0)
        #expect(blob.storeAttempts == 0)
        #expect(blob.encryptedStores.isEmpty)
        #expect(mock.sentMedia.isEmpty)
        #expect(pendingRows(controller).map(\.status) == [.failed])
        // No recipient can be checked, so it never sends, but the user's photo stays where it was.
        #expect(store.entries.map(\.clientMessageID) == [item.clientMessageID])
        #expect(store.imageData(for: item) == bytes)
    }

    @Test(
        "A landed first DM photo kept before its recipient was recorded is never finalized, so a server that would refuse it can't delete its bytes",
        arguments: [BlobRejectionReason.moderation, .corrupt]
    )
    func landedPhotoWithoutRecipientNeverFinalizes(rejection: BlobRejectionReason) async throws {
        let directory = try makeDirectory()
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PendingMediaStore(directory: directory, owner: owner)
        let landed = UploadedPhoto.sealed(SealedPhoto(blobID: blobID("landed"), mimeType: "image/jpeg", sizeBytes: 10, width: 8, height: 6, blurhash: "LEHV6n"))
        var item = entry(stored: landed, caption: "hi")
        item.requiresSeal = true
        item.startedWith = ConversationID.test(7).data
        store.add(item)
        let bytes = jpeg()
        store.writeImage(bytes, for: item.clientMessageID)
        let mock = MockConversations()
        let blob = MockChatMediaBlobStore(policy: encryptingPolicy)
        blob.finalization = .failure(ErrorBlob.rejected(rejection))
        let controller = makeController(mock, database: try Database.makeTemp().database, store: store, blob: blob)
        controller.sealedDMSendMayGo = { _, _ in true }

        controller.restorePendingMedia()
        await yield { blob.finalizationAttempts > 0 }
        await controller.retry(clientMessageID: item.clientMessageID, in: conversationID)
        await yield { blob.finalizationAttempts > 0 }

        #expect(blob.finalizationAttempts == 0)
        #expect(blob.storeAttempts == 0)
        #expect(mock.sentMedia.isEmpty)
        #expect(pendingRows(controller).map(\.status) == [.failed])
        // The manifest still records the landed blob, and the user's JPEG is untouched.
        #expect(store.entries.map(\.clientMessageID) == [item.clientMessageID])
        #expect(store.entries.first?.stored == landed)
        #expect(store.imageData(for: item) == bytes)
        let reloaded = PendingMediaStore(directory: directory, owner: owner)
        #expect(reloaded.entries.first?.stored == landed)
        #expect(reloaded.imageData(for: item) == bytes)
    }

    @Test(
        "A restored first DM photo whose checks stop passing during the policy read or a store backoff stores nothing more, and a later retry still sends",
        arguments: ["policy", "backoff"]
    )
    func restoredPhotoRechecksBeforeEachStore(revokedDuring: String) async throws {
        let store = PendingMediaStore(directory: try makeDirectory(), owner: owner)
        let item = coldRosterEntry(stored: nil)
        store.add(item)
        let bytes = jpeg()
        store.writeImage(bytes, for: item.clientMessageID)
        let mock = MockConversations()
        let blob = MockChatMediaBlobStore(policy: encryptingPolicy)
        let controller = makeController(mock, database: try Database.makeTemp().database, store: store, blob: blob)
        let seal = ChatSeal(cipher: DefaultChatCipher.shared, groupKey: Data(repeating: 9, count: 32), conversationID: conversationID, selfUserID: selfUserID)
        controller.restoredPhotoUploader = { _ in ChatMediaUploader(blob: blob, seal: { seal }, backoff: [.zero]) }
        var allowed = true
        controller.sealedDMSendMayGo = { _, _ in allowed }
        switch revokedDuring {
        case "policy":
            blob.onPolicy = { allowed = false }
        default:
            blob.storeResults = [.failure(ErrorBlob.network(URLError(.networkConnectionLost)))]
            blob.onStore = { allowed = false }
        }
        controller.restorePendingMedia()
        #expect(pendingRows(controller).map(\.status) == [.failed])

        await controller.retry(clientMessageID: item.clientMessageID, in: conversationID)

        // The seal was read while the checks passed; the store attempt after the wait is refused.
        #expect(blob.storeAttempts == (revokedDuring == "policy" ? 0 : 1))
        #expect(blob.encryptedStores.isEmpty)
        #expect(mock.sentMedia.isEmpty)
        #expect(pendingRows(controller).map(\.status) == [.failed])
        #expect(store.entries.map(\.clientMessageID) == [item.clientMessageID])
        #expect(store.imageData(for: item) == bytes)

        // Once the checks pass again, the retry uploads and posts.
        blob.onPolicy = nil
        blob.onStore = nil
        allowed = true
        await controller.retry(clientMessageID: item.clientMessageID, in: conversationID)
        #expect(blob.encryptedStores.count == 1)
        #expect(mock.sentMedia.map(\.clientMessageID) == [item.clientMessageID])
        #expect(store.entries.isEmpty)
    }

    @Test("A send whose bytes had landed resumes and posts without storing again")
    func storedEntryResumes() async throws {
        let store = PendingMediaStore(directory: try makeDirectory(), owner: owner)
        let item = entry(stored: .plain(blobID("landed")))
        store.add(item)
        store.writeImage(jpeg(), for: item.clientMessageID)
        let mock = MockConversations()
        let blob = MockChatMediaBlobStore()
        let controller = makeController(mock, database: try Database.makeTemp().database, store: store, blob: blob)

        controller.restorePendingMedia()
        #expect(pendingRows(controller).map(\.status) == [.sending])
        await yield { !mock.sentMedia.isEmpty && store.entries.isEmpty }

        #expect(mock.sentMedia.map(\.blobID) == [blobID("landed")])
        #expect(blob.storeAttempts == 0)
        #expect(blob.finalizedBlobIDs == [blobID("landed")])
        #expect(store.entries.isEmpty)
        #expect(pendingRows(controller).isEmpty)
    }

    @Test("An entry whose blob is already in a message this user sent is dropped; one whose blob is not is kept")
    func reconcilesAgainstLoadedMessages() async throws {
        let store = PendingMediaStore(directory: try makeDirectory(), owner: owner)
        let sent = entry(stored: .plain(blobID("sent")))
        let unsent = entry(stored: .plain(blobID("unsent")))
        for item in [sent, unsent] {
            store.add(item)
            store.writeImage(jpeg(), for: item.clientMessageID)
        }
        let database = try Database.makeTemp().database
        let message = ConversationMessage(
            id: MessageID(value: 5),
            senderID: selfUserID,
            content: .media([MediaAttachment(blobID: blobID("sent"), width: 8, height: 6, blurhash: nil)], caption: nil),
            date: .now,
            unreadSeq: 0,
            repliedTo: nil,
            status: .sent,
            clientMessageID: nil
        )
        try database.upsertConversationMessages([message], conversationID: conversationID)
        let mock = MockConversations()
        mock.mediaSendError = ErrorSendMessage.transportFailure
        let controller = makeController(mock, database: database, store: store, blob: MockChatMediaBlobStore())

        controller.restorePendingMedia()
        await yield { pendingRows(controller).first?.status == .failed }

        #expect(store.entries.map(\.clientMessageID) == [unsent.clientMessageID])
        #expect(pendingRows(controller).map(\.clientMessageID) == [unsent.clientMessageID])
        #expect(mock.sentMedia.map(\.blobID) == [blobID("unsent")], "the already-sent photo is never posted again")
    }

    @Test("A photo the server refuses for good leaves the store")
    func rejectedUploadLeavesStore() async throws {
        let store = PendingMediaStore(directory: try makeDirectory(), owner: owner)
        let item = entry(stored: .plain(blobID("bad")))
        store.add(item)
        store.writeImage(jpeg(), for: item.clientMessageID)
        let blob = MockChatMediaBlobStore()
        blob.finalization = .failure(ErrorBlob.rejected(.moderation))
        let controller = makeController(MockConversations(), database: try Database.makeTemp().database, store: store, blob: blob)

        controller.restorePendingMedia()
        await yield { store.entries.isEmpty }

        #expect(store.entries.isEmpty)
        #expect(pendingRows(controller).map(\.status) == [.failed])
    }

    @Test("A photo sent through the controller is held until its post is confirmed")
    func sendKeepsEntryUntilConfirmed() async throws {
        let store = PendingMediaStore(directory: try makeDirectory(), owner: owner)
        let mock = MockConversations()
        mock.mediaSendError = ErrorSendMessage.transportFailure
        let blob = MockChatMediaBlobStore()
        let controller = makeController(mock, database: try Database.makeTemp().database, store: store, blob: blob)
        let chip = ComposerChip(image: UIImage(data: jpeg())!)
        chip.startUpload(using: ChatMediaUploader(blob: blob))

        #expect(!(await controller.sendMedia([chip], caption: "hi", to: conversationID)))

        let held = try #require(store.entries.first)
        #expect(held.caption == "hi")
        #expect(held.stored == .plain(MockChatMediaBlobStore.blobID))
        #expect(store.imageData(for: held) == blob.storedData.first)

        mock.mediaSendError = nil
        await controller.retry(clientMessageID: held.clientMessageID, in: conversationID)

        #expect(store.entries.isEmpty)
    }
}
