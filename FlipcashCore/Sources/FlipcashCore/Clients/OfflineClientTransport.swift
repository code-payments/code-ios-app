//
//  OfflineClientTransport.swift
//  FlipcashCore
//

import GRPCCore
import GRPCNIOTransportHTTP2

private let logger = Logger(label: "flipcash.offline-transport")

/// A client transport with no server: it opens no connection and fails every RPC with `failedPrecondition`.
struct OfflineClientTransport: ClientTransport {

    /// The byte container the server transport uses, so both fit behind ``AppTransport``.
    typealias Bytes = HTTP2ClientTransport.TransportServices.Bytes

    // `GRPCClient` refuses every RPC once `connect()` returns, so it waits for shutdown.
    private let shutdown: AsyncStream<Void>
    private let shutdownContinuation: AsyncStream<Void>.Continuation

    /// Creates a transport whose `connect()` waits for `beginGracefulShutdown()`.
    init() {
        let (shutdown, shutdownContinuation) = AsyncStream<Void>.makeStream()
        self.shutdown = shutdown
        self.shutdownContinuation = shutdownContinuation
    }

    /// Nil: no RPC reaches a server, so there is nothing to throttle.
    var retryThrottle: RetryThrottle? { nil }

    /// Waits for shutdown or cancellation without opening a connection.
    func connect() async {
        for await _ in shutdown {}
    }

    /// Ends `connect()`.
    func beginGracefulShutdown() {
        shutdownContinuation.finish()
    }

    /// Throws `failedPrecondition` without opening a stream.
    func withStream<T: Sendable>(
        descriptor: MethodDescriptor,
        options: CallOptions,
        _ closure: (_ stream: RPCStream<Inbound, Outbound>, _ context: ClientContext) async throws -> T
    ) async throws -> T {
        logger.warning("RPC blocked on the offline network", metadata: ["method": "\(descriptor.fullyQualifiedMethod)"])
        throw RPCError(code: .failedPrecondition, message: "The offline network has no server")
    }

    /// Nil: no method has a service config.
    func config(forMethod descriptor: MethodDescriptor) -> MethodConfig? {
        nil
    }
}
