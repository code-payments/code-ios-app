//
//  AppTransport.swift
//  FlipcashCore
//

import GRPCCore
import GRPCNIOTransportHTTP2

/// The app's gRPC client transport: a connection to the network's server, or none on ``Network/offline``.
public struct AppTransport: ClientTransport {

    /// The byte container the HTTP/2 transport uses.
    public typealias Bytes = HTTP2ClientTransport.TransportServices.Bytes

    private enum Base: Sendable {
        case server(ResolvingClientTransport)
        case offline(OfflineClientTransport)
    }

    private let base: Base

    /// Runs RPCs on a connection to the server.
    init(_ transport: ResolvingClientTransport) {
        base = .server(transport)
    }

    /// Fails every RPC locally without opening a connection.
    init(_ transport: OfflineClientTransport) {
        base = .offline(transport)
    }

    /// The underlying transport's retry throttle.
    public var retryThrottle: RetryThrottle? {
        switch base {
        case .server(let transport): transport.retryThrottle
        case .offline(let transport): transport.retryThrottle
        }
    }

    /// Runs the underlying transport's connections until shutdown.
    public func connect() async throws {
        switch base {
        case .server(let transport): try await transport.connect()
        case .offline(let transport): await transport.connect()
        }
    }

    /// Stops the underlying transport accepting new RPCs and lets open ones finish.
    public func beginGracefulShutdown() {
        switch base {
        case .server(let transport): transport.beginGracefulShutdown()
        case .offline(let transport): transport.beginGracefulShutdown()
        }
    }

    /// Opens a stream on the underlying transport.
    public func withStream<T: Sendable>(
        descriptor: MethodDescriptor,
        options: CallOptions,
        _ closure: (_ stream: RPCStream<Inbound, Outbound>, _ context: ClientContext) async throws -> T
    ) async throws -> T {
        switch base {
        case .server(let transport):
            try await transport.withStream(descriptor: descriptor, options: options, closure)
        case .offline(let transport):
            try await transport.withStream(descriptor: descriptor, options: options, closure)
        }
    }

    /// The underlying transport's configuration for `descriptor`.
    public func config(forMethod descriptor: MethodDescriptor) -> MethodConfig? {
        switch base {
        case .server(let transport): transport.config(forMethod: descriptor)
        case .offline(let transport): transport.config(forMethod: descriptor)
        }
    }
}
