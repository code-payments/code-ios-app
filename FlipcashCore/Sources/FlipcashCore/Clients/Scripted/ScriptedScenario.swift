//
//  ScriptedScenario.swift
//  FlipcashCore
//

#if DEBUG
import Foundation
import GRPCCore

/// A scripted UI-test scenario, decoded from the JSON file whose canonical copy is
/// `test-vectors/scenarios/e2e/<id>.json` in the orchestrator repo. The app bundles a byte-identical
/// copy in DEBUG builds only.
///
/// The file says what each scripted method answers; ``ScriptedResponder`` turns that into replies.
public struct ScriptedScenario: Decodable, Sendable {

    /// The only schema number this reader accepts.
    public static let supportedSchema = 1

    /// The signed-in account the scenario serves.
    public struct Account: Decodable, Sendable {
        /// The user id `Login` returns, 16 bytes as hex.
        public let userId: HexBytes
        /// The display name `GetProfile` returns for the account.
        public let displayName: String
    }

    /// The account's balance.
    public struct Balance: Decodable, Sendable {
        /// The primary USDF account's balance, in quarks (6 decimals).
        public let usdfQuarks: UInt64
    }

    /// A member of the scripted chat.
    public struct Member: Decodable, Sendable {
        /// The member's user id, as hex.
        public let userId: HexBytes
        /// The member's display name.
        public let displayName: String
    }

    /// A message seeded in the scripted chat.
    public struct Message: Decodable, Sendable {
        /// The message id, counted from 1.
        public let id: UInt64
        /// The sender's user id, as hex.
        public let senderId: HexBytes
        /// The plaintext body.
        public let text: String
        /// When the message was sent.
        public let sentAt: Date
    }

    /// The one group chat the feed holds.
    public struct Chat: Decodable, Sendable {
        /// The chat id, as hex.
        public let id: HexBytes
        /// The chat's title.
        public let title: String
        /// Always false: a private chat needs handler crypto, which this reader does not do.
        public let isPrivate: Bool
        /// Always empty: rules are out of scope for the scripted server.
        public let rules: [String]
        /// When the members joined.
        public let createdAt: Date
        /// The members, the account first.
        public let members: [Member]
        /// The seeded messages, oldest first.
        public let messages: [Message]
    }

    /// How a scripted method answers.
    public struct RPC: Decodable, Sendable {
        /// The reply the method gives.
        public let reply: Reply
        /// The answer to each call in turn, when the answer depends on the call number. Entry k
        /// answers call k; a call past the end is a violation.
        public let script: [Step]?
    }

    /// The replies a scripted method can give.
    public enum Reply: String, Decodable, Sendable {
        case unauthenticatedFlags
        case login
        case profile
        case openAccountsOnly
        case balance
        case usdfMint
        case hold
        case groupFeed
        case emptyFeed
        case chat
        case messages
        case unchanged
        case echo
    }

    /// One entry of a method's script: answer normally, or fail with a status.
    public enum Step: Decodable, Sendable, Equatable {
        case ok
        case status(RPCError.Code)

        public init(from decoder: any Decoder) throws {
            let name = try decoder.singleValueContainer().decode(String.self)
            if name == "ok" {
                self = .ok
            } else if let code = RPCError.Code(scriptedName: name) {
                self = .status(code)
            } else {
                throw ScriptedScenarioError.invalid("unknown script step \(name)")
            }
        }
    }

    public let schema: Int
    public let id: String
    public let account: Account
    public let balance: Balance
    public let chat: Chat
    /// One entry per scripted method, keyed by fully qualified method name.
    public let rpc: [String: RPC]
    /// The methods that are accepted and never completed.
    public let hold: [String]

