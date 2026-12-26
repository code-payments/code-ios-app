//
//  ScriptedScenario.swift
//  FlipcashCore
//

#if DEBUG
import Foundation
import GRPCCore

/// The methods, account and feature seed selected before the server starts.
public struct ScriptedScenario: Sendable {

    /// The built-in session available without a feature.
    public static let baseID = "scripted-base"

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

    /// The outcomes a method must produce in order, or nil for unbounded calls.
    public struct RPC: Decodable, Sendable {
        /// A call past the last step is a violation.
        public let script: [Step]?
        /// Whether this method may be absent from the call log.
        public let optional: Bool?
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

    /// The requested scenario's file name without the extension.
    public let id: String
    /// The identity returned by login.
    public let account: Account
    /// The balance at the start of the session.
    public let balance: Balance
    /// The merged methods for this platform.
    public let rpc: [String: RPC]
    /// Streams that stay open until cancelled.
    public let hold: Set<String>
    /// The feature's default seed, decoded by the selected feature.
    public let seed: Data?
    /// The registrations the selected feature must supply, including replacements.
    let featureMethods: Set<String>

    /// Loads the base alone or merges a feature with its required sibling base.
    public init(json: Data, id: String, base: Data? = nil) throws {
        guard id.wholeMatch(of: /[a-z0-9-]+/) != nil else {
            throw ScriptedScenarioError.invalid("invalid scenario id")
        }
        let isBase = id == Self.baseID
        guard let baseJSON = isBase ? json : base else {
            throw ScriptedScenarioError.invalid("missing scripted-base")
        }
        let root = try ScriptedObject(data: baseJSON)
        try root.check(["schema", "id", "account", "balance", "rpc", "hold", "platforms"])
        account = try root.object("account").decode(Account.self, keys: ["userId", "displayName"])
        balance = try root.object("balance").decode(Balance.self, keys: ["usdfQuarks"])
        self.id = id

        var methods = [String: RPC]()
        var held = Set<String>()
        var platforms = [String: Platform]()
        try root.merge(id: Self.baseID, methods: &methods, held: &held, platforms: &platforms)
        if isBase {
            seed = nil
            featureMethods = []
        } else {
            let feature = try ScriptedObject(data: json)
            try feature.check(["schema", "id", "base", "seeds", "rpc"], optional: ["hold", "platforms"])
            guard feature.values["base"] as? String == Self.baseID else {
                throw ScriptedScenarioError.invalid("unknown base")
            }
            let seeds = try feature.object("seeds")
            try seeds.check(["default"])
            seed = try JSONSerialization.data(withJSONObject: seeds.object("default").values)
            let inherited = Set(platforms["ios", default: .init()].rpc.keys)
            try feature.merge(id: id, methods: &methods, held: &held, platforms: &platforms)
            let added = Set(platforms["ios", default: .init()].rpc.keys).subtracting(inherited)
            featureMethods = Set(try feature.object("rpc").values.keys).union(added)
        }
        rpc = methods.merging(platforms["ios"]?.rpc ?? [:]) { existing, _ in existing }
        hold = held
    }

    fileprivate struct Platform {
        var rpc = [String: RPC]()
        var optional = Set<String>()
    }
}

/// Checks schema keys before decoding, since Decodable ignores unknown keys.
struct ScriptedObject {
    let values: [String: Any]

    init(data: Data) throws {
        try self.init(try? JSONSerialization.jsonObject(with: data))
    }

    init(_ object: Any?) throws {
        guard let values = object as? [String: Any] else {
            throw ScriptedScenarioError.invalid("expected an object")
        }
        self.values = values
    }

    func object(_ key: String) throws -> Self {
        try Self(values[key])
    }

    func check(_ required: Set<String>, optional: Set<String> = []) throws {
        guard required.isSubset(of: values.keys), Set(values.keys).isSubset(of: required.union(optional)),
              !values.values.contains(where: { $0 is NSNull }) else {
            throw ScriptedScenarioError.invalid("missing, null or unknown field")
        }
    }

    func decode<T: Decodable>(_ type: T.Type, keys: Set<String>, optional: Set<String> = []) throws -> T {
        try check(keys, optional: optional)
        let decoder = JSONDecoder()
        decoder.dateDecodingStrategy = .iso8601
        do {
            return try decoder.decode(type, from: JSONSerialization.data(withJSONObject: values))
        } catch {
            throw ScriptedScenarioError.invalid("invalid \(type)")
        }
    }

    private func names(_ key: String) throws -> Set<String> {
        guard let value = values[key] else { return [] }
        guard let names = value as? [String], Set(names).count == names.count else {
            throw ScriptedScenarioError.invalid("invalid \(key)")
        }
        return Set(names)
    }

