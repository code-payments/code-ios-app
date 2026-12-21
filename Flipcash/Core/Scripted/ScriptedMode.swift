//
//  ScriptedMode.swift
//  Flipcash
//

#if DEBUG
import Foundation
import FlipcashCore

private let logger = Logger(label: "flipcash.scripted-mode")

/// What the launch arguments ask scripted mode to do.
enum ScriptedLaunch: Equatable {
    /// A normal launch.
    case off
    /// Serve the bundled scenario `id`. `recording` is set by an `<id>:record` value, which
    /// measures a scenario and is never evidence that it passes.
    case scenario(id: String, recording: Bool)
}

/// Why scripted mode refuses a launch. Each one stops the app before any RPC.
enum ScriptedLaunchError: Error, Equatable {
    /// `--e2e-scenario` without `--ui-testing`.
    case missingUITestingFlag
    /// `--e2e-scenario` with no value after it.
    case missingScenarioID
    /// No bundled scenario, or no bundled allowlist, has this id.
    case unknownScenario(String)
    /// The bundled scenario or allowlist does not decode or validate.
    case malformedScenario(String)
}

/// Runs the app against an in-process ``ScriptedServer`` instead of production, for UI tests.
///
/// A UI test turns it on by launching with `--ui-testing --e2e-scenario <id>`, where `<id>` names
/// a scenario JSON bundled into DEBUG builds next to its `<id>.allow.json`. Both flags are
/// required, so the keychain reset that `--ui-testing` does always comes with it.
enum ScriptedMode {

    /// The launch argument naming the scenario to serve.
    static let argument = "--e2e-scenario"

    private static let recordSuffix = ":record"

    /// The running server, or nil when the app was not launched in scripted mode.
    nonisolated(unsafe) private(set) static var server: ScriptedServer?

    /// Reads the launch arguments. Without `--e2e-scenario` the launch is ``ScriptedLaunch/off``.
    static func parse(arguments: [String]) throws(ScriptedLaunchError) -> ScriptedLaunch {
        guard let index = arguments.firstIndex(of: argument) else {
            return .off
        }
        guard arguments.contains("--ui-testing") else {
            throw .missingUITestingFlag
        }
        guard
            arguments.indices.contains(index + 1),
            !arguments[index + 1].isEmpty,
            !arguments[index + 1].hasPrefix("-")
        else {
            throw .missingScenarioID
        }

        let value = arguments[index + 1]
        let recording = value.hasSuffix(recordSuffix)
        let id = recording ? String(value.dropLast(recordSuffix.count)) : value
        let allowed = Set("abcdefghijklmnopqrstuvwxyz0123456789-")
        guard !id.isEmpty, id.allSatisfy(allowed.contains) else {
            throw .unknownScenario(value)
        }
        return .scenario(id: id, recording: recording)
    }

    /// Loads scenario `id` and its allowlist from `bundle`.
    static func load(id: String, from bundle: Bundle) throws(ScriptedLaunchError) -> (ScriptedScenario, ScriptedAllowlist) {
        guard
            let scenarioURL = bundle.url(forResource: id, withExtension: "json"),
            let allowlistURL = bundle.url(forResource: "\(id).allow", withExtension: "json")
        else {
            throw .unknownScenario(id)
        }
        do {
            let scenario = try ScriptedScenario(json: Data(contentsOf: scenarioURL), id: id)
            let allowlist = try ScriptedAllowlist(json: Data(contentsOf: allowlistURL), scenario: scenario)
            return (scenario, allowlist)
        } catch {
            throw .malformedScenario("\(id): \(error)")
        }
    }

    /// Call once, before `Container` is built, so nothing has sent an RPC yet.
    ///
    /// A scripted launch starts the server and waits until it listens, so ``Container/network``
    /// can read its port. A normal launch removes what an earlier scripted run left in the
    /// keychain, and nothing else.
    static func prepareLaunch(arguments: [String] = CommandLine.arguments, bundle: Bundle = .main) {
        let launch: ScriptedLaunch
        do {
            launch = try parse(arguments: arguments)
        } catch {
            fatalError("Scripted launch refused: \(error)")
        }

        switch launch {
        case .off:
            ScriptedSession.removeLeftovers()

        case .scenario(let id, let recording):
            let scenario: ScriptedScenario
            let allowlist: ScriptedAllowlist
            do {
                (scenario, allowlist) = try load(id: id, from: bundle)
            } catch {
                fatalError("Scripted launch refused: \(error)")
            }
            ScriptedSession.begin(userID: scenario.account.userId.data)
            ScriptedCallLog.reset()
            let responder = ScriptedResponder(scenario: scenario, allowlist: allowlist, isRecording: recording)
            server = startServer(responder: responder)
            logger.info("Scripted mode on", metadata: [
                "scenario": "\(id)",
                "recording": "\(recording)",
            ])
        }
    }

