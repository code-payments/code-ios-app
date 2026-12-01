//
//  OfflineClientTransportTests.swift
//  FlipcashCoreTests
//

import GRPCCore
import Testing
@testable import FlipcashCore

@Suite("Offline transport")
struct OfflineClientTransportTests {

    @Test("An RPC on the offline network fails locally with failedPrecondition")
    func unary_offline_failsWithFailedPrecondition() async throws {
        let client = try GRPCTransport.makeClient(for: Network.offline.core)
        let connections = Task { try await client.runConnections() }
        defer {
            client.beginGracefulShutdown()
            connections.cancel()
        }

        let error = await #expect(throws: RPCError.self) {
            try await client.unary(
                request: ClientRequest(message: "hi"),
                descriptor: MethodDescriptor(fullyQualifiedService: "test.Echo", method: "Get"),
                serializer: StringCodec(),
                deserializer: StringCodec(),
                options: .defaults
            ) { try $0.message }
        }
        #expect(error?.code == .failedPrecondition)
    }

    @Test("connect() returns once graceful shutdown begins")
    func connect_returnsOnShutdown() async {
        let transport = OfflineClientTransport()
        let connect = Task { await transport.connect() }
        transport.beginGracefulShutdown()
        await connect.value
    }

    @Test("connect() returns when its task is cancelled")
    func connect_returnsOnCancellation() async {
        let connect = Task { await OfflineClientTransport().connect() }
        connect.cancel()
        await connect.value
    }
}

private struct StringCodec: MessageSerializer, MessageDeserializer {
    func serialize<Bytes: GRPCContiguousBytes>(_ message: String) throws -> Bytes {
        Bytes(Array(message.utf8))
    }

    func deserialize<Bytes: GRPCContiguousBytes>(_ serializedMessageBytes: Bytes) throws -> String {
        serializedMessageBytes.withUnsafeBytes { String(decoding: $0, as: UTF8.self) }
    }
}
