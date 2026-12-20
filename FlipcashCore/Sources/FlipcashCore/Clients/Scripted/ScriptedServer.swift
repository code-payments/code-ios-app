//
//  ScriptedServer.swift
//  FlipcashCore
//

#if DEBUG
import Foundation
import GRPCCore
import GRPCNIOTransportHTTP2

private let logger = Logger(label: "flipcash.scripted-server")

/// Answers one RPC of any shape: reads the client's serialized messages from `requests` and
/// writes serialized responses to `responses`, or throws the `RPCError` the call ends with.
/// Returning ends the call with status OK.
public typealias ScriptedHandler = @Sendable (
    _ requests: RPCAsyncSequence<[UInt8], any Error>,
    _ responses: RPCWriter<[UInt8]>
) async throws -> Void

/// A gRPC server on an ephemeral loopback port that answers the app's RPCs from a script, so a UI
/// test runs without reaching a production server. Both APIs share it; any method without a
/// handler fails with `unimplemented`, which ``ScriptedCallLogInterceptor`` records.
public final class ScriptedServer: Sendable {

    /// The loopback port the server listens on.
    public let port: Int

    private let serving: Task<Void, any Error>

    private init(port: Int, serving: Task<Void, any Error>) {
        self.port = port
        self.serving = serving
    }

    /// Starts serving `handlers`, one per method, and returns once the server listens.
    public static func start(handlers: [MethodDescriptor: ScriptedHandler]) async throws -> ScriptedServer {
        var router = RPCRouter<HTTP2ServerTransport.Posix>()
        for (descriptor, handler) in handlers {
            router.registerHandler(
                forMethod: descriptor,
                deserializer: RawBytesCodec(),
                serializer: RawBytesCodec()
            ) { request, _ in
                StreamingServerResponse(of: [UInt8].self) { writer in
                    try await handler(request.messages, writer)
                    return [:]
                }
            }
        }

        let transport = HTTP2ServerTransport.Posix(
            address: .ipv4(host: "127.0.0.1", port: 0),
            transportSecurity: .plaintext,
            config: .defaults
        )
        let server = GRPCServer(transport: transport, router: router)
        let serving = Task { try await server.serve() }
        guard let port = try await transport.listeningAddress.ipv4?.port else {
            serving.cancel()
            throw ScriptedServerError.noLoopbackAddress
        }
        logger.info("Scripted server listening", metadata: [
            "port": "\(port)",
            "methods": "\(handlers.count)",
        ])
        return ScriptedServer(port: port, serving: serving)
    }

    /// Stops the server.
    public func stop() {
        serving.cancel()
    }
}

/// Why a ``ScriptedServer`` could not start.
public enum ScriptedServerError: Error {
    /// The transport listened on something other than an IPv4 address.
    case noLoopbackAddress
}

/// Passes message bytes through unchanged, so handlers decode their own request types.
struct RawBytesCodec: MessageSerializer, MessageDeserializer {
    func serialize<Bytes: GRPCContiguousBytes>(_ message: [UInt8]) throws -> Bytes {
        Bytes(message)
    }

    func deserialize<Bytes: GRPCContiguousBytes>(_ serializedMessageBytes: Bytes) throws -> [UInt8] {
        serializedMessageBytes.withUnsafeBytes { Array($0) }
    }
}
#endif