    private static func startServer(responder: ScriptedResponder) -> ScriptedServer {
        let started = DispatchSemaphore(value: 0)
        let result = ResultBox()
        Task.detached {
            do {
                result.value = .success(try await ScriptedServer.start(responder: responder) { owner in
                    ScriptedSession.recordOwner(owner)
                })
            } catch {
                result.value = .failure(error)
            }
            started.signal()
        }
        started.wait()

        switch result.value {
        case .success(let server):
            return server
        case .failure(let error):
            // Falling back to mainnet would send a test's calls to production.
            fatalError("Scripted server failed to start: \(error)")
        case nil:
            fatalError("Scripted server start returned no result")
        }
    }
}

/// Carries the start result from the detached task to the waiting thread; the semaphore orders
/// the write before the read.
nonisolated private final class ResultBox: @unchecked Sendable {
    var value: Result<ScriptedServer, any Error>?
}

// MARK: - Session marker -

/// The accounts a scripted run signed in with, kept in a device-only keychain item so the next
/// normal launch can remove them.
///
/// A scripted run signs in with a throwaway key, and the app stores that account like any other.
/// Without the marker, a developer who runs the UI test and then the app on the same simulator
/// would open the scripted account against production.
nonisolated struct ScriptedSessionMarker: Codable, Equatable {

    /// The scenario's user id, which the server returns from Login.
    var userID: UUID

    /// Base58 owner keys the run logged in with.
    var owners: [String]

    /// What is left of the stored accounts after removing the scripted ones. An account stays
    /// unless its user id is the scenario's or its owner key is one the run logged in with.
    func scrub(
        current: UserAccount?,
        historical: [String: AccountDescription]?
    ) -> (current: UserAccount?, historical: [String: AccountDescription]?) {
        let ownerSet = Set(owners)
        let keepCurrent = current.flatMap { account in
            account.userID == userID || ownerSet.contains(account.keyAccount.ownerPublicKey.base58) ? nil : account
        }
        let keepHistorical = historical?.filter { key, description in
            !ownerSet.contains(key)
                && !ownerSet.contains(description.account.ownerPublicKey.base58)
                && description.userID != userID
        }
        return (keepCurrent, keepHistorical)
    }
}

enum ScriptedSession {

    /// The keychain item holding the ``ScriptedSessionMarker``. A literal rather than a
    /// `SecureKey` case, so Release builds carry no trace of it.
    nonisolated static let markerKey = "com.flipcash.debug.scriptedSession"

    nonisolated private static let lock = NSLock()

    /// Writes the marker before a scripted run sends anything, keeping owners from an earlier
    /// run that was never cleaned up.
    nonisolated static func begin(userID: Data) {
        guard userID.count == 16 else {
            fatalError("Scripted user id must be 16 bytes")
        }
        let uuid = userID.withUnsafeBytes { UUID(uuid: $0.load(as: uuid_t.self)) }
        lock.withLock {
            var marker = readMarker() ?? ScriptedSessionMarker(userID: uuid, owners: [])
            marker.userID = uuid
            writeMarker(marker)
        }
    }

    /// Adds the owner key of a Login request to the marker, before the server answers it.
    nonisolated static func recordOwner(_ publicKey: Data) {
        guard let key = try? PublicKey(publicKey) else {
            fatalError("Scripted Login carried no owner key")
        }
        lock.withLock {
            guard var marker = readMarker() else {
                fatalError("Scripted Login with no session marker")
            }
            if !marker.owners.contains(key.base58) {
                marker.owners.append(key.base58)
                writeMarker(marker)
            }
        }
    }

    /// Removes the accounts an earlier scripted run stored, then the marker. Does nothing when
    /// there is no marker.
    static func removeLeftovers() {
        guard let marker = readMarker() else { return }
        AccountManager.removeScriptedAccounts(marker)
        _ = Keychain.delete(markerKey)
        logger.info("Removed scripted session", metadata: ["owners": "\(marker.owners.count)"])
    }

    nonisolated private static func readMarker() -> ScriptedSessionMarker? {
        guard let data = Keychain.data(for: markerKey) else { return nil }
        guard let marker = try? JSONDecoder().decode(ScriptedSessionMarker.self, from: data) else {
            fatalError("Scripted session marker does not decode")
        }
        return marker
    }

    nonisolated private static func writeMarker(_ marker: ScriptedSessionMarker) {
        guard
            let data = try? JSONEncoder().encode(marker),
            Keychain.set(data, for: markerKey)
        else {
            fatalError("Scripted session marker could not be written")
        }
    }
}
#endif
