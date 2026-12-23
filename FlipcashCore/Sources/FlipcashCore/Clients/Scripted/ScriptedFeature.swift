#if DEBUG
import Foundation
import GRPCCore

/// Supplies the handlers and initial state for one bundled feature.
public protocol ScriptedFeature {
    /// The feature file name without its extension.
    var id: String { get }
    /// Registers one session's handlers against its default seed.
    func register(_ calls: inout ScriptedCalls) throws
}

/// Mutable data shared by the base and the selected feature under the responder's lock.
public final class ScriptedState {
    /// The current USDF balance in quarks.
    public var balance: UInt64
    /// Display names keyed by user id.
    public var profiles: [Data: String]
    /// The user signed in for this run.
    public let account: ScriptedScenario.Account
    /// The one payment this session may take, and what it has served toward it.
    public let payment = ScriptedPaymentLedger()
    /// The one withdrawal this session may make; nil unless the scenario is a withdrawal.
    var withdraw: ScriptedWithdrawLedger?

    init(scenario: ScriptedScenario) {
        account = scenario.account
        balance = scenario.balance.usdfQuarks
        profiles = [account.userId.data: account.displayName]
    }
}

/// A request being served under the session lock.
public struct ScriptedCall {
    /// The serialized first request message.
    public let request: [UInt8]
    /// The one-based invocation number for this method.
    public let number: Int
    /// The current session, valid for the duration of the handler.
    public let state: ScriptedState
}

/// Registers handlers for one layer of the scenario.
public struct ScriptedCalls {
    /// Checks the request before the script runs, including on a scripted failure.
    public typealias Admission = (ScriptedCall) throws -> Void
    /// Produces a serialized response on a successful call.
    public typealias Builder = (ScriptedCall) throws -> [UInt8]

    /// The feature's default seed.
    public let seed: Data
    /// The session to populate before serving calls.
    public let state: ScriptedState

    enum Handler {
        case hold(first: ((ScriptedResponder) throws -> [UInt8])?)
        case answer(RPCError.Code?, Admission, Builder)
    }

    private(set) var handlers = [String: Handler]()
    private var duplicate: String?
    private var scriptCounts = [String: Int]()

    init(seed: Data, state: ScriptedState) {
        self.seed = seed
        self.state = state
    }

    /// Answers each admitted call.
    public mutating func reply(_ method: String, admit: @escaping Admission = { _ in }, _ build: @escaping Builder) {
        add(method, .answer(nil, admit, build))
    }

    /// Answers each admitted call, and requires the scenario to script exactly `count` of them.
    mutating func reply(_ method: String, count: Int, _ build: @escaping Builder) {
        scriptCounts[method] = count
        reply(method, build)
    }

    /// Fails the first admitted call and builds the reply to the retry.
    public mutating func failOnce(_ method: String, status: RPCError.Code = .unavailable,
                                  admit: @escaping Admission = { _ in }, _ build: @escaping Builder) {
        add(method, .answer(status, admit, build))
    }

    /// Accepts a stream without sending a response.
    public mutating func hold(_ method: String) {
        add(method, .hold(first: nil))
    }

    /// Sends one message when the stream opens, then holds it until cancellation.
    mutating func hold(_ method: String, first: @escaping (ScriptedResponder) throws -> [UInt8]) {
        add(method, .hold(first: first))
    }

    private mutating func add(_ method: String, _ handler: Handler) {
        if handlers.updateValue(handler, forKey: method) != nil {
            duplicate = method
        }
    }

    /// Refuses duplicate, missing or extra registrations, and a script whose length differs from the
    /// count its method was registered with, before the server starts.
    func validate(methods: Set<String>, scripts: [String: Int?]) throws {
        guard duplicate == nil, Set(handlers.keys) == methods else {
            throw ScriptedScenarioError.invalid("duplicate or mismatched registrations: \(duplicate ?? methods.symmetricDifference(handlers.keys).sorted().joined(separator: ", "))")
        }
        for (method, count) in scriptCounts {
            let scripted = scripts[method] ?? nil
            guard scripted == count else {
                throw ScriptedScenarioError.invalid("\(method) scripts \(scripted ?? 0) calls, but the seed makes \(count)")
            }
        }
    }
}

/// A request that violates the scenario and stops the run.
public struct ScriptedViolation: Error {
    let reason: String

    /// Describes the violated condition without including the request.
    public init(reason: String) {
        self.reason = reason
    }
}
#endif
