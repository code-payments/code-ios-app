//
//  ScriptedResponder.swift
//  FlipcashCore
//

#if DEBUG
import Foundation
import FlipcashAPI
import GRPCCore
import SwiftProtobuf

/// What the scripted server does with one call.
public enum ScriptedReply: Sendable, Equatable {
    /// Answers with these serialized response bytes, then ends the call OK.
    case response([UInt8])
    /// Fails the call with a status the scenario's script names.
    case failure(RPCError.Code)
    /// Accepts the call and never completes it.
    case hold
    /// An allowlisted method: answers UNIMPLEMENTED.
    case unimplemented
    /// A method neither scripted nor allowlisted, during a record run: answers UNIMPLEMENTED.
    case unscripted
    /// A call the scenario forbids. The caller logs it and stops the app.
    case violation(String)
    /// A call the scenario forbids that is answered PERMISSION_DENIED instead of stopping the app,
    /// such as a payment intent. The call log records it as a violation.
    case refused(String)

    /// The outcome the call log writes for this reply.
    public var outcome: String {
        switch self {
        case .response: "ok"
        case .failure(let code): code.scriptedName
        case .hold: "held"
        case .unimplemented: "unimplemented"
        case .unscripted: "unscripted"
        case .violation, .refused: "violation"
        }
    }
}

/// One held stream's subscription to the session's changes.
struct ScriptedPushes: Sendable {
    /// How often the stream pings. The app reconnects after two missed pings, or 15 s without one.
    static let pingSeconds: Int64 = 5

    /// What the stream sends, in order, until ``close``.
    let messages: AsyncStream<[UInt8]>
    fileprivate let sink: AsyncStream<[UInt8]>.Continuation
    /// Removes the subscription, so later changes reach only the streams still open.
    let close: @Sendable () -> Void

    /// Queues a keepalive behind the messages already waiting.
    func ping() throws {
        sink.yield(try Ocp_Currency_V1_StreamLiveMintDataResponse.with {
            $0.ping.timestamp = .init(date: .now)
            $0.ping.pingDelay.seconds = Self.pingSeconds
        }.serializedBytes())
    }
}

/// Serializes admission, script advancement and reply construction for one session.
public final class ScriptedResponder: @unchecked Sendable {

    /// The scenario being served.
    public let scenario: ScriptedScenario
    /// Whether an unlisted call is recorded instead of stopping the app.
    public let isRecording: Bool

    private let allowlisted: Set<String>
    private let lock = NSLock()
    private let state: ScriptedState
    private let handlers: [String: ScriptedCalls.Handler]
    private var counts: [String: Int] = [:]

    /// Resolves the bundled registrations before the first RPC.
    public convenience init(scenario: ScriptedScenario, allowlist: ScriptedAllowlist, isRecording: Bool) throws {
        try self.init(scenario: scenario, allowlist: allowlist, isRecording: isRecording, features: ScriptedFeatures.all)
    }

    /// Resolves an explicit feature list under the same contract as an app launch.
    public init(scenario: ScriptedScenario, allowlist: ScriptedAllowlist, isRecording: Bool,
                features: [any ScriptedFeature]) throws {
        self.scenario = scenario
        self.isRecording = isRecording
        allowlisted = Set(allowlist.unimplemented)
        state = ScriptedState(scenario: scenario)
        guard allowlist.scenario == scenario.id, allowlisted.isDisjoint(with: scenario.rpc.keys),
              Set(features.map(\.id)).count == features.count,
              !features.contains(where: { $0.id == ScriptedScenario.baseID }) else {
            throw ScriptedScenarioError.invalid("invalid allowlist or duplicate feature id")
        }

        var base = ScriptedCalls(seed: Data(), state: state)
        base.registerBase()
        var registered = base.handlers
        if let seed = scenario.seed {
            guard let feature = features.first(where: { $0.id == scenario.id }),
                  !scenario.featureMethods.contains(ScriptedCalls.submitIntent) else {
                throw ScriptedScenarioError.invalid("unknown feature or attempt to replace SubmitIntent")
            }
            var calls = ScriptedCalls(seed: seed, state: state)
            try feature.register(&calls)
            try calls.validate(methods: scenario.featureMethods, scripts: scenario.rpc.mapValues { $0.script?.count })
            registered.merge(calls.handlers) { _, replacement in replacement }
        }
        guard Set(registered.keys) == Set(scenario.rpc.keys) else {
            throw ScriptedScenarioError.invalid("registered methods differ from the scenario")
        }
        for (method, handler) in registered {
            let script = scenario.rpc[method]?.script
            let held = scenario.hold.contains(method)
            let matches: Bool
            switch handler {
            case .hold:
                matches = held
            case .answer(let status?, _, _):
                matches = !held && script == [.status(status), .ok]
            case .answer(nil, _, _):
                matches = !held && (method == ScriptedCalls.submitIntent ? script == [.ok] : script?.allSatisfy { $0 == .ok } ?? true)
            }
            guard matches else {
                throw ScriptedScenarioError.invalid("handler differs from script for \(method)")
            }
        }
        handlers = registered
    }

