//
//  ScriptedMode.swift
//  Flipcash
//

#if DEBUG
import Foundation
import FlipcashCore

private let logger = Logger(label: "flipcash.scripted-mode")

/// Runs the app against an in-process ``ScriptedServer`` instead of production, for UI tests.
///
/// A UI test turns it on by launching with `--ui-testing --e2e-scenario <id>`. Both flags are
/// required, so the keychain reset that `--ui-testing` does always comes with it and a scripted
/// run never signs in to a real account. Without the flags nothing here runs.
enum ScriptedMode {

    /// The launch argument naming the scenario to serve.
    static let argument = "--e2e-scenario"

    /// The running server, or nil when the app was not launched in scripted mode.
    nonisolated(unsafe) private(set) static var server: ScriptedServer?

    /// The scenario id from the launch arguments, when both flags are present.
    static var scenarioID: String? {
        let arguments = CommandLine.arguments
        guard
            arguments.contains("--ui-testing"),
            let index = arguments.firstIndex(of: argument),
            arguments.indices.contains(index + 1)
        else {
            return nil
        }
        return arguments[index + 1]
    }

    /// Starts the scripted server when the launch arguments ask for one, waiting until it
    /// listens so ``Container/network`` can read its port.
    ///
    /// Call once, before `Container` is built. It blocks the calling thread for as long as the
    /// server takes to bind, which only a scripted launch pays.
    static func startIfRequested() {
        guard let scenarioID else { return }

        guard let handlers = ScriptedScenario.handlers(for: scenarioID) else {
            fatalError("No scripted scenario named \(scenarioID)")
        }
        ScriptedCallLog.reset()

        let started = DispatchSemaphore(value: 0)
        let result = ResultBox()
        Task.detached {
            do {
                result.value = .success(try await ScriptedServer.start(handlers: handlers))
            } catch {
                result.value = .failure(error)
            }
            started.signal()
        }
        started.wait()

        switch result.value {
        case .success(let server):
            self.server = server
            logger.info("Scripted mode on", metadata: [
                "scenario": "\(scenarioID)",
                "port": "\(server.port)",
            ])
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
