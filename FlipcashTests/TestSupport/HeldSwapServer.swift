//
//  HeldSwapServer.swift
//  FlipcashTests
//

#if DEBUG
import Foundation
import os
import GRPCCore
import GRPCNIOTransportHTTP2
@testable import FlipcashCore

/// A ``ScriptedServer`` that can keep back one answer, so a test can act between the phases of the
/// shipping client's own swap, or before a read is stored. It counts what reaches it, and answers only what a
/// withdrawal calls, so an app session's feeds and streams stay out of the counts and the call log.
final class HeldSwapServer: Sendable {

    /// An answer it can keep back.
    enum Answer: Sendable {
        /// That the swap was created. The ledger has it by then.
        case creation
        /// The terms a funding intent signs. The client has asked to fund by then.
        case fundingTerms
        /// The account's flags, its token accounts, or the metadata of mints.
        case userFlags, accounts, mints
        /// The swaps that wait on their funding.
        case pendingSwaps

        fileprivate var method: String {
            switch self {
            case .creation: ScriptedWithdrawConversation.swapMethod
            case .fundingTerms: "ocp.transaction.v1.Transaction/SubmitIntent"
            case .userFlags: "flipcash.account.v1.Account/GetUserFlags"
            case .accounts: "ocp.account.v1.Account/GetTokenAccountInfos"
            case .mints: "ocp.currency.v1.Currency/GetMints"
            case .pendingSwaps: "ocp.transaction.v1.Transaction/GetPendingSwaps"
            }
        }

        /// The position of the answer among what the server writes in its call.
        fileprivate var write: Int {
            switch self {
            case .creation: 1
            case .fundingTerms, .userFlags, .accounts, .mints, .pendingSwaps: 0
            }
        }
    }

    private struct State {
        var calls: [String] = []
        var fundingMessages = 0
        var isHeld = false
        var isReleased = false
        var isStopped = false
        var parked: CheckedContinuation<Void, Never>?
    }

    let port: Int
    private let scripted: ScriptedServer
    private let state: OSAllocatedUnfairLock<State>

    /// Every withdrawal method called, in order.
    var calls: [String] { state.withLock { $0.calls } }
    /// How many times a client asked for the swaps that wait on their funding.
    var pendingReads: Int { calls.count { $0 == Answer.pendingSwaps.method } }
    /// How many swaps a client asked to create.
    var creations: Int { calls.count { $0 == Answer.creation.method } }
    /// How many times a client asked to fund a swap.
    var fundings: Int { calls.count { $0 == Answer.fundingTerms.method } }
    /// How many messages clients sent to fund swaps: the request, then its signatures.
    var fundingMessages: Int { state.withLock { $0.fundingMessages } }
    /// Whether the answer is being kept back.
    var isHolding: Bool { state.withLock { $0.isHeld && !$0.isReleased } }

    /// Changes the bytes of an answer to the method it is given, before they are sent.
    typealias Rewrite = @Sendable (_ method: String, _ answer: [UInt8]) throws -> [UInt8]

