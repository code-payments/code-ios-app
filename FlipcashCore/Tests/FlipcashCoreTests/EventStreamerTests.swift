//
//  EventStreamerTests.swift
//  FlipcashCoreTests
//

import Foundation
import FlipcashAPI
import Testing
@testable import FlipcashCore

@Suite("EventStreamer")
struct EventStreamerTests {

    @Test("A subscribe for another owner reopens the stream for that owner")
    func subscribe_differentOwner_reopensForNewOwner() async throws {
        let client = try GRPCTransport.makeClient(for: Network.offline.core)
        let connections = Task { try await client.runConnections() }
        defer {
            client.beginGracefulShutdown()
            connections.cancel()
        }
        let streamer = EventStreamer(service: EventStreamingService(client: client))
        let previous = try #require(KeyPair.generate())
        let next = try #require(KeyPair.generate())

        _ = await streamer.subscribe(owner: previous)
        let previousGeneration = await streamer.streamGeneration
        _ = await streamer.subscribe(owner: next)

        #expect(await streamer.owner?.publicKey == next.publicKey)
        #expect(await streamer.streamGeneration > previousGeneration)
        await streamer.stop()
    }

    @Test("A second subscribe for the same owner keeps the running stream")
    func subscribe_sameOwner_keepsStream() async throws {
        let client = try GRPCTransport.makeClient(for: Network.offline.core)
        let connections = Task { try await client.runConnections() }
        defer {
            client.beginGracefulShutdown()
            connections.cancel()
        }
        let streamer = EventStreamer(service: EventStreamingService(client: client))
        let owner = try #require(KeyPair.generate())

        _ = await streamer.subscribe(owner: owner)
        let generation = await streamer.streamGeneration
        _ = await streamer.subscribe(owner: owner)

        #expect(await streamer.streamGeneration == generation)
        await streamer.stop()
    }

    // MARK: - Blob updates -

    @Test("A blob update on the live stream reaches the wait on that blob", .timeLimit(.minutes(1)))
    func blobUpdate_liveStream_delivered() async throws {
        let feed = BlobStatusFeed()
        let owner = try #require(KeyPair.generate())
        let watch = feed.watch(Self.blobID, owner: owner.publicKey)
        defer { feed.end(watch) }

        try await withStreamer(feed: feed) { streamer in
            _ = await streamer.subscribe(owner: owner)
            await streamer.handleResponse(Self.blobUpdate(.ready), generation: await streamer.streamGeneration)
        }

        var updates = watch.updates.makeAsyncIterator()
        #expect(await updates.next() == .ready)
    }

    @Test("B5: a blob update from a replaced stream is dropped", .timeLimit(.minutes(1)))
    func blobUpdate_staleStream_dropped() async throws {
        let feed = BlobStatusFeed()
        let owner = try #require(KeyPair.generate())
        let watch = feed.watch(Self.blobID, owner: owner.publicKey)
        defer { feed.end(watch) }

        try await withStreamer(feed: feed) { streamer in
            _ = await streamer.subscribe(owner: owner)
            let generation = await streamer.streamGeneration
            await streamer.handleResponse(Self.blobUpdate(.ready), generation: generation - 1)
            await streamer.handleResponse(Self.blobUpdate(.processing), generation: generation)
        }

        var updates = watch.updates.makeAsyncIterator()
        #expect(await updates.next() == .processing)
    }

    @Test("B5: a blob update that lands after stop is dropped", .timeLimit(.minutes(1)))
    func blobUpdate_afterStop_dropped() async throws {
        let feed = BlobStatusFeed()
        let owner = try #require(KeyPair.generate())
        let watch = feed.watch(Self.blobID, owner: owner.publicKey)
        defer { feed.end(watch) }

        try await withStreamer(feed: feed) { streamer in
            _ = await streamer.subscribe(owner: owner)
            let generation = await streamer.streamGeneration
            await streamer.stop()
            // Stopping leaves the generation alone, so only the owner check stands between this and the wait.
            #expect(await streamer.streamGeneration == generation)
            await streamer.handleResponse(Self.blobUpdate(.ready), generation: generation)

            _ = await streamer.subscribe(owner: owner)
            await streamer.handleResponse(Self.blobUpdate(.processing), generation: await streamer.streamGeneration)
        }

        var updates = watch.updates.makeAsyncIterator()
        #expect(await updates.next() == .processing)
    }

    @Test("B5: a blob update reaches only the account the stream is open for", .timeLimit(.minutes(1)))
    func blobUpdate_previousOwner_dropped() async throws {
        let feed = BlobStatusFeed()
        let previous = try #require(KeyPair.generate())
        let next = try #require(KeyPair.generate())
        let previousWatch = feed.watch(Self.blobID, owner: previous.publicKey)
        let nextWatch = feed.watch(Self.blobID, owner: next.publicKey)
        defer {
            feed.end(previousWatch)
            feed.end(nextWatch)
        }

        try await withStreamer(feed: feed) { streamer in
            _ = await streamer.subscribe(owner: previous)
            let previousGeneration = await streamer.streamGeneration
            _ = await streamer.subscribe(owner: next)
            await streamer.handleResponse(Self.blobUpdate(.ready), generation: previousGeneration)
            await streamer.handleResponse(Self.blobUpdate(.ready), generation: await streamer.streamGeneration)
        }
        // Proves the previous account's wait heard nothing before it: the feed keeps arrival order.
        feed.deliver(BlobStatusUpdate(blobID: Self.blobID, state: .processing), owner: previous.publicKey)

        var nextUpdates = nextWatch.updates.makeAsyncIterator()
        var previousUpdates = previousWatch.updates.makeAsyncIterator()
        #expect(await nextUpdates.next() == .ready)
        #expect(await previousUpdates.next() == .processing)
    }

    // MARK: - Fixtures -

    private static let blobID = BlobID(uuid: UUID(uuidString: "6f1c2b3a-4d5e-4f60-8a71-92b3c4d5e6f7")!)

    private static func blobUpdate(_ status: Flipcash_Blob_V1_BlobStatus) -> Flipcash_Event_V1_StreamEventsResponse {
        .with {
            $0.events = .with {
                $0.events = [.with {
                    $0.blobUpdate = .with {
                        $0.blobs = .with {
                            $0.blobs = [.with {
                                $0.id = .with { $0.value = blobID.data }
                                $0.status = status
                            }]
                        }
                    }
                }]
            }
        }
    }

    /// Runs `body` against a streamer on an offline client, stopping it afterwards.
    private func withStreamer(feed: BlobStatusFeed, _ body: (EventStreamer) async throws -> Void) async throws {
        let client = try GRPCTransport.makeClient(for: Network.offline.core)
        let connections = Task { try await client.runConnections() }
        defer {
            client.beginGracefulShutdown()
            connections.cancel()
        }
        let streamer = EventStreamer(service: EventStreamingService(client: client), blobStatus: feed)
        try await body(streamer)
        await streamer.stop()
    }
}
