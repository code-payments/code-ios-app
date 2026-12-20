//
//  ScriptedHandlers.swift
//  FlipcashCore
//

#if DEBUG
import Foundation
import GRPCCore
import SwiftProtobuf

/// Builders for the ``ScriptedHandler``s a scenario registers.
public enum Scripted {

    /// Answers a unary RPC: decodes the request as `Request` and encodes what `respond` returns.
    /// `call` counts this method's calls from 1.
    public static func unary<Request: SwiftProtobuf.Message, Response: SwiftProtobuf.Message>(
        _ request: Request.Type,
        _ response: Response.Type,
        _ respond: @escaping @Sendable (_ request: Request, _ call: Int) async throws -> Response
    ) -> ScriptedHandler {
        let counter = CallCounter()
        return { requests, responses in
            var body: [UInt8] = []
            for try await message in requests {
                body = message
            }
            let response = try await respond(Request(serializedBytes: body), counter.next())
            try await responses.write(response.serializedBytes())
        }
    }

    /// Reads the client's first message, answers it with what `respond` returns, and ends the
    /// call, for a bidirectional RPC that one reply completes.
    public static func firstMessage<Request: SwiftProtobuf.Message, Response: SwiftProtobuf.Message>(
        _ request: Request.Type,
        _ response: Response.Type,
        _ respond: @escaping @Sendable (_ request: Request) async throws -> Response
    ) -> ScriptedHandler {
        { requests, responses in
            var iterator = requests.makeAsyncIterator()
            guard let first = try await iterator.next() else { return }
            try await responses.write(respond(Request(serializedBytes: first)).serializedBytes())
        }
    }

    /// Keeps a streaming RPC open, sending nothing, until the client ends it.
    public static func hold() -> ScriptedHandler {
        { requests, _ in
            for try await _ in requests {}
        }
    }

    /// The error a scenario step fails a call with.
    public static func failure(_ code: RPCError.Code, _ message: String = "scripted failure") -> RPCError {
        RPCError(code: code, message: message)
    }
}

/// Numbers a handler's calls from 1, so a scenario can answer the first call one way and later
/// ones another.
private final class CallCounter: @unchecked Sendable {
    private let lock = NSLock()
    private var count = 0

    func next() -> Int {
        lock.withLock {
            count += 1
            return count
        }
    }
}
#endif