    /// Serves `responder` and keeps back the first `answer` until ``release()``.
    ///
    /// - Parameter rewrite: Run on every message the server writes, once a held one is released.
    init(_ responder: ScriptedResponder, holding answer: Answer, rewriting rewrite: Rewrite? = nil) async throws {
        // The app's clients stop the process unless a scripted server is current.
        scripted = try await ScriptedServer.start(responder: responder)
        let state = OSAllocatedUnfairLock(initialState: State())
        var router = RPCRouter<HTTP2ServerTransport.Posix>()
        for method in responder.registeredMethods where Self.serves(method) {
            let parts = method.split(separator: "/")
            router.registerHandler(
                forMethod: MethodDescriptor(fullyQualifiedService: String(parts[0]), method: String(parts[1])),
                deserializer: RawBytesCodec(),
                serializer: RawBytesCodec()
            ) { request, context in
                let isStopped = state.withLock { state in
                    if !state.isStopped { state.calls.append(method) }
                    return state.isStopped
                }
                if isStopped { throw RPCError(code: .unavailable, message: "stopped") }
                let messages = request.messages.map { message in
                    if method == Answer.fundingTerms.method { state.withLock { $0.fundingMessages += 1 } }
                    return message
                }
                return StreamingServerResponse(of: [UInt8].self) { base in
                    let writer = rewrite.map { rewrite in
                        RPCWriter(wrapping: RewritingWriter(base: base) { try rewrite(method, $0) })
                    } ?? base
                    try await ScriptedServer.serve(
                        method: method,
                        requests: RPCAsyncSequence(wrapping: messages),
                        writer: method == answer.method
                            ? RPCWriter(wrapping: HoldingWriter(base: writer, index: answer.write) { await Self.park(state) })
                            : writer,
                        responder: responder,
                        cancellation: context.cancellation
                    )
                    return [:]
                }
            }
        }
        let transport = HTTP2ServerTransport.Posix(
            address: .ipv4(host: "127.0.0.1", port: 0), transportSecurity: .plaintext, config: .defaults
        )
        let server = GRPCServer(transport: transport, router: router)
        // Never cancelled: NIO stops the process when a client opens a stream on a server that is
        // shutting down, and an app session's clients outlive their test.
        Task { try? await server.serve() }
        guard let port = try await transport.listeningAddress.ipv4?.port else {
            throw ScriptedServerError.noLoopbackAddress
        }
        self.port = port
        self.state = state
    }

    /// Sends the answer it kept back, and keeps back no other.
    func release() {
        let parked = state.withLock { state in
            state.isReleased = true
            defer { state.parked = nil }
            return state.parked
        }
        parked?.resume()
    }

    /// Refuses every later call.
    func stop() {
        state.withLock { $0.isStopped = true }
        release()
        scripted.stop()
    }

    private static func serves(_ method: String) -> Bool {
        method == Answer.userFlags.method
            || method.hasPrefix("ocp.") && method != "ocp.currency.v1.Currency/StreamLiveMintData"
    }

    private static func park(_ state: OSAllocatedUnfairLock<State>) async {
        await withCheckedContinuation { continuation in
            let passes = state.withLock { state in
                guard !state.isHeld, !state.isReleased else { return true }
                state.isHeld = true
                state.parked = continuation
                return false
            }
            if passes { continuation.resume() }
        }
    }
}

/// Writes what `rewrite` makes of each message.
private final class RewritingWriter: RPCWriterProtocol, Sendable {
    typealias Element = [UInt8]
    private let base: RPCWriter<[UInt8]>
    private let rewrite: @Sendable ([UInt8]) throws -> [UInt8]

    init(base: RPCWriter<[UInt8]>, rewrite: @escaping @Sendable ([UInt8]) throws -> [UInt8]) {
        self.base = base
        self.rewrite = rewrite
    }

    func write(_ element: [UInt8]) async throws {
        try await base.write(rewrite(element))
    }

    func write(contentsOf elements: some Sequence<[UInt8]>) async throws {
        for element in elements { try await write(element) }
    }
}

/// Waits for `hold` before it writes the message at `index`.
private final class HoldingWriter: RPCWriterProtocol, Sendable {
    typealias Element = [UInt8]
    private let base: RPCWriter<[UInt8]>
    private let index: Int
    private let hold: @Sendable () async -> Void
    private let written = OSAllocatedUnfairLock(initialState: 0)

    init(base: RPCWriter<[UInt8]>, index: Int, hold: @escaping @Sendable () async -> Void) {
        self.base = base
        self.index = index
        self.hold = hold
    }

    func write(_ element: [UInt8]) async throws {
        let position = written.withLock { count in
            defer { count += 1 }
            return count
        }
        if position == index { await hold() }
        try await base.write(element)
    }

    func write(contentsOf elements: some Sequence<[UInt8]>) async throws {
        for element in elements { try await write(element) }
    }
}
#endif
