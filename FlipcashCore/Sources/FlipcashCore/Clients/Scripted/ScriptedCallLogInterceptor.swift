//
//  ScriptedCallLogInterceptor.swift
//  FlipcashCore
//

#if DEBUG
import Foundation
import GRPCCore

private let logger = Logger(label: "flipcash.scripted-calls")

/// Stops a scripted run at the first call to a method its scenario neither scripts nor
/// allowlists, before the call leaves the client.
///
/// The server cannot catch these itself: gRPC answers an unregistered method UNIMPLEMENTED without
/// calling any handler. In a record run (`<id>:record`) the call is logged as `unscripted` and
/// sent on, so the server answers UNIMPLEMENTED.
struct ScriptedCallLogInterceptor: ClientInterceptor {
    func intercept<Input: Sendable, Output: Sendable>(
        request: StreamingClientRequest<Input>,
        context: ClientContext,
        next: (StreamingClientRequest<Input>, ClientContext) async throws -> StreamingClientResponse<Output>
    ) async throws -> StreamingClientResponse<Output> {
        let method = context.descriptor.fullyQualifiedMethod
        guard let responder = ScriptedServer.current?.responder else {
            ScriptedCallLog.append(method: method, outcome: "violation")
            fatalError("Scripted client called \(method) with no scripted server running")
        }
        if !responder.isRegistered(method) {
            guard responder.isRecording else {
                ScriptedCallLog.append(method: method, outcome: "violation")
                fatalError("Scripted scenario has no entry for \(method)")
            }
            ScriptedCallLog.append(method: method, outcome: "unscripted")
        }
        return try await next(request, context)
    }
}

/// The file of RPCs a scripted run made, one `method outcome` line each.
///
/// The outcomes are `ok`, `held`, `unimplemented`, a scripted status name such as `unavailable`,
/// `unscripted` (record runs only) and `violation`.
public enum ScriptedCallLog {

    /// Where the log is written: `scripted-calls.log` in the app's caches directory.
    public static var fileURL: URL {
        URL.cachesDirectory.appending(path: "scripted-calls.log")
    }

    private static let queue = DispatchQueue(label: "flipcash.scripted-call-log")

    /// Starts a fresh log, marking record runs before any client can issue an RPC.
    public static func reset(recording: Bool) throws {
        try queue.sync {
            let header = recording ? "scripted.session/Record unscripted\n" : ""
            try Data(header.utf8).write(to: fileURL, options: .atomic)
        }
    }

    /// Appends one line and returns once it is on disk, so a line written just before the app
    /// stops is not lost.
    static func append(method: String, outcome: String) {
        logger.info("Scripted RPC", metadata: ["method": "\(method)", "outcome": "\(outcome)"])
        queue.sync {
            let line = Data("\(method) \(outcome)\n".utf8)
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                handle.seekToEndOfFile()
                handle.write(line)
                try? handle.synchronize()
                try? handle.close()
            } else {
                try? line.write(to: fileURL)
            }
        }
    }
}
#endif
