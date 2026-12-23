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
/// the process-memory keychain and the login trigger.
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

        @Test("Another spelling of the flag is refused, with or without the exact flag", arguments: [
            ["app", "--ui-testing", "--e2e-scenario=chat-send-retry"],
            ["app", "--ui-testing", "--e2e-scenario="],
            ["app", "--e2e-scenario=chat-send-retry"],
            ["app", "--ui-testing", "--e2e-scenarios", "chat-send-retry"],
            ["app", "--ui-testing", "--e2e-scenario", "chat-send-retry", "--e2e-scenario=other"],
        ])
        func malformedFlag_throws(arguments: [String]) {
            let malformed = arguments.first { $0 != ScriptedMode.argument && $0.hasPrefix(ScriptedMode.argument) }!
            #expect(throws: ScriptedLaunchError.malformedFlag(malformed)) {
                try ScriptedMode.parse(arguments: arguments)
            }
        }

        @Test("The flag twice is refused, even naming the same scenario", arguments: [
            ["app", "--ui-testing", "--e2e-scenario", "chat-send-retry", "--e2e-scenario", "chat-send-retry"],
            ["app", "--ui-testing", "--e2e-scenario", "chat-send-retry", "--e2e-scenario", "other"],
            ["app", "--ui-testing", "--e2e-scenario", "--e2e-scenario"],
        ])
        func duplicateFlag_throws(arguments: [String]) {
            #expect(throws: ScriptedLaunchError.duplicateFlag) {
                try ScriptedMode.parse(arguments: arguments)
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
            #expect(scenario.rpc.count == 14)
            #expect(allowlist.unimplemented.count == 11)
            #expect(try ScriptedFixtures.defaultSeed(scenario)["title"] as? String == "Scripted Group")
            #expect(allowlist.scenario == "chat-send-retry")
        }

        @Test("The base signs in without a feature and serves an empty group feed")
        func base_loadsAlone() throws {
            let (scenario, allowlist) = try ScriptedMode.load(id: "scripted-base", from: .main)
            #expect(scenario.rpc.count == 10)
            #expect(scenario.seed == nil)
            let responder = try ScriptedResponder(scenario: scenario, allowlist: allowlist, isRecording: false, features: [])
            let request = try Flipcash_Chat_V1_GetGroupChatFeedRequest.with { $0.folder = .inbox }.serializedBytes() as [UInt8]
            let bytes = try ScriptedFixtures.response(responder, "flipcash.chat.v1.Chat/GetGroupChatFeed", request)
            let feed = try Flipcash_Chat_V1_GetGroupChatFeedResponse(serializedBytes: bytes)
            #expect(feed.result == .ok)
            #expect(feed.chats.isEmpty)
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
            ("schema", #""schema":2"#, #""schema":1"#),
            ("id", #""id":"chat-send-retry""#, #""id":"other""#),
            ("private", #""isPrivate":false"#, #""isPrivate":true"#),
            ("rules", #""rules":[]"#, #""rules":["speaker"]"#),
            ("hold", #""rpc":{"#, #""hold":["flipcash.chat.v1.Chat/GetChat"],"rpc":{"#),
            ("steps", #""schema":2"#, #""schema":2,"steps":[]"#),
            ("platform scripts", #""schema":2"#, #""schema":2,"platforms":{"ios":{"scripts":{}}}"#),
            ("duplicate platform", #""schema":2"#, #""schema":2,"platforms":{"android":{"rpc":{"flipcash.chat.v1.Chat/GetChat":{}}}}"#),
            ("old reply name", #""optional":true"#, #""optional":true,"reply":"unchanged""#),
            ("unknown seed key", #""rules":[]"#, #""rules":[],"extra":true"#),
            ("missing seed", #""default":"#, #""other":"#),
        ])
        func brokenRule_throws(rule: String, original: String, replacement: String) throws {
            let json = try ScriptedFixtures.scenarioJSON().replacingOccurrences(of: original, with: replacement)
            #expect(json != (try ScriptedFixtures.scenarioJSON()), "fixture edit for \(rule) did not apply")
            #expect(throws: ScriptedScenarioError.self) {
                try ScriptedFixtures.responder(json: json)
            }
        }

        @Test("A feature needs its sibling base")
        func missingBase_throws() throws {
            let json = try ScriptedFixtures.scenarioJSON()
            #expect(throws: ScriptedScenarioError.self) {
                try ScriptedScenario(json: Data(json.utf8), id: "chat-send-retry")
            }
        }

        @Test("Only request-pay takes GetLimits out of the base allowlist")
        func paymentLimits() throws {
            let method = "ocp.transaction.v1.Transaction/GetLimits"
            let (payment, allowed) = try ScriptedMode.load(id: "request-pay", from: .main)
            #expect(payment.rpc.keys.contains(method))
            #expect(!allowed.unimplemented.contains(method))
            for id in ["scripted-base", "chat-send-retry"] {
                let (scenario, list) = try ScriptedMode.load(id: id, from: .main)
                #expect(!scenario.rpc.keys.contains(method))
                #expect(list.unimplemented.contains(method))
            }
            let overlap = #"{"scenario":"request-pay","unimplemented":["ocp.transaction.v1.Transaction/GetLimits"]}"#
            #expect(throws: ScriptedScenarioError.self) {
                try ScriptedAllowlist(json: Data(overlap.utf8), scenario: payment)
            }
            let wrongMethod = #"{"scenario":"scripted-base","unimplemented":["flipcash.chat.v1.Chat/GetChat"]}"#
            #expect(throws: ScriptedScenarioError.self) {
                try ScriptedAllowlist(scenario: payment, files: ["scripted-base": Data(wrongMethod.utf8)])
            }
        }

        @Test("Only the withdrawal scenarios take GetUserFlags out of the base allowlist, by exact id")
        func withdrawalUserFlags() throws {
            let method = "flipcash.account.v1.Account/GetUserFlags"
            for id in ["withdraw-dollars", "withdraw-flat-fee-changed", "withdraw-flat-fee-unavailable"] {
                let (scenario, list) = try ScriptedMode.load(id: id, from: .main)
                #expect(scenario.rpc.keys.contains(method))
                #expect(!list.unimplemented.contains(method))
            }
            for id in ["scripted-base", "chat-send-retry", "request-pay"] {
                #expect(try ScriptedMode.load(id: id, from: .main).1.unimplemented.contains(method))
            }
            let unlisted = try ScriptedFixtures.scenarioJSON("withdraw-dollars")
                .replacing("\"id\":\"withdraw-dollars\"", with: "\"id\":\"withdraw-dollars-2\"")
            let scenario = try ScriptedFixtures.scenario(json: unlisted, id: "withdraw-dollars-2")
            let base = #"{"scenario":"scripted-base","unimplemented":["flipcash.account.v1.Account/GetUserFlags"]}"#
            #expect(throws: ScriptedScenarioError.self) {
                try ScriptedAllowlist(scenario: scenario, files: ["scripted-base": Data(base.utf8)])
            }
        }

        @Test("A base allowlist cannot mask a feature's scripted method")
        func baseOverlap_throws() throws {
            let scenario = try ScriptedFixtures.scenario()
            let json = #"{"scenario":"scripted-base","unimplemented":["flipcash.chat.v1.Chat/GetChat"]}"#
            #expect(throws: ScriptedScenarioError.self) {
                try ScriptedAllowlist(scenario: scenario, files: ["scripted-base": Data(json.utf8)])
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
            let chatID = ScriptedFixtures.chatID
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

        private func sendRequest(clientID: Data, chatID: Data? = nil) throws -> [UInt8] {
            let chatID = chatID ?? ScriptedFixtures.chatID
            return try Flipcash_Messaging_V1_SendMessageRequest.with {
                $0.chatID = .with { $0.value = chatID }
                $0.content = [.with { $0.text = .with { $0.text = "Scripted hello" } }]
                $0.clientMessageID = .with { $0.value = clientID }
            }.serializedBytes()
        }

        @Test("The failed send leaves history alone and the successful retry advances every view once")
        func sendMessage_updatesHistory() throws {
            let responder = try ScriptedFixtures.responder()
            let send = try sendRequest(clientID: Data(repeating: 1, count: 16))
            let id = Flipcash_Common_V1_ChatId.with { $0.value = ScriptedFixtures.chatID }
            let get = try Flipcash_Chat_V1_GetChatRequest.with { $0.chatID = id }.serializedBytes() as [UInt8]
            let feed = try Flipcash_Chat_V1_GetGroupChatFeedRequest.with { $0.folder = .inbox }.serializedBytes() as [UInt8]
            let messages = try Flipcash_Messaging_V1_GetMessagesRequest.with { $0.chatID = id }.serializedBytes() as [UInt8]
            let delta = try Flipcash_Messaging_V1_GetDeltaRequest.with {
                $0.chatID = id
                $0.afterSequence = 1
            }.serializedBytes() as [UInt8]

            func checkHistory(_ sequence: UInt64, last: String) throws {
                let chat = try Flipcash_Chat_V1_GetChatResponse(serializedBytes:
                    ScriptedFixtures.response(responder, "flipcash.chat.v1.Chat/GetChat", get)).metadata
                let inbox = try Flipcash_Chat_V1_GetGroupChatFeedResponse(serializedBytes:
                    ScriptedFixtures.response(responder, "flipcash.chat.v1.Chat/GetGroupChatFeed", feed))
                let history = try Flipcash_Messaging_V1_GetMessagesResponse(serializedBytes:
                    ScriptedFixtures.response(responder, "flipcash.messaging.v1.Messaging/GetMessages", messages))
                let changes = try Flipcash_Messaging_V1_GetDeltaResponse(serializedBytes:
                    ScriptedFixtures.response(responder, "flipcash.messaging.v1.Messaging/GetDelta", delta))
                #expect(inbox.chats.first == chat)
                #expect(chat.latestEventSequence == sequence)
                #expect(chat.lastMessage.content.first?.text.text == last)
                #expect(chat.lastMessage.eventSequence == sequence)
                #expect(history.messages.messages.count == Int(sequence))
                #expect(history.messages.messages.first == chat.lastMessage)
                #expect(changes.latestSequence == sequence)
                #expect(changes.checkpointSequence == sequence)
                #expect(changes.hasMessages == (sequence > 1))
                #expect(changes.messages.messages == (sequence > 1 ? [chat.lastMessage] : []))
            }

            #expect(responder.respond(method: sendMessage, request: send) == .failure(.unavailable))
            try checkHistory(1, last: "Welcome")
            let sent = try Flipcash_Messaging_V1_SendMessageResponse(serializedBytes:
                ScriptedFixtures.response(responder, sendMessage, send))
            #expect(sent.message.eventSequence == 2)
            try checkHistory(2, last: "Scripted hello")
            try checkHistory(2, last: "Scripted hello")
        }

        @Test("SendMessage checks for content before failing and rejects a changed retry")
        func sendMessage_validatesContent() throws {
            let responder = try ScriptedFixtures.responder()
            let bytes = try sendRequest(clientID: Data(repeating: 7, count: 16))
            var request = try Flipcash_Messaging_V1_SendMessageRequest(serializedBytes: bytes)
            request.content = []
            let empty = try request.serializedBytes() as [UInt8]
            #expect(responder.respond(method: sendMessage, request: empty).outcome == "violation")
            #expect(responder.respond(method: sendMessage, request: bytes) == .failure(.unavailable))
            request.content = [.with { $0.text = .with { $0.text = "Different" } }]
            let changed = try request.serializedBytes() as [UInt8]
            #expect(responder.respond(method: sendMessage, request: changed).outcome == "violation")
        }

        @Test("GetProfile reads the peer seeded by the chat feature")
        func profile_readsSeed() throws {
            let responder = try ScriptedFixtures.responder()
            let request = try Flipcash_Profile_V1_GetProfileRequest.with {
                $0.userID = .with { $0.value = ScriptedFixtures.peerID }
            }.serializedBytes() as [UInt8]
            let bytes = try ScriptedFixtures.response(responder, "flipcash.profile.v1.Profile/GetProfile", request)
            let profile = try Flipcash_Profile_V1_GetProfileResponse(serializedBytes: bytes)
            #expect(profile.userProfile.displayName == "Scripted Peer")
        }

        @Test("A retry with a different client message id than the failed send is a violation")
        func sendMessage_retryWithNewClientID_isViolation() throws {
            let responder = try ScriptedFixtures.responder()

            let first = responder.respond(method: sendMessage, request: try sendRequest(clientID: Data(repeating: 7, count: 16)))
            let retry = responder.respond(method: sendMessage, request: try sendRequest(clientID: Data(repeating: 8, count: 16)))

            #expect(first == .failure(.unavailable))
            guard case .violation = retry else {
                Issue.record("a retry with a new client message id was answered: \(retry)")
                return
            }
        }

        @Test("A SendMessage with no client message id is a violation, before the script fails it")
        func sendMessage_withoutClientID_isViolation() throws {
            let responder = try ScriptedFixtures.responder()

            let reply = responder.respond(method: sendMessage, request: try sendRequest(clientID: Data()))

            guard case .violation = reply else {
                Issue.record("a SendMessage without a client message id was answered: \(reply)")
                return
            }
        }

        @Test("A SendMessage to another chat is a violation, before the script fails it")
        func sendMessage_otherChat_isViolation() throws {
            let responder = try ScriptedFixtures.responder()

            let reply = responder.respond(
                method: sendMessage,
                request: try sendRequest(clientID: Data(repeating: 7, count: 16), chatID: Data(repeating: 1, count: 16))
            )

            guard case .violation = reply else {
                Issue.record("a SendMessage to another chat was answered: \(reply)")
                return
            }
        }

        @Test("Concurrent sends agree on one client message id: exactly one call is answered by the script")
        func sendMessage_concurrentClientIDs_oneWins() async throws {
            let responder = try ScriptedFixtures.responder()
            let requests = try (1...8).map { try sendRequest(clientID: Data(repeating: UInt8($0), count: 16)) }

            let replies = await withTaskGroup(of: ScriptedReply.self) { group in
                for request in requests {
                    group.addTask { responder.respond(method: "flipcash.messaging.v1.Messaging/SendMessage", request: request) }
                }
                var replies: [ScriptedReply] = []
                for await reply in group {
                    replies.append(reply)
                }
                return replies
            }

            #expect(replies.filter { $0 == .failure(.unavailable) }.count == 1)
            #expect(replies.filter { $0.outcome == "violation" }.count == 7)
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

        @Test("SubmitIntent refuses a payment intent with PERMISSION_DENIED and logs a violation")
        func submitIntent_payment_isRefused() throws {
            let request = try Ocp_Transaction_V1_SubmitIntentRequest.with {
                $0.submitActions = .with { $0.metadata = .with { $0.sendPublicPayment = .init() } }
            }.serializedBytes() as [UInt8]

            let reply = try ScriptedFixtures.responder().respond(method: "ocp.transaction.v1.Transaction/SubmitIntent", request: request)

            guard case .refused = reply else {
                Issue.record("a payment intent was not refused: \(reply)")
                return
            }
            #expect(reply.outcome == "violation")
        }

        @Test("A payment intent after the scripted open-accounts call is still refused, not a crash")
        func submitIntent_paymentAfterScript_isRefused() throws {
            let responder = try ScriptedFixtures.responder()
            let method = "ocp.transaction.v1.Transaction/SubmitIntent"
            let open = try Ocp_Transaction_V1_SubmitIntentRequest.with {
                $0.submitActions = .with { $0.metadata = .with { $0.openAccounts = .init() } }
            }.serializedBytes() as [UInt8]
            let payment = try Ocp_Transaction_V1_SubmitIntentRequest.with {
                $0.submitActions = .with { $0.metadata = .with { $0.sendPublicPayment = .init() } }
            }.serializedBytes() as [UInt8]

            #expect(responder.respond(method: method, request: open).outcome == "ok")
            let reply = responder.respond(method: method, request: payment)

            guard case .refused = reply else {
                Issue.record("a payment intent after open-accounts was not refused: \(reply)")
                return
            }
        }

        @Test("A second open-accounts intent is past the script")
        func submitIntent_secondOpenAccounts_isViolation() throws {
            let responder = try ScriptedFixtures.responder()
            let method = "ocp.transaction.v1.Transaction/SubmitIntent"
            let open = try Ocp_Transaction_V1_SubmitIntentRequest.with {
                $0.submitActions = .with { $0.metadata = .with { $0.openAccounts = .init() } }
            }.serializedBytes() as [UInt8]

            #expect(responder.respond(method: method, request: open).outcome == "ok")
            guard case .violation = responder.respond(method: method, request: open) else {
                Issue.record("a second open-accounts intent was answered")
                return
            }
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
            let request = try Flipcash_Messaging_V1_GetMessagesRequest.with {
                $0.chatID = .with { $0.value = ScriptedFixtures.chatID }
                $0.options = .with { $0.order = .desc }
            }.serializedBytes() as [UInt8]

            let reply = try ScriptedFixtures.responder().respond(method: "flipcash.messaging.v1.Messaging/GetMessages", request: request)

            guard case .response(let bytes) = reply else {
                Issue.record("messages were not answered: \(reply)")
                return
            }
            let messages = try Flipcash_Messaging_V1_GetMessagesResponse(serializedBytes: bytes).messages.messages
            #expect(messages.map { $0.content.first?.text.text } == ["Welcome"])
            #expect(messages.first?.senderID.value == ScriptedFixtures.peerID)
        }
    }

    /// The scripted account lives only in process memory. These tests use their own
    /// ``Keychain/MemoryStore`` instances and never switch the shared keychain over, so the other
    /// tests in this host keep the device keychain.
    @MainActor
    @Suite("Scripted keychain")
    struct ScriptedKeychainTests {

        @Test("The memory store reads back what it stored, and a delete removes it")
        func memoryStore_roundTrips() {
            let store = Keychain.MemoryStore()

            #expect(store.set(Data([1, 2, 3]), for: "key"))
            guard case .found(let data) = store.read("key") else {
                Issue.record("stored item was not found")
                return
            }
            #expect(data == Data([1, 2, 3]))

            #expect(store.set(Data([4]), for: "key"))
            guard case .found(let replaced) = store.read("key") else {
                Issue.record("replaced item was not found")
                return
            }
            #expect(replaced == Data([4]))

            #expect(store.delete("key"))
            guard case .notFound = store.read("key") else {
                Issue.record("deleted item was still found")
                return
            }
            #expect(!store.delete("key"))
        }

        @Test("A new memory store holds nothing another one stored")
        func memoryStore_startsEmpty() {
            let first = Keychain.MemoryStore()
            first.set(Data([1]), for: "com.flipcash.currentUserAccount")

            guard case .notFound = Keychain.MemoryStore().read("com.flipcash.currentUserAccount") else {
                Issue.record("a new store saw another store's item")
                return
            }
        }

        @Test("The unit-test host is not armed: the keychain is the device's and no server runs")
        func unitTestHost_isNotArmed() {
            #expect(!Keychain.usesProcessMemory)
            #expect(ScriptedMode.server == nil)
            #expect(!ScriptedMode.isArmed)
        }
    }

    @MainActor
    @Suite("Scripted login trigger")
    struct ScriptedLoginTriggerTests {

        @Test("The trigger carries no key")
        func trigger_carriesNoKey() {
            let url = ScriptedMode.loginTriggerURL
            #expect(url.fragment == nil)
            #expect(url.query == nil)
            #expect(url.absoluteString == "flipcash://e2e-scripted-login")
        }

        @Test("An armed launch makes a new throwaway key on each trigger")
        func armed_makesFreshKey() throws {
            let first = try #require(ScriptedMode.loginMnemonic(for: ScriptedMode.loginTriggerURL, isArmed: true))
            let second = try #require(ScriptedMode.loginMnemonic(for: ScriptedMode.loginTriggerURL, isArmed: true))

            #expect(first.words.count == 12)
            #expect(first != second)
        }

        @Test("A launch that is not armed makes no key")
        func notArmed_makesNoKey() {
            #expect(ScriptedMode.loginMnemonic(for: ScriptedMode.loginTriggerURL, isArmed: false) == nil)
            #expect(ScriptedMode.loginMnemonic(for: ScriptedMode.loginTriggerURL) == nil)
        }

        @Test("Only the exact trigger makes a key", arguments: [
            "flipcash://e2e-scripted-login/",
            "flipcash://e2e-scripted-login#e=1",
            "flipcash://login",
            "https://app.flipcash.com/e2e-scripted-login",
        ])
        func otherURL_makesNoKey(urlString: String) {
            #expect(ScriptedMode.loginMnemonic(for: URL(string: urlString)!, isArmed: true) == nil)
        }

        @Test("The deep-link handler names no action for the trigger outside scripted mode")
        func deepLink_notArmed_namesNoAction() {
            let controller = DeepLinkController(sessionAuthenticator: SessionAuthenticator(container: Container()))
            #expect(controller.handle(open: ScriptedMode.loginTriggerURL) == nil)
        }
    }

    /// A scripted run shares the install's UserDefaults with plain launches. A `wasLoggedIn` it
    /// left behind would make the next plain launch sign in to whichever real account the device
    /// keychain holds, and its test reset removed the device's currency choices.
    @MainActor
    @Suite("Scripted launch leaves the device's defaults")
    struct ScriptedDefaultsIsolationTests {

        private static let wasLoggedInKey = DefaultsKey.wasLoggedIn.rawValue
        private static let currencyKeys: [DefaultsKey] = [.balanceCurrency, .recentCurrencies, .localCurrencyAdded]

        /// Sets the stored values of `keys`, runs `body`, then puts back what was there before.
        private func withStored(_ values: [String: Data?], _ body: () throws -> Void) rethrows {
            let defaults = UserDefaults.standard
            let prior = values.keys.map { ($0, defaults.object(forKey: $0)) }
            defer {
                for (key, value) in prior {
                    defaults.set(value, forKey: key)
                }
            }
            for (key, value) in values {
                defaults.set(value, forKey: key)
            }
            try body()
        }

        private func encoded<T: Encodable>(_ value: T) -> Data {
            try! JSONEncoder().encode(value)
        }

        private func makeAuthenticator(recordsLoginState: Bool) -> SessionAuthenticator {
            let authenticator = SessionAuthenticator(container: .mock)
            authenticator.systemTraces = SystemTraces(removeDeliveredNotifications: {}, deleteDonatedInteractions: {})
            authenticator.recordsLoginState = recordsLoginState
            return authenticator
        }

        @Test("Outside scripted mode, login and logout still record the signed-in state")
        func unitTestHost_recordsLoginState() {
            #expect(SessionAuthenticator(container: .mock).recordsLoginState)
        }

        @Test("A scripted login leaves the stored wasLoggedIn as it was, with no logout after it")
        func scriptedLogin_leavesWasLoggedIn() {
            withStored([Self.wasLoggedInKey: nil]) {
                let authenticator = makeAuthenticator(recordsLoginState: false)
                let priorEmail = CoinbaseOrderEmail.unverifiedEmail
                defer {
                    authenticator.logout()
                    CoinbaseOrderEmail.unverifiedEmail = priorEmail
                }

                authenticator.completeLogin(with: InitializedAccount(keyAccount: .mock, userID: UUID()))

                #expect(authenticator.isLoggedIn)
                #expect(UserDefaults.standard.object(forKey: Self.wasLoggedInKey) == nil)
            }
        }

        @Test("A scripted logout leaves the stored wasLoggedIn as it was")
        func scriptedLogout_leavesWasLoggedIn() {
            let stored = encoded(true)
            withStored([Self.wasLoggedInKey: stored]) {
                let priorEmail = CoinbaseOrderEmail.unverifiedEmail
                defer { CoinbaseOrderEmail.unverifiedEmail = priorEmail }

                makeAuthenticator(recordsLoginState: false).logout()

                #expect(UserDefaults.standard.data(forKey: Self.wasLoggedInKey) == stored)
            }
        }

        @Test("A plain logout still records that no one is signed in")
        func plainLogout_recordsWasLoggedInFalse() {
            withStored([Self.wasLoggedInKey: encoded(true)]) {
                let priorEmail = CoinbaseOrderEmail.unverifiedEmail
                defer { CoinbaseOrderEmail.unverifiedEmail = priorEmail }

                makeAuthenticator(recordsLoginState: true).logout()

                #expect(UserDefaults.standard.data(forKey: Self.wasLoggedInKey) == encoded(false))
            }
        }

        @Test("The scripted test reset keeps the stored currency choices")
        func scriptedReset_keepsCurrencyDefaults() {
            let seeded = Dictionary(uniqueKeysWithValues: Self.currencyKeys.map { ($0.rawValue, Optional(encoded("seed-\($0.rawValue)"))) })
            withStored(seeded) {
                AccountManager().nukeForUITesting(clearsCurrencyDefaults: false)

                for key in Self.currencyKeys {
                    #expect(UserDefaults.standard.data(forKey: key.rawValue) == seeded[key.rawValue]!)
                }
            }
        }

        @Test("The plain test reset still removes the stored currency choices")
        func plainReset_removesCurrencyDefaults() {
            let seeded = Dictionary(uniqueKeysWithValues: Self.currencyKeys.map { ($0.rawValue, Optional(encoded("seed-\($0.rawValue)"))) })
            withStored(seeded) {
                AccountManager().nukeForUITesting()

                for key in Self.currencyKeys {
                    #expect(UserDefaults.standard.object(forKey: key.rawValue) == nil)
                }
            }
        }

        /// `RatesController` stores every currency it is given, the one it reads at launch included,
        /// so a shadow that only covered reads was written back to the device on the first launch.
        @Test("The USD shadow wins every read, keeps writes in the process, and leaves the stored currency and launch arguments in place")
        func shadow_readsUSD_keepsStoredValue() throws {
            let defaults = UserDefaults.standard
            let priorArguments = defaults.volatileDomain(forName: UserDefaults.argumentDomain)
            defer {
                Defaults<CurrencyCode>.endProcessShadow(.balanceCurrency)
                defaults.setVolatileDomain(priorArguments, forName: UserDefaults.argumentDomain)
            }

            let key = DefaultsKey.balanceCurrency.rawValue
            let stored = encoded(CurrencyCode.cad)
            let bundleID = try #require(Bundle.main.bundleIdentifier)
            try withStored([key: stored]) {
                var arguments = priorArguments
                arguments["com.flipcash.test.launchArgument"] = "kept"
                defaults.setVolatileDomain(arguments, forName: UserDefaults.argumentDomain)

                Defaults<CurrencyCode>.shadowForProcess(.balanceCurrency, with: .usd)
                var currency = Defaults<CurrencyCode>(.balanceCurrency)

                #expect(currency.wrappedValue == .usd)
                currency.wrappedValue = currency.wrappedValue
                #expect(defaults.persistentDomain(forName: bundleID)?[key] as? Data == stored)

                currency.wrappedValue = .eur
                #expect(currency.wrappedValue == .eur)
                #expect(defaults.persistentDomain(forName: bundleID)?[key] as? Data == stored)
                #expect(defaults.volatileDomain(forName: UserDefaults.argumentDomain)["com.flipcash.test.launchArgument"] as? String == "kept")
            }
        }
    }
}

enum ScriptedFixtures {

    static let chatID = Data(repeating: 12, count: 16)
    static let peerID = Data(repeating: 14, count: 16)

    static func response(_ responder: ScriptedResponder, _ method: String, _ request: [UInt8]) throws -> [UInt8] {
        guard case .response(let bytes) = responder.respond(method: method, request: request) else {
            throw ScriptedScenarioError.invalid("no reply for \(method)")
        }
        return bytes
    }

    static func defaultSeed(_ scenario: ScriptedScenario) throws -> [String: Any] {
        let data = try #require(scenario.seed)
        return try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
    }

    static func scenarioJSON(_ id: String = "chat-send-retry") throws -> String {
        let url = try #require(Bundle.main.url(forResource: id, withExtension: "json"))
        let object = try JSONSerialization.jsonObject(with: Data(contentsOf: url))
        let data = try JSONSerialization.data(withJSONObject: object, options: [.withoutEscapingSlashes, .sortedKeys])
        return String(decoding: data, as: UTF8.self)
    }

    static func scenario(json: String? = nil, id: String = "chat-send-retry") throws -> ScriptedScenario {
        let base = try scenarioJSON("scripted-base")
        let feature = try json ?? scenarioJSON()
        return try ScriptedScenario(json: Data(feature.utf8), id: id, base: Data(base.utf8))
    }

    static func responder(recording: Bool = false, json: String? = nil) throws -> ScriptedResponder {
        let scenario = try scenario(json: json)
        let allowlist = try ScriptedAllowlist(scenario: scenario, files: [:])
        return try ScriptedResponder(scenario: scenario, allowlist: allowlist, isRecording: recording)
    }
}
#endif
