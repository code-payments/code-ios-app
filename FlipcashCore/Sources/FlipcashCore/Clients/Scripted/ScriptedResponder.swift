//
//  ScriptedResponder.swift
//  FlipcashCore
//

#if DEBUG
import Foundation
import FlipcashAPI
import GRPCCore
import SwiftProtobuf

/// What the scripted server does with one call.
public enum ScriptedReply: Sendable, Equatable {
    /// Answers with these serialized response bytes, then ends the call OK.
    case response([UInt8])
    /// Fails the call with a status the scenario's script names.
    case failure(RPCError.Code)
    /// Accepts the call and never completes it.
    case hold
    /// An allowlisted method: answers UNIMPLEMENTED.
    case unimplemented
    /// A method neither scripted nor allowlisted, during a record run: answers UNIMPLEMENTED.
    case unscripted
    /// A call the scenario forbids. The caller logs it and stops the app.
    case violation(String)
    /// A call the scenario forbids that is answered PERMISSION_DENIED instead of stopping the app,
    /// such as a payment intent. The call log records it as a violation.
    case refused(String)

    /// The outcome the call log writes for this reply.
    public var outcome: String {
        switch self {
        case .response: "ok"
        case .failure(let code): code.scriptedName
        case .hold: "held"
        case .unimplemented: "unimplemented"
        case .unscripted: "unscripted"
        case .violation, .refused: "violation"
        }
    }
}

/// Answers a scenario's calls. ``respond(method:request:)`` depends only on the scenario, the
/// allowlist and a per-method call counter, so unit tests call it directly; only the server that
/// calls it stops the app on a violation.
public final class ScriptedResponder: @unchecked Sendable {

    /// The scenario being served.
    public let scenario: ScriptedScenario

    /// Whether this is a record run (`<id>:record`), which answers an unlisted method
    /// UNIMPLEMENTED instead of stopping, so the call log lists what a scenario still has to
    /// script. A record run is never evidence: the call-log checker fails any `unscripted` line.
    public let isRecording: Bool

    private let allowlisted: Set<String>
    private let lock = NSLock()
    private var calls: [String: Int] = [:]
    /// The client message id of the first echoed SendMessage, which every later one must repeat.
    private var firstClientMessageID: Data?

    public init(scenario: ScriptedScenario, allowlist: ScriptedAllowlist, isRecording: Bool) {
        self.scenario = scenario
        self.allowlisted = Set(allowlist.unimplemented)
        self.isRecording = isRecording
    }

    /// Every method the server registers: the scripted ones and the allowlisted ones.
    public var registeredMethods: [String] {
        Array(scenario.rpc.keys) + allowlisted.sorted()
    }

    /// Whether the server answers `method` itself. A call to any other method is unlisted.
    public func isRegistered(_ method: String) -> Bool {
        scenario.rpc[method] != nil || allowlisted.contains(method)
    }

    /// Answers call number n of `method`, counting from 1 across the run.
    ///
    /// - Parameters:
    ///   - method: the fully qualified method, `package.Service/Method`.
    ///   - request: the client's first message, serialized.
    public func respond(method: String, request: [UInt8]) -> ScriptedReply {
        guard let entry = scenario.rpc[method] else {
            if allowlisted.contains(method) {
                return .unimplemented
            }
            return isRecording ? .unscripted : .violation("\(method) is neither scripted nor allowlisted")
        }
        if entry.reply == .hold {
            return .hold
        }

        do {
            let call = try admit(method: method, reply: entry.reply, request: request)
            if let script = entry.script {
                guard call <= script.count else {
                    return .violation("\(method) call \(call) is past its script of \(script.count)")
                }
                if case .status(let code) = script[call - 1] {
                    return .failure(code)
                }
            }
            return try answer(entry.reply, request: request, call: call)
        } catch let refusal as ScriptedRefusal {
            return .refused(refusal.reason)
        } catch let error as ScriptedViolation {
            return .violation(error.reason)
        } catch {
            return .violation("\(method) request does not decode: \(error)")
        }
    }

