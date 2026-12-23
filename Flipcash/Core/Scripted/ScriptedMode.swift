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
    /// An argument that starts with `--e2e-scenario` but is not exactly it, such as
    /// `--e2e-scenario=chat-send-retry`.
    case malformedFlag(String)
    /// `--e2e-scenario` more than once.
    case duplicateFlag
    /// No bundled scenario has this id.
    case unknownScenario(String)
    /// The bundled scenario or allowlist does not decode or validate.
    case malformedScenario(String)
}

/// Runs the app against an in-process ``ScriptedServer`` instead of production, for UI tests.
///
/// A UI test turns it on by launching with `--ui-testing --e2e-scenario <id>`, where `<id>` names
/// a scenario JSON bundled into DEBUG builds next to its optional `<id>.allow.json`. Both flags are
/// required, so the keychain reset that `--ui-testing` does always comes with it.
enum ScriptedMode {

    /// The launch argument naming the scenario to serve.
    static let argument = "--e2e-scenario"

    private static let recordSuffix = ":record"

    /// The running server, or nil when the app was not launched in scripted mode.
    nonisolated(unsafe) private(set) static var server: ScriptedServer?

    /// The scenario the running server holds the app to, or nil when nothing is served or the
    /// launch only records.
    nonisolated(unsafe) private(set) static var strictScenarioID: String?

    /// The URL a scripted UI test opens to sign in. It carries no key: the app makes a fresh
    /// throwaway one and signs in with it through the access-key login a login link uses.
    static let loginTriggerURL = URL(string: "flipcash://e2e-scripted-login")!

    /// Whether the scripted server runs and the keychain is in process memory, which the login
    /// trigger needs.
    static var isArmed: Bool {
        server != nil && Keychain.usesProcessMemory
    }

    /// A fresh throwaway mnemonic when `url` is ``loginTriggerURL`` and scripted mode is armed,
    /// and nil otherwise.
    static func loginMnemonic(for url: URL, isArmed: Bool = ScriptedMode.isArmed) -> MnemonicPhrase? {
        guard url == loginTriggerURL, isArmed else {
            return nil
        }
        return .generate(.words12)
    }

    /// Reads the launch arguments. Without `--e2e-scenario` the launch is ``ScriptedLaunch/off``.
    /// Any other spelling of the flag, or the flag twice, is refused rather than ignored.
    static func parse(arguments: [String]) throws(ScriptedLaunchError) -> ScriptedLaunch {
        if let malformed = arguments.first(where: { $0 != argument && $0.hasPrefix(argument) }) {
            throw .malformedFlag(malformed)
        }
        let flagIndices = arguments.indices.filter { arguments[$0] == argument }
        guard let index = flagIndices.first else {
            return .off
        }
        guard flagIndices.count == 1 else {
            throw .duplicateFlag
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

    /// Merges the selected file and its optional allowlist with the bundled base.
    static func load(id: String, from bundle: Bundle) throws(ScriptedLaunchError) -> (ScriptedScenario, ScriptedAllowlist) {
        guard let scenarioURL = bundle.url(forResource: id, withExtension: "json") else {
            throw .unknownScenario(id)
        }
        do {
            let baseID = ScriptedScenario.baseID
            let baseURL = id == baseID ? nil : bundle.url(forResource: baseID, withExtension: "json")
            let scenario = try ScriptedScenario(json: Data(contentsOf: scenarioURL), id: id,
                                                base: baseURL.map { try Data(contentsOf: $0) })
            var files = [String: Data]()
            for name in Set([baseID, id]) {
                if let url = bundle.url(forResource: "\(name).allow", withExtension: "json") {
                    files[name] = try Data(contentsOf: url)
                }
            }
            return (scenario, try ScriptedAllowlist(scenario: scenario, files: files))
        } catch {
            throw .malformedScenario("\(id): \(error)")
        }
    }

    /// Call once, before `Container` is built, so nothing has sent an RPC yet.
    ///
    /// A scripted launch first moves the keychain into process memory, so the throwaway account
    /// it signs in with is never written to the device keychain or synced, and is gone when the
    /// process exits. It shows balances in the scenario's currency, USD unless a withdrawal
    /// names another, without touching the device's stored choice. It then starts the server and waits until it listens, so
    /// ``Container/network`` can read its port. A Withdraw v2 sandbox
    /// with no scenario also moves the keychain, so the account stored on the device never signs in
    /// behind it. A normal launch changes nothing.
    static func prepareLaunch(
        arguments: [String] = CommandLine.arguments,
        bundle: Bundle = .main,
        useProcessMemoryKeychain: () -> Void = Keychain.useProcessMemory
    ) {
        let launch: ScriptedLaunch
        do {
            launch = try parse(arguments: arguments)
        } catch {
            fatalError("Scripted launch refused: \(error)")
        }

        switch launch {
        case .off:
            if WithdrawV2Sandbox.isRequested(in: arguments) {
                useProcessMemoryKeychain()
            }

        case .scenario(let id, let recording):
            useProcessMemoryKeychain()
            let responder: ScriptedResponder
            do {
                try ScriptedCallLog.reset(recording: recording)
                let (scenario, allowlist) = try load(id: id, from: bundle)
                Defaults<CurrencyCode>.shadowForProcess(.balanceCurrency, with: scenario.balanceCurrency)
                responder = try ScriptedResponder(scenario: scenario, allowlist: allowlist, isRecording: recording)
            } catch {
                fatalError("Scripted launch refused: \(error)")
            }
            server = startServer(responder: responder)
            strictScenarioID = recording ? nil : id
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
                result.value = .success(try await ScriptedServer.start(responder: responder))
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

#endif