    /// Decodes and checks a scenario file.
    ///
    /// - Parameter id: the id the file was looked up by, which the file's own `id` must equal.
    /// - Throws: ``ScriptedScenarioError`` when the file does not decode or breaks a rule of the
    ///   schema.
    public init(json: Data, id expectedID: String) throws {
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            self = try decoder.decode(Self.self, from: json)
        } catch let error as ScriptedScenarioError {
            throw error
        } catch {
            throw ScriptedScenarioError.invalid("does not decode: \(error)")
        }
        try validate(expectedID: expectedID)
    }

    private func validate(expectedID: String) throws {
        guard schema == Self.supportedSchema else {
            throw ScriptedScenarioError.invalid("schema \(schema) is not \(Self.supportedSchema)")
        }
        guard id == expectedID else {
            throw ScriptedScenarioError.invalid("id \(id) is not \(expectedID)")
        }
        guard !chat.isPrivate, chat.rules.isEmpty else {
            throw ScriptedScenarioError.invalid("the chat must be non-private with no rules")
        }
        let held = Set(hold)
        for (method, entry) in rpc {
            guard method.split(separator: "/").count == 2 else {
                throw ScriptedScenarioError.invalid("method \(method) is not service/method")
            }
            guard (entry.reply == .hold) == held.contains(method) else {
                throw ScriptedScenarioError.invalid("method \(method) must be held exactly when its reply is hold")
            }
        }
        guard held.isSubset(of: rpc.keys) else {
            throw ScriptedScenarioError.invalid("a held method has no rpc entry")
        }
    }
}

/// The methods one app answers UNIMPLEMENTED for a scenario without failing the run. Each app
/// keeps its own beside its scenario copy, so the shared file never changes for one platform.
public struct ScriptedAllowlist: Decodable, Sendable {
    /// The id of the scenario the list belongs to.
    public let scenario: String
    /// Fully qualified method names answered UNIMPLEMENTED.
    public let unimplemented: [String]

    /// Decodes an allowlist and checks it against `scenario`.
    public init(json: Data, scenario: ScriptedScenario) throws {
        do {
            self = try JSONDecoder().decode(Self.self, from: json)
        } catch {
            throw ScriptedScenarioError.invalid("allowlist does not decode: \(error)")
        }
        guard self.scenario == scenario.id else {
            throw ScriptedScenarioError.invalid("allowlist is for \(self.scenario), not \(scenario.id)")
        }
        let scripted = Set(scenario.rpc.keys)
        if let both = unimplemented.first(where: scripted.contains) {
            throw ScriptedScenarioError.invalid("\(both) is both scripted and allowlisted")
        }
    }
}

/// Why a scenario or allowlist file was refused.
public enum ScriptedScenarioError: Error, Equatable {
    case invalid(String)
}

/// Bytes written in JSON as a lower-case hex string.
public struct HexBytes: Decodable, Sendable, Equatable {
    /// The decoded bytes.
    public let data: Data

    public init(from decoder: any Decoder) throws {
        let string = try decoder.singleValueContainer().decode(String.self)
        guard let data = Data(hexString: string) else {
            throw ScriptedScenarioError.invalid("\(string) is not hex")
        }
        self.data = data
    }
}

private extension Data {
    init?(hexString: String) {
        guard hexString.count.isMultiple(of: 2), !hexString.isEmpty else { return nil }
        var bytes: [UInt8] = []
        bytes.reserveCapacity(hexString.count / 2)
        var index = hexString.startIndex
        while index < hexString.endIndex {
            let next = hexString.index(index, offsetBy: 2)
            guard let byte = UInt8(hexString[index..<next], radix: 16) else { return nil }
            bytes.append(byte)
            index = next
        }
        self.init(bytes)
    }
}

extension RPCError.Code {
    /// The lower-case gRPC status names a scenario script and the call log use, so both apps write
    /// the same outcome for the same status.
    static let scriptedNames: [(String, RPCError.Code)] = [
        ("cancelled", .cancelled),
        ("unknown", .unknown),
        ("invalid_argument", .invalidArgument),
        ("deadline_exceeded", .deadlineExceeded),
        ("not_found", .notFound),
        ("already_exists", .alreadyExists),
        ("permission_denied", .permissionDenied),
        ("resource_exhausted", .resourceExhausted),
        ("failed_precondition", .failedPrecondition),
        ("aborted", .aborted),
        ("out_of_range", .outOfRange),
        ("unimplemented", .unimplemented),
        ("internal", .internalError),
        ("unavailable", .unavailable),
        ("data_loss", .dataLoss),
        ("unauthenticated", .unauthenticated),
    ]

    init?(scriptedName: String) {
        guard let code = Self.scriptedNames.first(where: { $0.0 == scriptedName })?.1 else { return nil }
        self = code
    }

    /// This status's lower-case gRPC name, as the call log writes it.
    var scriptedName: String {
        Self.scriptedNames.first(where: { $0.1 == self })?.0 ?? "unknown"
    }
}
#endif
