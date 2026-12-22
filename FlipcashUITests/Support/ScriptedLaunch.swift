#if DEBUG
import XCTest

extension BaseUITestCase {
    /// Opens the app's keyless login trigger only in an armed process.
    static var loginTriggerURL: URL { URL(string: "flipcash://e2e-scripted-login")! }

    /// Fails before login unless the foreground app launched with both flags for this scenario.
    func requireScriptedLaunch(_ scenario: String) throws {
        let arguments = app.launchArguments
        guard arguments.contains("--ui-testing"),
              let flag = arguments.firstIndex(of: "--e2e-scenario"),
              arguments.indices.contains(flag + 1),
              arguments[flag + 1] == scenario,
              app.state == .runningForeground else {
            throw NotArmed(scenario: scenario)
        }
    }
}

private struct NotArmed: Error, CustomStringConvertible {
    let scenario: String
    var description: String { "The app was not launched armed for the \(scenario) scenario" }
}
#endif
