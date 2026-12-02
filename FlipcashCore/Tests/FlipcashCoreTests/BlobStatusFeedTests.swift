//
//  BlobStatusFeedTests.swift
//  FlipcashCoreTests
//

import Foundation
import FlipcashAPI
import Testing
@testable import FlipcashCore

@Suite("Blob status feed")
struct BlobStatusFeedTests {

    // MARK: - Decode -

    @Test("B4: a decoded update keeps the blob's id and state and drops its download URL")
    func decode_dropsDownloadURL() {
        let update = Self.update(status: .ready) {
            $0.metadata = .with { $0.downloadURL = .with { $0.url = Self.downloadURL } }
        }

        let decoded = BlobStatusUpdate.decode(update)

        #expect(decoded == [BlobStatusUpdate(blobID: Self.blobID, state: .ready)])
        #expect(!String(reflecting: decoded).contains(Self.downloadURL))
    }

    @Test("A rejected blob decodes with its reason")
    func decode_rejection() {
        let update = Self.update(status: .rejected) {
            $0.rejection = .with { $0.reason = .moderation }
        }

        #expect(BlobStatusUpdate.decode(update) == [BlobStatusUpdate(blobID: Self.blobID, state: .rejected(.moderation))])
    }

    // MARK: - Delivery -

    @Test("B6: an update for a blob nobody watches reaches no one", .timeLimit(.minutes(1)))
    func deliver_unknownBlob_ignored() async throws {
        let feed = BlobStatusFeed()
        let owner = try #require(KeyPair.generate()).publicKey
        let watch = feed.watch(Self.blobID, owner: owner)
        defer { feed.end(watch) }

        #expect(!feed.deliver(BlobStatusUpdate(blobID: Self.otherBlobID, state: .ready), owner: owner))
        #expect(feed.deliver(BlobStatusUpdate(blobID: Self.blobID, state: .processing), owner: owner))

        var updates = watch.updates.makeAsyncIterator()
        #expect(await updates.next() == .processing)
    }

    @Test("B5: an update for the same blob under another account reaches no watch", .timeLimit(.minutes(1)))
    func deliver_otherOwner_ignored() async throws {
        let feed = BlobStatusFeed()
        let owner = try #require(KeyPair.generate()).publicKey
        let other = try #require(KeyPair.generate()).publicKey
        let watch = feed.watch(Self.blobID, owner: owner)
        defer { feed.end(watch) }

        #expect(!feed.deliver(BlobStatusUpdate(blobID: Self.blobID, state: .ready), owner: other))
        #expect(feed.deliver(BlobStatusUpdate(blobID: Self.blobID, state: .processing), owner: owner))

        var updates = watch.updates.makeAsyncIterator()
        #expect(await updates.next() == .processing)
    }

    @Test("Every watch on a blob hears its update", .timeLimit(.minutes(1)))
    func deliver_reachesEveryWatch() async throws {
        let feed = BlobStatusFeed()
        let owner = try #require(KeyPair.generate()).publicKey
        let first = feed.watch(Self.blobID, owner: owner)
        let second = feed.watch(Self.blobID, owner: owner)
        defer {
            feed.end(first)
            feed.end(second)
        }

        #expect(feed.deliver(BlobStatusUpdate(blobID: Self.blobID, state: .ready), owner: owner))

        var firstUpdates = first.updates.makeAsyncIterator()
        var secondUpdates = second.updates.makeAsyncIterator()
        #expect(await firstUpdates.next() == .ready)
        #expect(await secondUpdates.next() == .ready)
    }

    @Test("An ended watch finishes and hears nothing more", .timeLimit(.minutes(1)))
    func end_finishesWatch() async throws {
        let feed = BlobStatusFeed()
        let owner = try #require(KeyPair.generate()).publicKey
        let watch = feed.watch(Self.blobID, owner: owner)

        feed.end(watch)

        #expect(!feed.deliver(BlobStatusUpdate(blobID: Self.blobID, state: .ready), owner: owner))
        var updates = watch.updates.makeAsyncIterator()
        #expect(await updates.next() == nil)
    }

    // MARK: - Fixtures -

    private static let blobID = BlobID(uuid: UUID(uuidString: "9b2f6a10-1c2d-4e5f-8a9b-0c1d2e3f4a5b")!)
    private static let otherBlobID = BlobID(uuid: UUID(uuidString: "0d4e8c21-7a3b-4c5d-9e6f-a1b2c3d4e5f6")!)
    private static let downloadURL = "https://cdn.example.com/blobs/9b2f6a10?signature=ephemeral"

    private static func update(
        status: Flipcash_Blob_V1_BlobStatus,
        _ configure: (inout Flipcash_Blob_V1_Blob) -> Void = { _ in }
    ) -> Flipcash_Event_V1_BlobUpdate {
        var blob = Flipcash_Blob_V1_Blob.with {
            $0.id = .with { $0.value = blobID.data }
            $0.status = status
        }
        configure(&blob)
        return .with { $0.blobs = .with { $0.blobs = [blob] } }
    }
}