    /// Every method the server registers, including the allowlists.
    public var registeredMethods: [String] {
        Array(handlers.keys) + allowlisted.sorted() + (servesSwaps ? [ScriptedWithdrawConversation.swapMethod] : [])
    }

    /// Whether the server answers this method itself.
    public func isRegistered(_ method: String) -> Bool {
        handlers[method] != nil || allowlisted.contains(method)
            || (servesSwaps && method == ScriptedWithdrawConversation.swapMethod)
    }

    /// Whether the scenario scripts a sale or a send. The app calls `StatefulSwap`, which no
    /// scenario names, so the server registers it for them.
    private var servesSwaps: Bool {
        handlers[ScriptedWithdrawConversation.sale] != nil || handlers[ScriptedWithdrawConversation.send] != nil
    }

    /// Runs `body` on the session state under the lock that serializes every handler.
    func withState<T>(_ body: (ScriptedState) throws -> T) rethrows -> T {
        try lock.withLock { try body(state) }
    }

    /// Builds the initial message for a held stream, if the feature provides one.
    func firstMessage(for method: String) throws -> [UInt8]? {
        guard case .hold(let first) = handlers[method] else { return nil }
        return try first?(self)
    }

    /// The messages a held stream sends as the session changes, for a feature that sends them.
    func pushes(for method: String) throws -> ScriptedPushes? {
        guard method == "ocp.currency.v1.Currency/StreamLiveMintData",
              let (id, messages, sink) = try withState({ try $0.withdraw?.subscribe() }) else { return nil }
        return ScriptedPushes(messages: messages, sink: sink) { [self] in
            withState { $0.withdraw?.unsubscribe(id) }
        }
    }

    /// Applies a withdrawal's release when the test signals it, or returns nil when there is none.
    func releaseOnSignal() -> Task<Void, Never>? {
        guard let signal = withState({ $0.withdraw?.awaitRelease }) else { return nil }
        return Task { [weak self] in
            while !Task.isCancelled {
                guard await signal() else { continue }
                do {
                    try self?.withState { try $0.withdraw?.release() }
                } catch {
                    fatalError("Scripted release failed: \(error)")
                }
                return
            }
        }
    }

    /// Checks the request even when the script will fail or refuse this call. `log` runs once with
    /// the reply; for an answered call it runs under the session lock, so the log keeps the order
    /// in which calls and releases took effect.
    public func respond(method: String, request: [UInt8], log: (ScriptedReply) -> Void = { _ in }) -> ScriptedReply {
        guard let handler = handlers[method] else {
            let reply: ScriptedReply = allowlisted.contains(method) ? .unimplemented
                : isRecording ? .unscripted : .violation("\(method) is neither scripted nor allowlisted")
            log(reply)
            return reply
        }
        switch handler {
        case .hold:
            log(.hold)
            return .hold
        case .answer(let failure, let admit, let build):
            return lock.withLock {
                let reply = answer(method: method, request: request, failure: failure, admit: admit, build: build)
                log(reply)
                return reply
            }
        }
    }

    /// Runs one answered call. The caller holds the lock.
    private func answer(method: String, request: [UInt8], failure: RPCError.Code?,
                        admit: ScriptedCalls.Admission, build: ScriptedCalls.Builder) -> ScriptedReply {
        let number = counts[method, default: 0] + 1
        let call = ScriptedCall(request: request, number: number, state: state)
        do {
            try admit(call)
            if let script = scenario.rpc[method]?.script, number > script.count {
                return .violation("\(method) call \(number) is past its script of \(script.count)")
            }
            counts[method] = number
            if let failure, number == 1 {
                return .failure(failure)
            }
            return .response(try build(call))
        } catch let refusal as ScriptedRefusal {
            return .refused(refusal.reason)
        } catch let violation as ScriptedViolation {
            return .violation(violation.reason)
        } catch is BinaryDecodingError where method == ScriptedCalls.submitIntent
                    && (handlers[ScriptedPaymentConversation.method] != nil || state.withdraw != nil) {
            // A payment scenario refuses a garbled intent like any other bad payment.
            return .refused("SubmitIntent did not decode")
        } catch {
            return .violation("\(method) request or response does not decode")
        }
    }
}

