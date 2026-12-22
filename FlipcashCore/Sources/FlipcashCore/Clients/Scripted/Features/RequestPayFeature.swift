#if DEBUG
import Foundation
import FlipcashAPI
import SwiftProtobuf

/// Serves one open group collection through the Pay tray, before the swipe.
struct RequestPayFeature: ScriptedFeature {
    let id = "request-pay"

    /// Registers the group, its request and the wallet used to open Pay.
    func register(_ calls: inout ScriptedCalls) throws {
        let object = try ScriptedObject(data: calls.seed)
        let seed = try object.decode(Seed.self, keys: [
            "id", "title", "isPrivate", "rules", "createdAt", "members", "request",
            "creatorOwner", "vmAuthority", "sendLimitUsd", "payingDwellMs",
        ])
        guard !seed.isPrivate, seed.rules.isEmpty, let amount = Double(seed.request.amountUsd),
              let vm = PublicKey.deriveVMAccount(mint: .usdf, timeAuthority: try PublicKey(seed.vmAuthority.data), lockout: 21)
        else { throw ScriptedScenarioError.invalid("invalid public collection or VM") }
        calls.state.payment.terms = ScriptedPaymentTerms(
            chatID: seed.id.data,
            requestID: seed.request.id.data,
            creatorOwner: try PublicKey(seed.creatorOwner.data),
            vmAuthority: try PublicKey(seed.vmAuthority.data),
            quarks: UInt64((amount * 1_000_000).rounded()),
            nativeAmount: amount,
            currency: "usd"
        )
        for member in seed.members {
            calls.state.profiles[member.userId.data] = member.displayName
        }

        let request = Flipcash_Paymentrequest_V1_PaymentRequestMetadata.with {
            $0.paymentRequestID.value = seed.request.id.data
            $0.creator.value = seed.request.creatorId.data
            $0.createdAt = .init(date: seed.createdAt)
            $0.status = .open
            $0.version = 1
            $0.groupChat.chatID.value = seed.id.data
            $0.groupChat.collection.plaintext = .init()
            $0.groupChat.collection.currency = "usd"
            $0.groupChat.collection.fixed.nativeAmount = amount
            $0.payerSummary = .init()
        }
        let message = Flipcash_Messaging_V1_Message.with {
            $0.messageID.value = 1
            $0.senderID = request.creator
            $0.content = [.with { $0.widget.paymentRequest.paymentRequestID = request.paymentRequestID }]
            $0.ts = request.createdAt
            $0.eventSequence = 1
            $0.unreadSeq = 1
        }
        let group = Flipcash_Chat_V1_Metadata.with {
            $0.chatID = request.groupChat.chatID
            $0.type = .group
            $0.title = seed.title
            $0.members = seed.members.map { member in
                .with {
                    $0.userID.value = member.userId.data
                    $0.userProfile.userID.value = member.userId.data
                    $0.userProfile.displayName = member.displayName
                    $0.joinedAt = request.createdAt
                }
            }
            $0.lastMessage = message
            $0.lastActivity = message.ts
            $0.latestEventSequence = message.eventSequence
            $0.rosterSummary.memberCount = UInt64(seed.members.count)
            $0.rosterSummary.version = 1
        }
        calls.reply("flipcash.chat.v1.Chat/GetGroupChatFeed") { call in
            let query = try Flipcash_Chat_V1_GetGroupChatFeedRequest(serializedBytes: call.request)
            return try Flipcash_Chat_V1_GetGroupChatFeedResponse.with {
                $0.result = .ok
                if query.folder == .inbox { $0.chats = [group] }
            }.serializedBytes()
        }
        calls.reply("flipcash.chat.v1.Chat/GetChat") { _ in
            try Flipcash_Chat_V1_GetChatResponse.with {
                $0.result = .ok
                $0.metadata = group
            }.serializedBytes()
        }
        calls.reply("flipcash.chat.v1.Chat/GetRoster") { _ in
            try Flipcash_Chat_V1_GetRosterResponse.with {
                $0.result = .ok
                $0.members = group.members
                $0.rosterSummary = group.rosterSummary
            }.serializedBytes()
        }
        calls.reply("flipcash.chat.v1.Chat/GetPinnedMessages") { _ in
            try Flipcash_Chat_V1_GetPinnedMessagesResponse.with { $0.result = .ok }.serializedBytes()
        }
        calls.reply("flipcash.messaging.v1.Messaging/GetMessages") { call in
            let query = try Flipcash_Messaging_V1_GetMessagesRequest(serializedBytes: call.request)
            return try Flipcash_Messaging_V1_GetMessagesResponse.with {
                $0.result = query.options.hasPagingToken ? .notFound : .ok
                if !query.options.hasPagingToken { $0.messages.messages = [message] }
            }.serializedBytes()
        }
        calls.reply("flipcash.messaging.v1.Messaging/GetReactionSummaries") { _ in
            try Flipcash_Messaging_V1_GetReactionSummariesResponse.with { $0.result = .ok }.serializedBytes()
        }
        calls.reply("flipcash.messaging.v1.Messaging/AdvancePointer") { _ in
            try Flipcash_Messaging_V1_AdvancePointerResponse.with { $0.result = .ok }.serializedBytes()
        }
        calls.reply("flipcash.messaging.v1.Messaging/GetDelta") { call in
            let query = try Flipcash_Messaging_V1_GetDeltaRequest(serializedBytes: call.request)
            return try Flipcash_Messaging_V1_GetDeltaResponse.with {
                $0.result = .ok
                $0.latestSequence = message.eventSequence
                $0.checkpointSequence = message.eventSequence
                if query.afterSequence < message.eventSequence { $0.messages.messages = [message] }
            }.serializedBytes()
        }

        let service = "flipcash.paymentrequest.v1.PaymentRequest/"
        calls.reply(service + "GetChatPaymentRequests") { call in
            let query = try Flipcash_Paymentrequest_V1_GetChatPaymentRequestsRequest(serializedBytes: call.request)
            return try Flipcash_Paymentrequest_V1_GetChatPaymentRequestsResponse.with {
                $0.result = .ok
                if query.section == .open { $0.paymentRequests = [request] }
            }.serializedBytes()
        }
        calls.reply(service + "GetPaymentRequest") { call in
            try Flipcash_Paymentrequest_V1_GetPaymentRequestResponse.with {
                $0.result = .ok
                $0.paymentRequest = request
                $0.callerPayer.userID.value = call.state.account.userId.data
                $0.callerPayer.unpaid = .init()
            }.serializedBytes()
        }
        calls.reply(service + "GetPayers") { _ in
            try Flipcash_Paymentrequest_V1_GetPayersResponse.with {
                $0.result = .ok
                $0.version = request.version
            }.serializedBytes()
        }
        calls.reply(service + "GetPaymentIntentId") { call in
            let query = try Flipcash_Paymentrequest_V1_GetPaymentIntentIdRequest(serializedBytes: call.request)
            // One id per payer, so a retry of the payment reuses it.
            guard query.paymentRequestID.value == seed.request.id.data,
                  let id = call.state.payment.issued.first ?? Data.randomSeed(count: 32) else {
                throw ScriptedViolation(reason: "unknown payment request or missing intent id")
            }
            call.state.payment.issued.insert(id)
            return try Flipcash_Paymentrequest_V1_GetPaymentIntentIdResponse.with {
                $0.result = .ok
                $0.paymentIntentID.value = id
            }.serializedBytes()
        }
        calls.reply("flipcash.resolver.v1.Resolver/Resolve") { call in
            let query = try Flipcash_Resolver_V1_ResolveRequest(serializedBytes: call.request)
            guard query.identifier.userID == request.creator else { throw ScriptedViolation(reason: "unknown recipient") }
            return try Flipcash_Resolver_V1_ResolveResponse.with {
                $0.result = .ok
                $0.resolution.address.value = seed.creatorOwner.data
            }.serializedBytes()
        }
        calls.reply("ocp.transaction.v1.Transaction/GetLimits") { _ in
            try Ocp_Transaction_V1_GetLimitsResponse.with {
                $0.result = .ok
                $0.sendLimitsByCurrency = ["usd": .with {
                    $0.nextTransaction = seed.sendLimitUsd
                    $0.maxPerTransaction = seed.sendLimitUsd
                    $0.maxPerDay = seed.sendLimitUsd
                }]
            }.serializedBytes()
        }
        calls.reply("ocp.currency.v1.Currency/GetMints") { _ in
            try Ocp_Currency_V1_GetMintsResponse.with {
                $0.result = .ok
                $0.metadataByAddress = [PublicKey.usdf.base58: .with {
                    $0.address = PublicKey.usdf.solanaAccountID
                    $0.decimals = 6
                    $0.name = "USDF"
                    $0.symbol = "USDF"
                    $0.vmMetadata.vm = vm.publicKey.solanaAccountID
                    $0.vmMetadata.authority.value = seed.vmAuthority.data
                    $0.vmMetadata.lockDurationInDays = 21
                }]
            }.serializedBytes()
        }
        // Integration: a `.hold` handler gets no call or state, so whatever writes the first
        // live-data message must also run `responder.withState { try $0.payment.recordServed(rate) }`
        // with the same rate, or rule 8 refuses every payment.
        calls.hold("ocp.currency.v1.Currency/StreamLiveMintData")
        // Integration: set `calls.state.payment.release` to the Paying hold (Darwin release or
        // `payingDwellMs`). Until then the conversation answers an error, never success.
        calls.reply(ScriptedPaymentConversation.method) { _ in
            throw ScriptedViolation(reason: "payments are served by the SubmitIntent conversation")
        }
    }
}

private struct Seed: Decodable {
    struct Member: Decodable {
        let userId: HexBytes
        let displayName: String
    }

    struct Request: Decodable {
        let id: HexBytes
        let creatorId: HexBytes
        let amountUsd: String
    }

    let id: HexBytes
    let title: String
    let isPrivate: Bool
    let rules: [String]
    let createdAt: Date
    let members: [Member]
    let request: Request
    let creatorOwner: HexBytes
    let vmAuthority: HexBytes
    let sendLimitUsd: Float
}
#endif
