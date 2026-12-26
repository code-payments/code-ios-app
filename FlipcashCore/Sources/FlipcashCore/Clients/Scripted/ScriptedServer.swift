//
//  ScriptedServer.swift
//  FlipcashCore
//

#if DEBUG
import Foundation
import FlipcashAPI
import GRPCCore
import GRPCNIOTransportHTTP2

private let logger = Logger(label: "flipcash.scripted-server")

/// A gRPC server on an ephemeral loopback port that answers the app's RPCs from a
/// ``ScriptedScenario``, so a UI test runs without reaching a production server. Both APIs share
/// it.
///
/// It registers the scenario's scripted methods and its allowlisted ones. Every call to them
/// writes one line to ``ScriptedCallLog`` before it is answered. A call to any other method never
/// reaches the server: ``ScriptedCallLogInterceptor`` stops the app first.
public final class ScriptedServer: Sendable {

    /// The server the app's clients talk to, set once by ``start(responder:)``.
    nonisolated(unsafe) public private(set) static var current: ScriptedServer?

    /// The loopback port the server listens on.
    public let port: Int

    /// Answers the calls and knows which methods are registered.
    public let responder: ScriptedResponder

    private let serving: Task<Void, any Error>
    private let releasing: Task<Void, Never>?

    private init(port: Int, responder: ScriptedResponder, serving: Task<Void, any Error>) {
        self.port = port
        self.responder = responder
        self.serving = serving
        releasing = responder.releaseOnSignal()
    }

    /// Starts serving `responder`'s methods and returns once the server listens.
    public static func start(responder: ScriptedResponder) async throws -> ScriptedServer {
        var router = RPCRouter<HTTP2ServerTransport.Posix>()
        for method in responder.registeredMethods {
            let parts = method.split(separator: "/", omittingEmptySubsequences: false)
            guard parts.count == 2 else {
                throw ScriptedScenarioError.invalid("\(method) is not service/method")
            }
            let descriptor = MethodDescriptor(fullyQualifiedService: String(parts[0]), method: String(parts[1]))
            router.registerHandler(
                forMethod: descriptor,
                deserializer: RawBytesCodec(),
                serializer: RawBytesCodec()
            ) { request, context in
                StreamingServerResponse(of: [UInt8].self) { writer in
                    // The transport reports a client's cancel here and does not cancel this task.
                    try await serve(
                        method: method,
                        requests: request.messages,
                        writer: writer,
                        responder: responder,
                        cancellation: context.cancellation
                    )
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
            "methods": "\(responder.registeredMethods.count)",
        ])
        let scripted = ScriptedServer(port: port, responder: responder, serving: serving)
        current = scripted
        return scripted
    }

    /// Answers one call from the client's first message, whatever the RPC's shape.
    static func serve(
        method: String,
        requests: RPCAsyncSequence<[UInt8], any Error>,
        writer: RPCWriter<[UInt8]>,
        responder: ScriptedResponder,
        cancellation: ServerContext.RPCCancellationHandle
    ) async throws {
        var iterator = requests.makeAsyncIterator()
        let first = try await iterator.next() ?? []
        if ScriptedPaymentConversation.claims(method: method, first: first, responder: responder) {
            try await ScriptedPaymentConversation.serve(first: first, iterator: &iterator, writer: writer,
                                                       responder: responder, cancellation: cancellation)
            return
        }

        if let alias = ScriptedWithdrawConversation.alias(method: method, first: first, responder: responder) {
            try await ScriptedWithdrawConversation.serve(alias: alias, method: method, first: first, iterator: &iterator,
                                                         writer: writer, responder: responder, cancellation: cancellation)
            return
        }

        let reply = responder.respond(method: method, request: first) {
            ScriptedCallLog.append(method: method, outcome: $0.outcome)
        }

        switch reply {
        case .response(let bytes):
            try await writer.write(bytes)
        case .failure(let code):
            throw RPCError(code: code, message: "scripted failure")
        case .hold:
            if let bytes = try responder.firstMessage(for: method) {
                try await writer.write(bytes)
            }
            try await hold(iterator, writer: writer, pushes: responder.pushes(for: method), cancellation: cancellation)
        case .unimplemented, .unscripted:
            throw RPCError(code: .unimplemented, message: "not scripted")
        case .refused:
            // Logged as a violation above, which fails the call-log check. The app gets
            // PERMISSION_DENIED, so the refused call fails in the app instead of stopping it.
            throw RPCError(code: .permissionDenied, message: "scripted refusal")
        case .violation(let reason):
            fatalError("Scripted scenario violation: \(reason)")
        }
    }

    /// Keeps a held stream open until the client cancels, then ends every task it started.
    private static func hold(
        _ iterator: RPCAsyncSequence<[UInt8], any Error>.AsyncIterator,
        writer: RPCWriter<[UInt8]>,
        pushes: ScriptedPushes?,
        cancellation: ServerContext.RPCCancellationHandle
    ) async throws {
        defer { pushes?.close() }
        // Only the draining child touches the box from here on. Xcode 26.3 rejects a closure that
        // captures the iterator as a mutable var in a `sending` closure, so the box carries it.
        let inbound = InboundDrain(iterator)
        try await withThrowingTaskGroup(of: Void.self) { group in
            // The transport reports a client cancel here only. It neither cancels this task nor
            // promises to end the inbound messages.
            group.addTask {
                try await cancellation.cancelled
                throw CancellationError()
            }
            // The client's pongs and mint updates need no answer, and a half-close leaves the stream open.
            group.addTask { try await inbound.run() }
            if let pushes {
                group.addTask { for await bytes in pushes.messages { try await writer.write(bytes) } }
                group.addTask {
                    while true {
                        try pushes.ping()
                        try await Task.sleep(for: .seconds(ScriptedPushes.pingSeconds))
                    }
                }
            }
            // The first child to throw ends the stream; the group then cancels and awaits the rest.
            while try await group.next() != nil {}
        }
    }

    /// Stops the server.
    public func stop() {
        serving.cancel()
        releasing?.cancel()
    }
}

/// Holds the inbound iterator for the one child task that drains it.
private final class InboundDrain: @unchecked Sendable {
    private var iterator: RPCAsyncSequence<[UInt8], any Error>.AsyncIterator

    init(_ iterator: RPCAsyncSequence<[UInt8], any Error>.AsyncIterator) {
        self.iterator = iterator
    }

    func run() async throws {
        while try await iterator.next() != nil {}
    }
}

/// Why a ``ScriptedServer`` could not start.
public enum ScriptedServerError: Error {
    /// The transport listened on something other than an IPv4 address.
    case noLoopbackAddress
}

/// Passes message bytes through unchanged, so the responder decodes its own request types.
struct RawBytesCodec: MessageSerializer, MessageDeserializer {
    func serialize<Bytes: GRPCContiguousBytes>(_ message: [UInt8]) throws -> Bytes {
        Bytes(message)
    }

    func deserialize<Bytes: GRPCContiguousBytes>(_ serializedMessageBytes: Bytes) throws -> [UInt8] {
        serializedMessageBytes.withUnsafeBytes { Array($0) }
    }
}
#endif