private extension ScriptedCalls {
    static let submitIntent = "ocp.transaction.v1.Transaction/SubmitIntent"

    mutating func registerBase() {
        hold("flipcash.event.v1.EventStreaming/StreamEvents")
        hold("ocp.currency.v1.Currency/StreamLiveMintData")

        reply("flipcash.account.v1.Account/GetUnauthenticatedUserFlags") { call in
            _ = try Flipcash_Account_V1_GetUnauthenticatedUserFlagsRequest(serializedBytes: call.request)
            return try Flipcash_Account_V1_GetUnauthenticatedUserFlagsResponse.with {
                $0.result = .ok
                $0.userFlags = .init()
            }.serializedBytes()
        }

        reply("flipcash.account.v1.Account/Login") { call in
            let request = try Flipcash_Account_V1_LoginRequest(serializedBytes: call.request)
            // The first valid login key is the payer; a later login cannot replace or clear it.
            if call.state.payment.owner == nil {
                call.state.payment.owner = try? PublicKey(request.auth.keyPair.pubKey.value)
            }
            return try Flipcash_Account_V1_LoginResponse.with {
                $0.result = .ok
                $0.userID = .with { $0.value = call.state.account.userId.data }
            }.serializedBytes()
        }

        reply("flipcash.profile.v1.Profile/GetProfile") { call in
            let request = try Flipcash_Profile_V1_GetProfileRequest(serializedBytes: call.request)
            return try Flipcash_Profile_V1_GetProfileResponse.with {
                $0.result = .ok
                $0.userProfile = .with {
                    $0.userID = request.userID
                    $0.displayName = call.state.profiles[request.userID.value] ?? call.state.account.displayName
                }
            }.serializedBytes()
        }

        reply(Self.submitIntent, admit: { call in
            let request = try Ocp_Transaction_V1_SubmitIntentRequest(serializedBytes: call.request)
            guard case .submitActions(let actions) = request.request, case .openAccounts = actions.metadata.type else {
                throw ScriptedRefusal(reason: "SubmitIntent accepts only open-accounts intents")
            }
        }) { _ in
            try Ocp_Transaction_V1_SubmitIntentResponse.with {
                $0.success = .with { $0.code = .ok }
            }.serializedBytes()
        }

        reply("ocp.account.v1.Account/GetTokenAccountInfos") { call in
            let request = try Ocp_Account_V1_GetTokenAccountInfosRequest(serializedBytes: call.request)
            let owner = request.owner
            return try Ocp_Account_V1_GetTokenAccountInfosResponse.with {
                $0.result = .ok
                $0.tokenAccountInfos = [
                    PublicKey.usdf.base58: .with {
                        $0.address = owner
                        $0.owner = owner
                        $0.authority = owner
                        $0.mint = PublicKey.usdf.solanaAccountID
                        $0.accountType = .primary
                        $0.balanceSource = .blockchain
                        $0.balance = call.state.balance
                    },
                ]
            }.serializedBytes()
        }

        reply("ocp.currency.v1.Currency/GetMints") { call in
            _ = try Ocp_Currency_V1_GetMintsRequest(serializedBytes: call.request)
            return try Ocp_Currency_V1_GetMintsResponse.with {
                $0.result = .ok
                $0.metadataByAddress = [
                    PublicKey.usdf.base58: .with {
                        $0.address = PublicKey.usdf.solanaAccountID
                        $0.decimals = 6
                        $0.name = "USDF"
                        $0.symbol = "USDF"
                    },
                ]
            }.serializedBytes()
        }

        reply("flipcash.chat.v1.Chat/GetGroupChatFeed") { call in
            _ = try Flipcash_Chat_V1_GetGroupChatFeedRequest(serializedBytes: call.request)
            return try Flipcash_Chat_V1_GetGroupChatFeedResponse().serializedBytes()
        }

        reply("flipcash.chat.v1.Chat/GetDmChatFeed") { call in
            _ = try Flipcash_Chat_V1_GetDmChatFeedRequest(serializedBytes: call.request)
            return try Flipcash_Chat_V1_GetDmChatFeedResponse.with { $0.result = .ok }.serializedBytes()
        }
    }
}

/// A request the scenario refuses with PERMISSION_DENIED rather than stopping the app.
private struct ScriptedRefusal: Error {
    let reason: String
}
#endif