    /// Checks what a request must carry before its call counts, then counts it. Runs before the
    /// script, so a call the script fails is checked too.
    private func admit(method: String, reply: ScriptedScenario.Reply, request: [UInt8]) throws -> Int {
        switch reply {
        case .openAccountsOnly:
            // Accepts only the open-accounts intent a login submits, without verifying it, so no
            // payment can look like it went through.
            let request = try Ocp_Transaction_V1_SubmitIntentRequest(serializedBytes: request)
            guard
                case .submitActions(let actions) = request.request,
                case .openAccounts = actions.metadata.type
            else {
                throw ScriptedRefusal(reason: "SubmitIntent accepts only open-accounts intents")
            }
            return nextCall(method)

        case .echo:
            // A retry must resend the message it retries, so every call carries the first one's
            // client message id. Capture and compare happen under the counter's lock.
            let request = try Flipcash_Messaging_V1_SendMessageRequest(serializedBytes: request)
            try requireChat(request.chatID)
            let clientID = request.clientMessageID.value
            guard !clientID.isEmpty else {
                throw ScriptedViolation(reason: "SendMessage carries no client message id")
            }
            return try lock.withLock {
                if let first = firstClientMessageID {
                    guard first == clientID else {
                        throw ScriptedViolation(reason: "SendMessage client message id differs from the first call's")
                    }
                } else {
                    firstClientMessageID = clientID
                }
                return countCall(method)
            }

        default:
            return nextCall(method)
        }
    }

    private func nextCall(_ method: String) -> Int {
        lock.withLock { countCall(method) }
    }

    /// Call with `lock` held.
    private func countCall(_ method: String) -> Int {
        let call = (calls[method] ?? 0) + 1
        calls[method] = call
        return call
    }

    // MARK: - Replies -

    private func answer(_ reply: ScriptedScenario.Reply, request: [UInt8], call: Int) throws -> ScriptedReply {
        let response: any SwiftProtobuf.Message
        switch reply {
        case .unauthenticatedFlags:
            _ = try Flipcash_Account_V1_GetUnauthenticatedUserFlagsRequest(serializedBytes: request)
            response = Flipcash_Account_V1_GetUnauthenticatedUserFlagsResponse.with {
                $0.result = .ok
                $0.userFlags = .init()
            }

        case .login:
            _ = try Flipcash_Account_V1_LoginRequest(serializedBytes: request)
            response = Flipcash_Account_V1_LoginResponse.with {
                $0.result = .ok
                $0.userID = .with { $0.value = scenario.account.userId.data }
            }

        case .profile:
            let request = try Flipcash_Profile_V1_GetProfileRequest(serializedBytes: request)
            let member = scenario.chat.members.first { $0.userId.data == request.userID.value }
            response = Flipcash_Profile_V1_GetProfileResponse.with {
                $0.result = .ok
                $0.userProfile = .with {
                    $0.userID = request.userID
                    $0.displayName = member?.displayName ?? scenario.account.displayName
                }
            }

        case .openAccountsOnly:
            // ``admit(method:reply:request:)`` already refused anything but open-accounts.
            response = Ocp_Transaction_V1_SubmitIntentResponse.with {
                $0.success = .with { $0.code = .ok }
            }

        case .balance:
            // The same balance on every poll. The account address is the owner's key, which the
            // balance display does not check.
            let request = try Ocp_Account_V1_GetTokenAccountInfosRequest(serializedBytes: request)
            let owner = request.owner
            let quarks = scenario.balance.usdfQuarks
            response = Ocp_Account_V1_GetTokenAccountInfosResponse.with {
                $0.result = .ok
                $0.tokenAccountInfos = [
                    PublicKey.usdf.base58: .with {
                        $0.address = owner
                        $0.owner = owner
                        $0.authority = owner
                        $0.mint = PublicKey.usdf.solanaAccountID
                        $0.accountType = .primary
                        $0.balanceSource = .blockchain
                        $0.balance = quarks
                    },
                ]
            }

        case .usdfMint:
            _ = try Ocp_Currency_V1_GetMintsRequest(serializedBytes: request)
            response = Ocp_Currency_V1_GetMintsResponse.with {
                $0.result = .ok
                $0.metadataByAddress = [
                    PublicKey.usdf.base58: .with {
                        $0.address = PublicKey.usdf.solanaAccountID
                        $0.decimals = 6
                        $0.name = "USDF"
                        $0.symbol = "USDF"
                    },
                ]
            }

        case .hold:
            return .hold

        case .groupFeed:
            let request = try Flipcash_Chat_V1_GetGroupChatFeedRequest(serializedBytes: request)
            let chats = request.folder == .inbox ? [chatMetadata] : []
            response = Flipcash_Chat_V1_GetGroupChatFeedResponse.with {
                $0.result = .ok
                $0.chats = chats
            }

        case .emptyFeed:
            _ = try Flipcash_Chat_V1_GetDmChatFeedRequest(serializedBytes: request)
            response = Flipcash_Chat_V1_GetDmChatFeedResponse.with {
                $0.result = .ok
            }

        case .chat:
            let request = try Flipcash_Chat_V1_GetChatRequest(serializedBytes: request)
            try requireChat(request.chatID)
            response = Flipcash_Chat_V1_GetChatResponse.with {
                $0.result = .ok
                $0.metadata = chatMetadata
            }

        case .messages:
            let request = try Flipcash_Messaging_V1_GetMessagesRequest(serializedBytes: request)
            try requireChat(request.chatID)
            let olderPage = request.options.hasPagingToken
            response = Flipcash_Messaging_V1_GetMessagesResponse.with {
                if olderPage {
                    // The app reads an empty page as NOT_FOUND, not as an empty OK.
                    $0.result = .notFound
                } else {
                    $0.result = .ok
                    $0.messages = .with { $0.messages = seededMessages.reversed() }
                }
            }

        case .unchanged:
            let request = try Flipcash_Messaging_V1_GetDeltaRequest(serializedBytes: request)
            try requireChat(request.chatID)
            response = Flipcash_Messaging_V1_GetDeltaResponse.with {
                $0.result = .ok
                $0.latestSequence = latestSequence
            }

        case .echo:
            let request = try Flipcash_Messaging_V1_SendMessageRequest(serializedBytes: request)
            try requireChat(request.chatID)
            let nextID = (scenario.chat.messages.map(\.id).max() ?? 0) + 1
            response = Flipcash_Messaging_V1_SendMessageResponse.with {
                $0.result = .ok
                $0.message = .with {
                    $0.messageID = .with { $0.value = nextID }
                    $0.senderID = .with { $0.value = scenario.account.userId.data }
                    $0.content = request.content
                    $0.ts = .init(date: Date())
                    $0.eventSequence = latestSequence + 1
                    $0.clientMessageID = request.clientMessageID
                }
            }
        }
        return .response(try response.serializedBytes())
    }

