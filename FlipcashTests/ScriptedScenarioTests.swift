//
//  ScriptedScenarioTests.swift
//  FlipcashTests
//

#if DEBUG
import Foundation
import Testing
import GRPCCore
import FlipcashCore
import FlipcashAPI
@testable import Flipcash

/// The scripted UI-test server: launch arguments, the bundled scenario, the responder's script,
/// and the marker that lets a plain launch remove the scripted account.
@MainActor
@Suite("Scripted scenario")
struct ScriptedScenarioTests {

    @MainActor
    @Suite("Scripted launch arguments")
    struct ScriptedLaunchParseTests {

        @Test("No --e2e-scenario is a normal launch, with or without --ui-testing")
        func noScenario_isOff() throws {
            #expect(try ScriptedMode.parse(arguments: ["app"]) == .off)
            #expect(try ScriptedMode.parse(arguments: ["app", "--ui-testing"]) == .off)
        }

        @Test("Both flags name the scenario")
        func bothFlags_nameScenario() throws {
            let launch = try ScriptedMode.parse(arguments: ["app", "--ui-testing", "--e2e-scenario", "chat-send-retry"])
            #expect(launch == .scenario(id: "chat-send-retry", recording: false))
        }

        @Test("A :record value measures the scenario")
        func recordSuffix_setsRecording() throws {
            let launch = try ScriptedMode.parse(arguments: ["app", "--ui-testing", "--e2e-scenario", "chat-send-retry:record"])
            #expect(launch == .scenario(id: "chat-send-retry", recording: true))
        }

        @Test("--e2e-scenario without --ui-testing is refused")
        func missingUITestingFlag_throws() {
            #expect(throws: ScriptedLaunchError.missingUITestingFlag) {
                try ScriptedMode.parse(arguments: ["app", "--e2e-scenario", "chat-send-retry"])
            }
        }

