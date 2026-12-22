#if DEBUG
import Foundation
import FlipcashAPI
import SwiftProtobuf

/// Serves a public group whose first outgoing message succeeds only on retry.
struct ChatSendRetryFeature: ScriptedFeature {
    let id = "chat-send-retry"

    /// Seeds the members and history for this session's five chat methods.
    func register(_ calls: inout ScriptedCalls) throws {
        let chat = try Chat(seed: calls.seed)
        for member in chat.seed.members {
            calls.state.profiles[member.userId.data] = member.displayName
        }

        calls.reply("flipcash.chat.v1.Chat/GetGroupChatFeed") { call in
            let request = try Flipcash_Chat_V1_GetGroupChatFeedRequest(serializedBytes: call.request)
            return try Flipcash_Chat_V1_GetGroupChatFeedResponse.with {
                $0.result = .ok
                $0.chats = request.folder == .inbox ? [chat.metadata(call.state)] : []
            }.serializedBytes()
        }

        calls.reply("flipcash.chat.v1.Chat/GetChat") { call in
            let request = try Flipcash_Chat_V1_GetChatRequest(serializedBytes: call.request)
            try chat.requireChat(request.chatID)
            return try Flipcash_Chat_V1_GetChatResponse.with {
                $0.result = .ok
                $0.metadata = chat.metadata(call.state)
            }.serializedBytes()
        }

        calls.reply("flipcash.messaging.v1.Messaging/GetMessages") { call in
            let request = try Flipcash_Messaging_V1_GetMessagesRequest(serializedBytes: call.request)
            try chat.requireChat(request.chatID)
            return try Flipcash_Messaging_V1_GetMessagesResponse.with {
                if request.options.hasPagingToken {
                    // The app reads an empty page as NOT_FOUND.
                    $0.result = .notFound
                } else {
                    $0.result = .ok
                    $0.messages = .with { $0.messages = chat.messages.reversed() }
                }
            }.serializedBytes()
        }

        calls.reply("flipcash.messaging.v1.Messaging/GetDelta") { call in
            let request = try Flipcash_Messaging_V1_GetDeltaRequest(serializedBytes: call.request)
            try chat.requireChat(request.chatID)
            let changes = chat.messages.filter { $0.eventSequence > request.afterSequence }
            return try Flipcash_Messaging_V1_GetDeltaResponse.with {
                $0.result = .ok
                $0.latestSequence = chat.sequence
                $0.checkpointSequence = chat.sequence
                if !changes.isEmpty {
                    $0.messages = .with { $0.messages = changes }
                }
            }.serializedBytes()
        }

        calls.failOnce("flipcash.messaging.v1.Messaging/SendMessage", admit: chat.admit) { call in
            let request = try Flipcash_Messaging_V1_SendMessageRequest(serializedBytes: call.request)
            let message = Flipcash_Messaging_V1_Message.with {
                $0.messageID = .with { $0.value = (chat.messages.map(\.messageID.value).max() ?? 0) + 1 }
                $0.senderID = .with { $0.value = call.state.account.userId.data }
                $0.content = request.content
                $0.ts = .init(date: Date())
                $0.eventSequence = chat.sequence + 1
                $0.clientMessageID = request.clientMessageID
            }
            let response = try Flipcash_Messaging_V1_SendMessageResponse.with {
                $0.result = .ok
                $0.message = message
            }.serializedBytes() as [UInt8]
            chat.messages.append(message)
            return response
        }
    }
}

private struct Seed: Decodable {
    struct Member: Decodable {
        let userId: HexBytes
        let displayName: String
    }

    struct Message: Decodable {
        let id: UInt64
        let senderId: HexBytes
        let text: String
        let sentAt: Date
    }

    let id: HexBytes
    let title: String
    let isPrivate: Bool
    let rules: [String]
    let createdAt: Date
    let members: [Member]
    let messages: [Message]
}

/// Owned by this session's handlers and accessed only under the responder's lock.
private final class Chat {
    let seed: Seed
    var messages: [Flipcash_Messaging_V1_Message]
    private var firstSend: Flipcash_Messaging_V1_SendMessageRequest?

    var sequence: UInt64 { UInt64(messages.count) }

    init(seed data: Data) throws {
        let object = try ScriptedObject(data: data)
        seed = try object.decode(Seed.self, keys: ["id", "title", "isPrivate", "rules", "createdAt", "members", "messages"])
        guard !seed.isPrivate, seed.rules.isEmpty, seed.messages.allSatisfy({ $0.id < UInt64.max }) else {
            throw ScriptedScenarioError.invalid("expected a public group without rules and space for another message")
        }
        for member in object.values["members"] as? [Any] ?? [] {
            try ScriptedObject(member).check(["userId", "displayName"])
        }
        for message in object.values["messages"] as? [Any] ?? [] {
            try ScriptedObject(message).check(["id", "senderId", "text", "sentAt"])
        }
        messages = seed.messages.enumerated().map { index, message in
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

    func requireChat(_ chatID: Flipcash_Common_V1_ChatId) throws {
        guard chatID.value == seed.id.data else {
            throw ScriptedViolation(reason: "request names a chat the scenario does not have")
        }
    }

    func admit(_ call: ScriptedCall) throws {
        let request = try Flipcash_Messaging_V1_SendMessageRequest(serializedBytes: call.request)
        try requireChat(request.chatID)
        guard !request.clientMessageID.value.isEmpty, !request.content.isEmpty else {
            throw ScriptedViolation(reason: "SendMessage needs a client message id and content")
        }
        if let firstSend {
            guard firstSend.clientMessageID == request.clientMessageID, firstSend.content == request.content else {
                throw ScriptedViolation(reason: "retry changed the client message id or content")
            }
        } else {
            firstSend = request
        }
    }

    func metadata(_ state: ScriptedState) -> Flipcash_Chat_V1_Metadata {
        .with {
            $0.chatID = .with { $0.value = seed.id.data }
            $0.type = .group
            $0.title = seed.title
            $0.isPrivate = false
            $0.useE2Ee = false
            $0.members = seed.members.map { member in
                .with {
                    $0.userID = .with { $0.value = member.userId.data }
                    $0.userProfile = .with {
                        $0.userID = .with { $0.value = member.userId.data }
                        $0.displayName = state.profiles[member.userId.data] ?? ""
                    }
                    $0.joinedAt = .init(date: seed.createdAt)
                }
            }
            if let last = messages.last {
                $0.lastMessage = last
                $0.lastActivity = last.ts
            } else {
                $0.lastActivity = .init(date: seed.createdAt)
            }
            $0.latestEventSequence = sequence
            $0.rosterSummary = .with {
                $0.memberCount = UInt64(seed.members.count)
                $0.version = 1
            }
        }
    }
}
#endif