    private func requireChat(_ chatID: Flipcash_Common_V1_ChatId) throws {
        guard chatID.value == scenario.chat.id.data else {
            throw ScriptedViolation(reason: "request names a chat the scenario does not have")
        }
    }

    private var latestSequence: UInt64 {
        UInt64(scenario.chat.messages.count)
    }

    private var seededMessages: [Flipcash_Messaging_V1_Message] {
        scenario.chat.messages.enumerated().map { index, message in
            .with {
                $0.messageID = .with { $0.value = message.id }
                $0.senderID = .with { $0.value = message.senderId.data }
                $0.content = [.with { $0.type = .text(.with { $0.text = message.text }) }]
                $0.ts = .init(date: message.sentAt)
                $0.eventSequence = UInt64(index + 1)
                $0.unreadSeq = UInt64(index + 1)
            }
        }
    }

    private var chatMetadata: Flipcash_Chat_V1_Metadata {
        let chat = scenario.chat
        let lastMessage = seededMessages.last
        return .with {
            $0.chatID = .with { $0.value = chat.id.data }
            $0.type = .group
            $0.title = chat.title
            $0.isPrivate = false
            $0.useE2Ee = false
            $0.members = chat.members.map { member in
                .with {
                    $0.userID = .with { $0.value = member.userId.data }
                    $0.userProfile = .with {
                        $0.userID = .with { $0.value = member.userId.data }
                        $0.displayName = member.displayName
                    }
                    $0.joinedAt = .init(date: chat.createdAt)
                }
            }
            if let lastMessage {
                $0.lastMessage = lastMessage
                $0.lastActivity = lastMessage.ts
            } else {
                $0.lastActivity = .init(date: chat.createdAt)
            }
            $0.latestEventSequence = latestSequence
            $0.rosterSummary = .with {
                $0.memberCount = UInt64(chat.members.count)
                $0.version = 1
            }
        }
    }
}

/// A request the scenario forbids, with the reason the call log's caller reports.
private struct ScriptedViolation: Error {
    let reason: String
}

/// A request the scenario refuses with PERMISSION_DENIED rather than stopping the app.
private struct ScriptedRefusal: Error {
    let reason: String
}
#endif