        @Test("--e2e-scenario with no value is refused", arguments: [
            ["app", "--ui-testing", "--e2e-scenario"],
            ["app", "--ui-testing", "--e2e-scenario", ""],
            ["app", "--e2e-scenario", "--ui-testing"],
        ])
        func missingValue_throws(arguments: [String]) {
            #expect(throws: ScriptedLaunchError.missingScenarioID) {
                try ScriptedMode.parse(arguments: arguments)
            }
        }

        @Test("An id outside [a-z0-9-] is refused", arguments: ["Chat", "../chat-send-retry", "chat send", ":record"])
        func badID_throws(id: String) {
            #expect(throws: ScriptedLaunchError.unknownScenario(id)) {
                try ScriptedMode.parse(arguments: ["app", "--ui-testing", "--e2e-scenario", id])
            }
        }
    }

    @MainActor
    @Suite("Bundled scenario")
    struct ScriptedBundleTests {

        @Test("The bundled chat-send-retry scenario and allowlist load")
        func bundledScenario_loads() throws {
            let (scenario, allowlist) = try ScriptedMode.load(id: "chat-send-retry", from: .main)
            #expect(scenario.id == "chat-send-retry")
            #expect(scenario.balance.usdfQuarks == 25_000_000)
            #expect(scenario.chat.title == "Scripted Group")
            #expect(allowlist.scenario == "chat-send-retry")
        }

        @Test("An id with no bundled file is unknown")
        func unknownID_throws() {
            #expect(throws: ScriptedLaunchError.unknownScenario("no-such-scenario")) {
                try ScriptedMode.load(id: "no-such-scenario", from: .main)
            }
        }

        @Test("A scenario file that does not decode is malformed")
        func malformedFile_throws() throws {
            let directory = URL.temporaryDirectory.appending(path: UUID().uuidString)
            try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
            defer { try? FileManager.default.removeItem(at: directory) }
            try Data("{\"schema\": 1,".utf8).write(to: directory.appending(path: "broken.json"))
            try Data("{\"scenario\": \"broken\", \"unimplemented\": []}".utf8).write(to: directory.appending(path: "broken.allow.json"))
            let bundle = try #require(Bundle(url: directory))

            #expect {
                try ScriptedMode.load(id: "broken", from: bundle)
            } throws: { error in
                guard case ScriptedLaunchError.malformedScenario = error else { return false }
                return true
            }
        }
    }

    @MainActor
    @Suite("Scenario validation")
    struct ScriptedScenarioValidationTests {

        @Test("A scenario breaking a schema rule is refused", arguments: [
            ("schema", #""schema":1"#, #""schema":2"#),
            ("id", #""id":"chat-send-retry""#, #""id":"other""#),
            ("private", #""isPrivate":false"#, #""isPrivate":true"#),
            ("rules", #""rules":[]"#, #""rules":["speaker"]"#),
            ("hold", #""hold":["#, #""hold":["flipcash.chat.v1.Chat/GetChat","#),
        ])
        func brokenRule_throws(rule: String, original: String, replacement: String) throws {
            let json = try ScriptedFixtures.scenarioJSON().replacingOccurrences(of: original, with: replacement)
            #expect(json != (try ScriptedFixtures.scenarioJSON()), "fixture edit for \(rule) did not apply")
            #expect(throws: ScriptedScenarioError.self) {
                try ScriptedScenario(json: Data(json.utf8), id: "chat-send-retry")
            }
        }

        @Test("An allowlist that names a scripted method is refused")
        func allowlistOverlap_throws() throws {
            let scenario = try ScriptedFixtures.scenario()
            let json = #"{"scenario":"chat-send-retry","unimplemented":["flipcash.chat.v1.Chat/GetChat"]}"#
            #expect(throws: ScriptedScenarioError.self) {
                try ScriptedAllowlist(json: Data(json.utf8), scenario: scenario)
            }
        }
    }

    @MainActor
    @Suite("Scripted responder")
    struct ScriptedResponderTests {

        private let sendMessage = "flipcash.messaging.v1.Messaging/SendMessage"

        @Test("SendMessage fails UNAVAILABLE, then echoes the retry, then a third call is a violation")
        func sendMessage_followsScript() throws {
            let responder = try ScriptedFixtures.responder()
            let chatID = try ScriptedFixtures.scenario().chat.id.data
            let request = try Flipcash_Messaging_V1_SendMessageRequest.with {
                $0.chatID = .with { $0.value = chatID }
                $0.content = [.with { $0.text = .with { $0.text = "Scripted hello" } }]
                $0.clientMessageID = .with { $0.value = Data(repeating: 7, count: 16) }
            }.serializedBytes() as [UInt8]

            #expect(responder.respond(method: sendMessage, request: request) == .failure(.unavailable))

            let second = responder.respond(method: sendMessage, request: request)
            #expect(second.outcome == "ok")
            guard case .response(let bytes) = second else {
                Issue.record("second call did not answer: \(second)")
                return
            }
            let response = try Flipcash_Messaging_V1_SendMessageResponse(serializedBytes: bytes)
            #expect(response.result == .ok)
            #expect(response.message.content.first?.text.text == "Scripted hello")
            #expect(response.message.clientMessageID.value == Data(repeating: 7, count: 16))

            #expect(responder.respond(method: sendMessage, request: request).outcome == "violation")
        }

        @Test("SubmitIntent accepts an open-accounts intent")
        func submitIntent_openAccounts_ok() throws {
            let request = try Ocp_Transaction_V1_SubmitIntentRequest.with {
                $0.submitActions = .with { $0.metadata = .with { $0.openAccounts = .init() } }
            }.serializedBytes() as [UInt8]

            let reply = try ScriptedFixtures.responder().respond(method: "ocp.transaction.v1.Transaction/SubmitIntent", request: request)

            guard case .response(let bytes) = reply else {
                Issue.record("open-accounts was not answered: \(reply)")
                return
            }
            #expect(try Ocp_Transaction_V1_SubmitIntentResponse(serializedBytes: bytes).success.code == .ok)
        }

        @Test("SubmitIntent refuses any payment intent")
        func submitIntent_payment_isViolation() throws {
            let request = try Ocp_Transaction_V1_SubmitIntentRequest.with {
                $0.submitActions = .with { $0.metadata = .with { $0.sendPublicPayment = .init() } }
            }.serializedBytes() as [UInt8]

            let reply = try ScriptedFixtures.responder().respond(method: "ocp.transaction.v1.Transaction/SubmitIntent", request: request)

            #expect(reply.outcome == "violation")
        }

        @Test("A method neither scripted nor allowlisted is a violation")
        func unlisted_isViolation() throws {
            let responder = try ScriptedFixtures.responder()
            #expect(!responder.isRegistered("flipcash.chat.v1.Chat/StartChat"))
            #expect(responder.respond(method: "flipcash.chat.v1.Chat/StartChat", request: []).outcome == "violation")
        }

        @Test("A record run answers an unlisted method UNIMPLEMENTED and logs it unscripted")
        func unlisted_whileRecording_isUnscripted() throws {
            let responder = try ScriptedFixtures.responder(recording: true)
            #expect(responder.respond(method: "flipcash.chat.v1.Chat/StartChat", request: []) == .unscripted)
        }

        @Test("An allowlisted method answers UNIMPLEMENTED")
        func allowlisted_isUnimplemented() throws {
            let allowlist = try ScriptedAllowlist(
                json: Data(#"{"scenario":"chat-send-retry","unimplemented":["flipcash.push.v1.Push/AddToken"]}"#.utf8),
                scenario: ScriptedFixtures.scenario()
            )
            let responder = try ScriptedResponder(scenario: ScriptedFixtures.scenario(), allowlist: allowlist, isRecording: false)

            #expect(responder.isRegistered("flipcash.push.v1.Push/AddToken"))
            #expect(responder.respond(method: "flipcash.push.v1.Push/AddToken", request: []) == .unimplemented)
        }

        @Test("The event and live-mint streams are held open")
        func streams_areHeld() throws {
            let responder = try ScriptedFixtures.responder()
            #expect(responder.respond(method: "flipcash.event.v1.EventStreaming/StreamEvents", request: []) == .hold)
            #expect(responder.respond(method: "ocp.currency.v1.Currency/StreamLiveMintData", request: []) == .hold)
        }

        @Test("Every balance poll returns 25000000 USDF quarks")
        func balance_isStatic() throws {
            let responder = try ScriptedFixtures.responder()
            for _ in 0..<3 {
                let reply = responder.respond(method: "ocp.account.v1.Account/GetTokenAccountInfos", request: [])
                guard case .response(let bytes) = reply else {
                    Issue.record("balance was not answered: \(reply)")
                    return
                }
                let response = try Ocp_Account_V1_GetTokenAccountInfosResponse(serializedBytes: bytes)
                #expect(response.tokenAccountInfos[PublicKey.usdf.base58]?.balance == 25_000_000)
            }
        }

        @Test("The inbox holds the scripted group and the archive is empty")
        func groupFeed_byFolder() throws {
            let responder = try ScriptedFixtures.responder()
            func chats(_ folder: Flipcash_Chat_V1_ChatFolder) throws -> [Flipcash_Chat_V1_Metadata] {
                let request = try Flipcash_Chat_V1_GetGroupChatFeedRequest.with { $0.folder = folder }.serializedBytes() as [UInt8]
                guard case .response(let bytes) = responder.respond(method: "flipcash.chat.v1.Chat/GetGroupChatFeed", request: request) else {
                    return []
                }
                return try Flipcash_Chat_V1_GetGroupChatFeedResponse(serializedBytes: bytes).chats
            }

            let inbox = try chats(.inbox)
            #expect(inbox.map(\.title) == ["Scripted Group"])
            #expect(inbox.first?.isPrivate == false)
            #expect(inbox.first?.type == .group)
            #expect(try chats(.archived).isEmpty)
        }

        @Test("GetMessages returns the peer's welcome message")
        func messages_returnWelcome() throws {
            let scenario = try ScriptedFixtures.scenario()
            let request = try Flipcash_Messaging_V1_GetMessagesRequest.with {
                $0.chatID = .with { $0.value = scenario.chat.id.data }
                $0.options = .with { $0.order = .desc }
            }.serializedBytes() as [UInt8]

            let reply = try ScriptedFixtures.responder().respond(method: "flipcash.messaging.v1.Messaging/GetMessages", request: request)

            guard case .response(let bytes) = reply else {
                Issue.record("messages were not answered: \(reply)")
                return
            }
            let messages = try Flipcash_Messaging_V1_GetMessagesResponse(serializedBytes: bytes).messages.messages
            #expect(messages.map { $0.content.first?.text.text } == ["Welcome"])
            #expect(messages.first?.senderID.value == scenario.chat.members[1].userId.data)
        }
    }

    @MainActor
    @Suite("Scripted session marker")
    struct ScriptedSessionMarkerTests {

        private func makeAccount() -> KeyAccount {
            let mnemonic = MnemonicPhrase.generate(.words12)
            return KeyAccount(mnemonic: mnemonic, derivedKey: DerivedKey(path: .solana, keyPair: mnemonic.solanaKeyPair()))
        }

        /// Built the way the keychain stores it, since its memberwise init is private to AccountManager.
        private func description(_ account: KeyAccount, userID: UUID) throws -> AccountDescription {
            let json = """
            {
              "account": \(String(decoding: try JSONEncoder().encode(account), as: UTF8.self)),
              "creationDate": 0,
              "lastSeen": 0,
              "userID": "\(userID.uuidString)"
            }
            """
            return try JSONDecoder().decode(AccountDescription.self, from: Data(json.utf8))
        }

        @Test("A scripted account goes and a real account stays")
        func scrub_keepsRealAccount() throws {
            let scriptedUserID = UUID(uuid: (15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15, 15))
            let real = makeAccount()
            let scripted = makeAccount()
            let realUserID = UUID()
            let marker = ScriptedSessionMarker(userID: scriptedUserID, owners: [scripted.ownerPublicKey.base58])
            let historical = [
                real.ownerPublicKey.base58: try description(real, userID: realUserID),
                scripted.ownerPublicKey.base58: try description(scripted, userID: scriptedUserID),
            ]

            let kept = marker.scrub(current: UserAccount(userID: scriptedUserID, keyAccount: scripted), historical: historical)

            #expect(kept.current == nil)
            #expect(kept.historical.map { Set($0.keys) } == [real.ownerPublicKey.base58])
        }

        @Test("A signed-in real account is never cleared")
        func scrub_keepsSignedInRealAccount() {
            let real = makeAccount()
            let current = UserAccount(userID: UUID(), keyAccount: real)
            let marker = ScriptedSessionMarker(userID: UUID(), owners: [makeAccount().ownerPublicKey.base58])

            let kept = marker.scrub(current: current, historical: nil)

            #expect(kept.current == current)
            #expect(kept.historical == nil)
        }

        @Test("An entry with the scenario's user id goes even when its owner was not recorded")
        func scrub_removesByUserID() throws {
            let scriptedUserID = UUID()
            let orphan = makeAccount()
            let marker = ScriptedSessionMarker(userID: scriptedUserID, owners: [])

            let kept = marker.scrub(
                current: UserAccount(userID: scriptedUserID, keyAccount: orphan),
                historical: [orphan.ownerPublicKey.base58: try description(orphan, userID: scriptedUserID)]
            )

            #expect(kept.current == nil)
            #expect(kept.historical?.isEmpty == true)
        }

        /// `AccountManager.removeScriptedAccounts` writes the Keychain only when the scrub changes something.
        @Test("A marker that matches no stored account changes nothing")
        func scrub_matchingNothing_keepsEverything() throws {
            let real = makeAccount()
            let realUserID = UUID()
            let current = UserAccount(userID: realUserID, keyAccount: real)
            let historical = [real.ownerPublicKey.base58: try description(real, userID: realUserID)]
            let marker = ScriptedSessionMarker(userID: UUID(), owners: [makeAccount().ownerPublicKey.base58])

            let kept = marker.scrub(current: current, historical: historical)

            #expect(kept.current == current)
            #expect(kept.historical.map { Set($0.keys) } == Set(historical.keys))
        }
    }
}

enum ScriptedFixtures {

    static func scenarioJSON() throws -> String {
        let url = try #require(Bundle.main.url(forResource: "chat-send-retry", withExtension: "json"))
        return try String(contentsOf: url, encoding: .utf8)
            .replacingOccurrences(of: "\n", with: "")
            .replacingOccurrences(of: ": ", with: ":")
            .replacingOccurrences(of: "  ", with: "")
    }

    static func scenario() throws -> ScriptedScenario {
        try ScriptedScenario(json: Data(scenarioJSON().utf8), id: "chat-send-retry")
    }

    static func responder(recording: Bool = false) throws -> ScriptedResponder {
        let allowlist = try ScriptedAllowlist(
            json: Data(#"{"scenario":"chat-send-retry","unimplemented":[]}"#.utf8),
            scenario: scenario()
        )
        return try ScriptedResponder(scenario: scenario(), allowlist: allowlist, isRecording: recording)
    }
}
#endif
