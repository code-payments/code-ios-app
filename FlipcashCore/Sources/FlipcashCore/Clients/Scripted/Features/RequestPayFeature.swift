#if DEBUG
import Foundation
import notify
import os
import FlipcashAPI
import SwiftProtobuf

/// Serves a group collection and one payment from the scripted wallet.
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
        // Like the server, a read for another chat or request fails instead of answering this one.
        func expect(_ id: Data, _ scripted: Data) throws {
            guard id == scripted else { throw ScriptedViolation(reason: "read for another chat or request") }
        }
        let chatID = seed.id.data
        calls.reply("flipcash.chat.v1.Chat/GetGroupChatFeed") { call in
            let query = try Flipcash_Chat_V1_GetGroupChatFeedRequest(serializedBytes: call.request)
            return try Flipcash_Chat_V1_GetGroupChatFeedResponse.with {
                $0.result = .ok
                if query.folder == .inbox { $0.chats = [group] }
            }.serializedBytes()
        }
        calls.reply("flipcash.chat.v1.Chat/GetChat") { call in
            try expect(Flipcash_Chat_V1_GetChatRequest(serializedBytes: call.request).chatID.value, chatID)
            return try Flipcash_Chat_V1_GetChatResponse.with {
                $0.result = .ok
                $0.metadata = group
            }.serializedBytes()
        }
        calls.reply("flipcash.chat.v1.Chat/GetRoster") { call in
            try expect(Flipcash_Chat_V1_GetRosterRequest(serializedBytes: call.request).chatID.value, chatID)
            return try Flipcash_Chat_V1_GetRosterResponse.with {
                $0.result = .ok
                $0.members = group.members
                $0.rosterSummary = group.rosterSummary
            }.serializedBytes()
        }
        calls.reply("flipcash.chat.v1.Chat/GetPinnedMessages") { call in
            try expect(Flipcash_Chat_V1_GetPinnedMessagesRequest(serializedBytes: call.request).chatID.value, chatID)
            return try Flipcash_Chat_V1_GetPinnedMessagesResponse.with { $0.result = .ok }.serializedBytes()
        }
        calls.reply("flipcash.messaging.v1.Messaging/GetMessages") { call in
            let query = try Flipcash_Messaging_V1_GetMessagesRequest(serializedBytes: call.request)
            try expect(query.chatID.value, chatID)
            return try Flipcash_Messaging_V1_GetMessagesResponse.with {
                $0.result = query.options.hasPagingToken ? .notFound : .ok
                if !query.options.hasPagingToken { $0.messages.messages = [message] }
            }.serializedBytes()
        }
        calls.reply("flipcash.messaging.v1.Messaging/GetReactionSummaries") { call in
            try expect(Flipcash_Messaging_V1_GetReactionSummariesRequest(serializedBytes: call.request).chatID.value, chatID)
            return try Flipcash_Messaging_V1_GetReactionSummariesResponse.with { $0.result = .ok }.serializedBytes()
        }
        calls.reply("flipcash.messaging.v1.Messaging/AdvancePointer") { call in
            try expect(Flipcash_Messaging_V1_AdvancePointerRequest(serializedBytes: call.request).chatID.value, chatID)
            return try Flipcash_Messaging_V1_AdvancePointerResponse.with { $0.result = .ok }.serializedBytes()
        }
        calls.reply("flipcash.messaging.v1.Messaging/GetDelta") { call in
            let query = try Flipcash_Messaging_V1_GetDeltaRequest(serializedBytes: call.request)
            try expect(query.chatID.value, chatID)
            return try Flipcash_Messaging_V1_GetDeltaResponse.with {
                $0.result = .ok
                $0.latestSequence = message.eventSequence
                $0.checkpointSequence = message.eventSequence
                if query.afterSequence < message.eventSequence { $0.messages.messages = [message] }
            }.serializedBytes()
        }

        func currentRequest(_ state: ScriptedState) -> Flipcash_Paymentrequest_V1_PaymentRequestMetadata {
            guard state.payment.paid != nil else { return request }
            var paid = request
            paid.version += 1
            paid.payerSummary.payerCount = 1
            paid.payerSummary.paidCount = 1
            paid.payerSummary.nativeAmountPaid = amount
            return paid
        }
        // A collection has no unpaid payers: the caller is a payer only once they have contributed.
        func payer(_ state: ScriptedState) -> Flipcash_Paymentrequest_V1_Payer? {
            guard let intent = state.payment.paid else { return nil }
            return .with {
                $0.userID.value = state.account.userId.data
                $0.paid.intent.value = intent
                $0.nativeAmountPaid = amount
            }
        }

        let service = "flipcash.paymentrequest.v1.PaymentRequest/"
        calls.reply(service + "GetChatPaymentRequests") { call in
            // With no ends_at the request is never listed while OPEN, and a collection is never
            // completed, so every section is empty: the app reaches it from its widget message.
            try expect(Flipcash_Paymentrequest_V1_GetChatPaymentRequestsRequest(serializedBytes: call.request).chatID.value, chatID)
            return try Flipcash_Paymentrequest_V1_GetChatPaymentRequestsResponse.with {
                $0.result = .ok
            }.serializedBytes()
        }
        calls.reply(service + "GetPaymentRequest") { call in
            let query = try Flipcash_Paymentrequest_V1_GetPaymentRequestRequest(serializedBytes: call.request)
            try expect(query.paymentRequestID.value, seed.request.id.data)
            return try Flipcash_Paymentrequest_V1_GetPaymentRequestResponse.with {
                $0.result = .ok
                $0.paymentRequest = currentRequest(call.state)
                if let caller = payer(call.state) { $0.callerPayer = caller }
            }.serializedBytes()
        }
        calls.reply(service + "GetPayers") { call in
            let query = try Flipcash_Paymentrequest_V1_GetPayersRequest(serializedBytes: call.request)
            try expect(query.paymentRequestID.value, seed.request.id.data)
            return try Flipcash_Paymentrequest_V1_GetPayersResponse.with {
                $0.result = .ok
                $0.version = currentRequest(call.state).version
                if query.section == .paid, let caller = payer(call.state) { $0.payers = [caller] }
            }.serializedBytes()
        }
        calls.reply(service + "GetPaymentIntentId") { call in
            let query = try Flipcash_Paymentrequest_V1_GetPaymentIntentIdRequest(serializedBytes: call.request)
            guard query.paymentRequestID.value == seed.request.id.data,
                  let id = Data.randomSeed(count: 32) else {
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
        calls.hold("ocp.currency.v1.Currency/StreamLiveMintData") { responder in
            let rate = Ocp_Currency_V1_VerifiedCoreMintFiatExchangeRate.with {
                $0.exchangeRate.currencyCode = "usd"
                $0.exchangeRate.exchangeRate = 1.0
                $0.exchangeRate.timestamp = .init(date: .now)
                $0.signature.value = Data(repeating: 0, count: 64)
            }
            try responder.withState { try $0.payment.recordServed(rate) }
            return try Ocp_Currency_V1_StreamLiveMintDataResponse.with {
                $0.data.coreMintFiatExchangeRates.exchangeRates = [rate]
            }.serializedBytes()
        }
        if CommandLine.arguments.contains("--manual-payment-dwell") {
            calls.state.payment.release = {
                do {
                    try await Task.sleep(for: .milliseconds(seed.payingDwellMs))
                    return !Task.isCancelled
                } catch { return false }
            }
        } else {
            let hold = try ScriptedPayingHold()
            calls.state.payment.release = { await hold.wait() }
        }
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
    let payingDwellMs: Int
}

/// Buffers the test's signal if the tray appears before the signatures arrive.
final class ScriptedPayingHold: Sendable {
    private struct State: Sendable {
        var latched = false
        var waiter: (id: UUID, resume: CheckedContinuation<Bool, Never>)?
    }
    private let state: OSAllocatedUnfairLock<State>
    private let token: Int32

    /// Starts listening for the test's release signals; each one releases one payment.
    init(name: String = "com.flipcash.scripted.release") throws {
        var token: Int32 = 0
        let state = OSAllocatedUnfairLock(initialState: State())
        self.state = state
        let status = notify_register_dispatch(name, &token, .global()) { _ in
            let waiter = state.withLock { state in
                defer { state.waiter = nil }
                if state.waiter == nil { state.latched = true }
                return state.waiter
            }
            waiter?.resume.resume(returning: true)
        }
        guard status == NOTIFY_STATUS_OK else { throw ScriptedScenarioError.invalid("cannot arm Paying hold") }
        self.token = token
    }

    deinit { notify_cancel(token) }

    /// Returns true only for a release received before cancellation or timeout; a concurrent wait gets false.
    func wait(timeout: Duration = .seconds(30)) async -> Bool {
        let id = UUID()
        var timer: Task<Void, Never>?
        defer { timer?.cancel() }
        return await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let answer: Bool? = state.withLock { state in
                    if state.latched { state.latched = false; return true }
                    guard state.waiter == nil, !Task.isCancelled else { return false }
                    state.waiter = (id, continuation)
                    return nil
                }
                if let answer { return continuation.resume(returning: answer) }
                timer = Task { [weak self] in
                    try? await Task.sleep(for: timeout)
                    self?.end(id)
                }
            }
        } onCancel: { end(id) }
    }

    /// Ends wait `id` with no release, if it is still the pending one.
    private func end(_ id: UUID) {
        let waiter = state.withLock { state in
            guard state.waiter?.id == id else { return nil as CheckedContinuation<Bool, Never>? }
            defer { state.waiter = nil }
            return state.waiter?.resume
        }
        waiter?.resume(returning: false)
    }
}
#endif
