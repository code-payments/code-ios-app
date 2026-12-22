#if DEBUG
import Foundation
import Testing
import FlipcashCore
import FlipcashAPI

/// A second feature registered solely through the public FlipcashCore interface.
private nonisolated struct BalanceProbe: ScriptedFeature {
    let id = "balance-probe"

    func register(_ calls: inout ScriptedCalls) {
        calls.reply("test.Probe/SetBalance") { call in
            call.state.balance = UInt64(call.number)
            return []
        }
        calls.failOnce("test.Probe/Retry") { _ in [] }
        calls.hold("test.Probe/Stream")
    }
}

extension ScriptedScenarioTests {
    @MainActor
    @Suite("Feature registration", .serialized)
    struct RegistrationTests {
        private let json = """
        {
          "schema": 2, "id": "balance-probe", "base": "scripted-base",
          "seeds": {"default": {}},
          "rpc": {
            "test.Probe/SetBalance": {},
            "test.Probe/Retry": {"script": ["unavailable", "ok"]},
            "test.Probe/Stream": {}
          },
          "hold": ["test.Probe/Stream"]
        }
        """

        private func resolve(_ json: String, _ features: [any ScriptedFeature], recording: Bool) throws -> ScriptedResponder {
            let scenario = try ScriptedFixtures.scenario(json: json, id: "balance-probe")
            let allowlist = try ScriptedAllowlist(scenario: scenario, files: [:])
            return try ScriptedResponder(scenario: scenario, allowlist: allowlist, isRecording: recording, features: features)
        }

        @Test("A new feature changes the next balance poll in this session only")
        func feature_updatesBalance() throws {
            let responder = try resolve(json, [BalanceProbe()], recording: false)
            func balance(_ responder: ScriptedResponder) throws -> UInt64? {
                let bytes = try ScriptedFixtures.response(responder, "ocp.account.v1.Account/GetTokenAccountInfos", [])
                let response = try Ocp_Account_V1_GetTokenAccountInfosResponse(serializedBytes: bytes)
                return response.tokenAccountInfos[PublicKey.usdf.base58]?.balance
            }
            #expect(try balance(responder) == 25_000_000)
            #expect(responder.respond(method: "test.Probe/SetBalance", request: []) == .response([]))
            #expect(try balance(responder) == 1)
            #expect(responder.respond(method: "test.Probe/Stream", request: []) == .hold)
            #expect(responder.respond(method: "test.Probe/Retry", request: []) == .failure(.unavailable))
            #expect(responder.respond(method: "test.Probe/Retry", request: []) == .response([]))
            #expect(try balance(resolve(json, [BalanceProbe()], recording: false)) == 25_000_000)
        }

        @Test("A record log starts with the marker and a strict launch clears it")
        func reset_marksOnlyRecordRuns() throws {
            try ScriptedCallLog.reset(recording: true)
            #expect(try String(contentsOf: ScriptedCallLog.fileURL, encoding: .utf8) == "scripted.session/Record unscripted\n")
            try ScriptedCallLog.reset(recording: false)
            #expect(try Data(contentsOf: ScriptedCallLog.fileURL).isEmpty)
        }

        @Test("Invalid registrations fail before any RPC in strict and record mode", arguments: [false, true])
        func mismatches_throw(recording: Bool) throws {
            try ScriptedCallLog.reset(recording: recording)
            defer { try? ScriptedCallLog.reset(recording: false) }
            let probe = BalanceProbe()
            let missingBuilder = json.replacingOccurrences(of: #""rpc": {"#, with: #""rpc": {"test.Probe/Missing": {},"#)
            let extraBuilder = json.replacingOccurrences(of: #""test.Probe/SetBalance": {},"#, with: "")
            let wrongStatus = json.replacingOccurrences(of: "unavailable", with: "aborted")
            let badRetry = json.replacingOccurrences(of: #""unavailable", "ok""#, with: #""ok""#)
            let missingHold = json.replacingOccurrences(of: #"["test.Probe/Stream"]"#, with: "[]")
            for invalid in [missingBuilder, extraBuilder, wrongStatus, badRetry, missingHold] {
                #expect(invalid != json)
                #expect(throws: ScriptedScenarioError.self) { try resolve(invalid, [probe], recording: recording) }
            }
            #expect(throws: ScriptedScenarioError.self) { try resolve(json, [], recording: recording) }
            #expect(throws: ScriptedScenarioError.self) { try resolve(json, [probe, probe], recording: recording) }
            let lines = try String(contentsOf: ScriptedCallLog.fileURL, encoding: .utf8)
            #expect(lines == (recording ? "scripted.session/Record unscripted\n" : ""))
        }
    }
}
#endif
