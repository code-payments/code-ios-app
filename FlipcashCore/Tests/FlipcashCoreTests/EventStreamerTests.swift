//
//  EventStreamerTests.swift
//  FlipcashCoreTests
//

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
}
