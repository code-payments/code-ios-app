//
//  ScriptedCallLogInterceptor.swift
//  FlipcashCore
//

#if DEBUG
import Foundation
import GRPCCore

private let logger = Logger(label: "flipcash.scripted-calls")

/// Records every RPC a client sends to a ``ScriptedServer`` and whether the server accepted it,
/// so a test run shows which calls its scenario left unscripted.
///
/// Each line goes to the log and to ``ScriptedCallLog/fileURL``, which a test reads from the app
/// container.
struct ScriptedCallLogInterceptor: ClientInterceptor {
    func intercept<Input: Sendable, Output: Sendable>(
        request: StreamingClientRequest<Input>,
        context: ClientContext,
        next: (StreamingClientRequest<Input>, ClientContext) async throws -> StreamingClientResponse<Output>
    ) async throws -> StreamingClientResponse<Output> {
        let method = context.descriptor.fullyQualifiedMethod
        do {
            let response = try await next(request, context)
            switch response.accepted {
            case .success:
                ScriptedCallLog.append(method: method, outcome: "ok")
            case .failure(let error):
                ScriptedCallLog.append(method: method, outcome: "\(error.code)")
            }
            return response
        } catch let error as RPCError {
            ScriptedCallLog.append(method: method, outcome: "\(error.code)")
            throw error
        }
    }
}

/// The file of RPCs a scripted run made, one `method outcome` line each.
public enum ScriptedCallLog {

    /// Where the log is written: `scripted-calls.log` in the app's caches directory.
    public static var fileURL: URL {
        URL.cachesDirectory.appending(path: "scripted-calls.log")
    }

    private static let queue = DispatchQueue(label: "flipcash.scripted-call-log")

    /// Empties the log, so it holds only the current run.
    public static func reset() {
        queue.sync {
            try? Data().write(to: fileURL)
        }
    }

    static func append(method: String, outcome: String) {
        logger.info("Scripted RPC", metadata: ["method": "\(method)", "outcome": "\(outcome)"])
        queue.async {
            let line = Data("\(method) \(outcome)\n".utf8)
            if let handle = try? FileHandle(forWritingTo: fileURL) {
                handle.seekToEndOfFile()
                handle.write(line)
                try? handle.close()
            } else {
                try? line.write(to: fileURL)
            }
        }
    }
}
#endif
