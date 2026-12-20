//
//  GRPCTransport.swift
//  FlipcashCore
//

import GRPCCore
import GRPCNIOTransportHTTP2
import NIOCore

private let logger = Logger(label: "flipcash.grpc-transport")

extension CallOptions {
    /// Unary RPCs get a 15s deadline (ported from the v1 `CallOptions.default`),
    /// so they fail fast on a dead connection instead of waiting for the OS TCP
    /// timeout. Streaming RPCs deliberately use `.defaults` (no deadline) so
    /// long-lived streams aren't killed at the 15s mark.
    static var unaryDefault: CallOptions { unaryDefault(timeout: .seconds(15)) }

    /// ``unaryDefault`` with a different deadline, for a caller on a tighter budget, cut short by
    /// any ``RPCDeadline`` in scope.
    static func unaryDefault(timeout: Duration) -> CallOptions {
        var options = CallOptions.defaults
        options.timeout = RPCDeadline.current.map { min(timeout, max(.zero, $0 - .now)) } ?? timeout
        return options
    }
}

/// One deadline shared by every unary RPC started in a scope, however many run one after another.
///
/// Each call keeps its own timeout as well and ends at whichever comes first. The services start
/// their calls in unstructured tasks, which inherit task-local values, so the deadline reaches them.
public enum RPCDeadline {
    /// The instant the scope's unary RPCs must finish by; nil leaves each call its own timeout.
    @TaskLocal public static var current: ContinuousClock.Instant?
}

/// Builds the gRPC v2 client transport. iOS uses `TransportServices`
/// (Network.framework) so the connection respects the system network stack,
/// VPN, and proxy — matching what the v1 `ClientConnection` used under the hood.
enum GRPCTransport {

    /// Keepalive and idle timeout ported from the v1 connection (30s ping
    /// interval / 10s ping timeout, permitted without active calls; connections
    /// idle for 5 minutes are closed and re-established on the next RPC) so
    /// long-lived bidirectional streams survive idle periods. TLS uses the
    /// system trust store.
    private static func makeTransportServices(
        host: String,
        port: Int,
        transportSecurity: HTTP2ClientTransport.TransportServices.TransportSecurity,
        resolveRequests: ResolveRequests
    ) throws -> HTTP2ClientTransport.TransportServices {
        var config = HTTP2ClientTransport.TransportServices.Config.defaults
        config.connection.keepalive = .init(
            time: .seconds(30),
            timeout: .seconds(10),
            allowWithoutCalls: true
        )
        config.connection.maxIdleTime = .seconds(5 * 60)
        // v1 logged connectivity-state transitions via ConnectivityStateDelegate,
        // which has no v2 equivalent on GRPCClient. Logging each new TCP
        // connection keeps the (re)connect signal that cold-resume reconnect
        // diagnoses rely on.
        config.channelDebuggingCallbacks.onCreateTCPConnection = { channel in
            logger.info("gRPC connection established", metadata: ["host": "\(host)"])
            return channel.eventLoop.makeSucceededFuture(())
        }
        var resolvers = NameResolverRegistry()
        resolvers.registerFactory(PathAwareDNSResolverFactory(resolveRequests: resolveRequests.stream))
        return try HTTP2ClientTransport.TransportServices(
            target: PathAwareDNSTarget(host: host, port: port),
            transportSecurity: transportSecurity,
            config: config,
            resolverRegistry: resolvers
        )
    }

    /// Builds a client for `server`, or, when `server` is nil, one that opens no connection and fails every RPC locally.
    static func makeClient(for server: Network.Endpoint?) throws -> GRPCClient<AppTransport> {
        guard let server else {
            return GRPCClient(transport: AppTransport(OfflineClientTransport()))
        }
        #if DEBUG
        if server.isPlaintext {
            return try makeClient(
                host: server.host,
                port: server.port,
                transportSecurity: .plaintext,
                interceptors: [ScriptedCallLogInterceptor()]
            )
        }
        #endif
        return try makeClient(host: server.host, port: server.port)
    }

    /// Builds a client for the host whose RPCs carry the user agent and recover from a server GOAWAY.
    static func makeClient(
        host: String,
        port: Int,
        transportSecurity: HTTP2ClientTransport.TransportServices.TransportSecurity = .tls,
        resolveRequests: ResolveRequests = ResolveRequests(),
        interceptors: [any ClientInterceptor] = []
    ) throws -> GRPCClient<AppTransport> {
        let transport = try makeTransportServices(
            host: host,
            port: port,
            transportSecurity: transportSecurity,
            resolveRequests: resolveRequests
        )
        return GRPCClient(
            transport: AppTransport(ResolvingClientTransport(base: transport, requests: resolveRequests)),
            interceptors: [UserAgentClientInterceptor()] + interceptors
        )
    }
}