    private func entries(platform: Bool) throws -> [String: ScriptedScenario.RPC] {
        var entries = [String: ScriptedScenario.RPC]()
        for (name, value) in values {
            let rpc = try Self(value).decode(ScriptedScenario.RPC.self, keys: [], optional: ["script", "optional"])
            guard name.wholeMatch(of: /[A-Za-z0-9_.]+\/[A-Za-z0-9_]+/) != nil,
                  rpc.script?.isEmpty != true, rpc.optional != true || (!platform && rpc.script == nil) else {
                throw ScriptedScenarioError.invalid("invalid rpc \(name)")
            }
            entries[name] = rpc
        }
        return entries
    }

    fileprivate func merge(id: String, methods: inout [String: ScriptedScenario.RPC], held: inout Set<String>,
                           platforms: inout [String: ScriptedScenario.Platform]) throws {
        let additions = try object("rpc").entries(platform: false)
        let holds = try names("hold")
        guard values["schema"] as? Int == 2, values["id"] as? String == id, !additions.isEmpty,
              holds.allSatisfy({ additions[$0] != nil && additions[$0]?.script == nil && additions[$0]?.optional != true }) else {
            throw ScriptedScenarioError.invalid("invalid schema, id, rpc or hold for \(id)")
        }
        methods.merge(additions) { _, replacement in replacement }
        held.subtract(additions.keys)
        held.formUnion(holds)

        let overrides = try Self(values["platforms"] ?? [:])
        try overrides.check([], optional: ["android", "ios"])
        for name in ["android", "ios"] {
            let extra = try Self(overrides.values[name] ?? [:])
            try extra.check([], optional: ["rpc", "optional"])
            var platform = platforms[name, default: .init()]
            let rpc = try Self(extra.values["rpc"] ?? [:]).entries(platform: true)
            let optional = try extra.names("optional")
            guard Set(platform.rpc.keys).isDisjoint(with: rpc.keys), platform.optional.isDisjoint(with: optional) else {
                throw ScriptedScenarioError.invalid("duplicate \(name) method")
            }
            platform.rpc.merge(rpc) { existing, _ in existing }
            platform.optional.formUnion(optional)
            guard Set(platform.rpc.keys).isDisjoint(with: methods.keys),
                  platform.optional.allSatisfy({ methods[$0] != nil && methods[$0]?.optional != true && !held.contains($0) }) else {
                throw ScriptedScenarioError.invalid("invalid \(name) method")
            }
            platforms[name] = platform
        }
    }
}

/// The methods one app answers UNIMPLEMENTED for a scenario without failing the run. Each app
/// keeps its own beside its scenario copy, so the shared file never changes for one platform.
public struct ScriptedAllowlist: Sendable {
    /// The id of the scenario the list belongs to.
    public let scenario: String
    /// Fully qualified method names answered UNIMPLEMENTED.
    public let unimplemented: [String]

    /// Joins the base and optional feature allowlists, checking each against the merged methods.
    public init(scenario: ScriptedScenario, files: [String: Data]) throws {
        self.scenario = scenario.id
        var methods = Set<String>()
        for (id, json) in files {
            let object = try ScriptedObject(data: json)
            try object.check(["scenario", "unimplemented"])
            guard id == scenario.id || id == ScriptedScenario.baseID, object.values["scenario"] as? String == id,
                  let names = object.values["unimplemented"] as? [String],
                  names.allSatisfy({ name in
                      name.wholeMatch(of: /[A-Za-z0-9_.]+\/[A-Za-z0-9_]+/) != nil &&
                          (scenario.rpc[name] == nil || (id == ScriptedScenario.baseID
                              && scenario.featureMethods.contains(name) && Self.isServed(name, by: scenario.id)))
                  }) else {
                throw ScriptedScenarioError.invalid("invalid or overlapping allowlist for \(id)")
            }
            methods.formUnion(names.filter { scenario.rpc[$0] == nil })
        }
        unimplemented = methods.sorted()
    }

    /// The only base allowlist entries a feature may answer itself, by exact scenario id.
    private static func isServed(_ name: String, by id: String) -> Bool {
        switch name {
        case "ocp.transaction.v1.Transaction/GetLimits": id == "request-pay"
        case WithdrawFeature.userFlags: WithdrawFeature.ids.contains(id)
        default: false
        }
    }

    /// Checks a single allowlist for this scenario.
    public init(json: Data, scenario: ScriptedScenario) throws {
        try self.init(scenario: scenario, files: [scenario.id: json])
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
