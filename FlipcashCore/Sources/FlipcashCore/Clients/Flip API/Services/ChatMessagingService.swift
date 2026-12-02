//
//  ChatMessagingService.swift
//  FlipcashCore
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashAPI
import GRPCCore

private let logger = Logger(label: "flipcash.chat-messaging-service")

/// The outcome of an edit or delete: the message state the server now holds, and whether that state
/// came back as a conflict — meaning another client's change won and this one did not apply.
public struct MessageMutation: Sendable, Equatable {
    public let message: ConversationMessage
    public let isConflict: Bool

    public init(message: ConversationMessage, isConflict: Bool) {
        self.message = message
        self.isConflict = isConflict
    }
}

/// Wraps the Core `messaging.v1` service (chat messages). Named distinctly from
/// the Payments-domain `MessagingService`, which handles bill rendezvous.
final class ChatMessagingService: Sendable {

    private let service: Flipcash_Messaging_V1_Messaging.Client<AppTransport>

    init(client: GRPCClient<AppTransport>) {
        self.service = Flipcash_Messaging_V1_Messaging.Client(wrapping: client)
    }

    /// Fetches one message by id, or nil when the server has no such message in the chat.
    func getMessage(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, viewMode: ConversationViewMode = .full, completion: @Sendable @escaping (Result<ConversationMessage?, ErrorGetMessage>) -> Void) {
        let request = Flipcash_Messaging_V1_GetMessageRequest.with {
            $0.chatID = conversationID.proto
            $0.messageID = messageID.proto
            $0.viewMode = viewMode.proto
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.getMessage(request, options: .unaryDefault)
                let error = ErrorGetMessage(rawValue: response.result.rawValue) ?? .unknown
                switch error {
                case .ok:
                    await MainActor.run { completion(.success(ConversationMessage(response.message))) }
                case .notFound:
                    await MainActor.run { completion(.success(nil)) }
                case .denied, .unknown, .transportFailure, .cancelled, .rejected:
                    logger.error("Failed to fetch message")
                    await MainActor.run { completion(.failure(error)) }
                }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    /// Fetches the newest `pageSize` messages (descending on the wire — without
    /// an explicit order the server defaults to ascending and a long chat's
    /// first page would be its OLDEST messages), returned oldest-first.
    func getMessages(owner: KeyPair, conversationID: ConversationID, pageSize: Int = 50, pagingToken: Data?, viewMode: ConversationViewMode = .full, completion: @Sendable @escaping (Result<[ConversationMessage], ErrorGetMessages>) -> Void) {
        let request = Flipcash_Messaging_V1_GetMessagesRequest.with {
            $0.chatID = conversationID.proto
            $0.options = .with {
                $0.pageSize = Int32(pageSize)
                $0.order = .desc
                if let pagingToken {
                    $0.pagingToken = .with { $0.value = pagingToken }
                }
            }
            $0.viewMode = viewMode.proto
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.getMessages(request, options: .unaryDefault)
                let error = ErrorGetMessages(rawValue: response.result.rawValue) ?? .unknown
                switch error {
                case .ok:
                    await MainActor.run { completion(.success(Array(response.messages.messages.compactMap(ConversationMessage.init).reversed()))) }
                case .notFound:
                    // An empty page is reported as NOT_FOUND, not empty OK.
                    await MainActor.run { completion(.success([])) }
                case .denied, .unknown, .transportFailure, .cancelled, .rejected:
                    logger.error("Failed to fetch messages")
                    await MainActor.run { completion(.failure(error)) }
                }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    /// Reconnect/cold-boot catch-up: a BOUNDED server stream of the messages changed since
    /// `afterSequence`, up to the chat's head. Each data batch is delivered to `onBatch` with its
    /// `checkpointSequence` (the resume point through that batch) so the caller applies-and-persists
    /// incrementally — a mid-stream drop resumes from the last checkpoint. `completion` fires once with
    /// the chat's head (`latestSequence`) on clean completion, `.resetRequired` when the cursor is too
    /// far behind (caller re-syncs via `getMessages`), or a transport/denied failure. No deadline: a
    /// bounded stream must not be truncated by one.
    func getDelta(
        owner: KeyPair,
        conversationID: ConversationID,
        afterSequence: UInt64,
        viewMode: ConversationViewMode = .full,
        onBatch: @MainActor @Sendable @escaping (_ messages: [ConversationMessage], _ checkpoint: UInt64?) -> Void,
        completion: @Sendable @escaping (Result<UInt64, ErrorGetDelta>) -> Void
    ) {
        let request = Flipcash_Messaging_V1_GetDeltaRequest.with {
            $0.chatID = conversationID.proto
            $0.afterSequence = afterSequence
            $0.viewMode = viewMode.proto
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                try await service.getDelta(request: .init(message: request), options: .defaults) { response in
                    var head: UInt64 = 0
                    var terminal: ErrorGetDelta?
                    for try await message in response.messages {
                        head = max(head, message.latestSequence)
                        let result = ErrorGetDelta(rawValue: message.result.rawValue) ?? .unknown
                        switch result {
                        case .ok:
                            guard message.hasMessages else { continue }
                            let messages = message.messages.messages.compactMap(ConversationMessage.init)
                            let checkpoint = message.checkpointSequence == 0 ? nil : message.checkpointSequence
                            await MainActor.run { onBatch(messages, checkpoint) }
                        case .denied, .resetRequired:
                            terminal = result
                        case .unknown, .transportFailure, .cancelled, .rejected:
                            // Server results are only ok/denied/resetRequired; a transport case here is
                            // defensive — treat as an unknown terminal.
                            terminal = .unknown
                        }
                    }
                    let outcome: Result<UInt64, ErrorGetDelta> = terminal.map { .failure($0) } ?? .success(head)
                    await MainActor.run { completion(outcome) }
                }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    /// A capped catch-up for a notification extension: the messages changed since `afterSequence`,
    /// collected until the stream ends or holds more than `limit`, at which point the stream is
    /// closed and the page comes back incomplete. Throws `ErrorGetDelta` on `.resetRequired`, denied,
    /// or a transport failure.
    func getDeltaPage(
        owner: KeyPair,
        conversationID: ConversationID,
        afterSequence: UInt64,
        limit: Int
    ) async throws -> ChatDeltaPage {
        let request = Flipcash_Messaging_V1_GetDeltaRequest.with {
            $0.chatID = conversationID.proto
            $0.afterSequence = afterSequence
            $0.viewMode = ConversationViewMode.full.proto
            $0.auth = owner.authFor(message: $0)
        }

        do {
            return try await service.getDelta(request: .init(message: request), options: .defaults) { response in
                var messages: [ConversationMessage] = []
                var head: UInt64 = 0
                for try await message in response.messages {
                    head = max(head, message.latestSequence)
                    let result = ErrorGetDelta(rawValue: message.result.rawValue) ?? .unknown
                    switch result {
                    case .ok:
                        guard message.hasMessages else { continue }
                        messages += message.messages.messages.compactMap(ConversationMessage.init)
                        // Returning from the handler ends the RPC.
                        if messages.count > limit {
                            return ChatDeltaPage(messages: messages, head: head, isComplete: false)
                        }
                    case .denied, .resetRequired:
                        throw result
                    case .unknown, .transportFailure, .cancelled, .rejected:
                        throw ErrorGetDelta.unknown
                    }
                }
                return ChatDeltaPage(messages: messages, head: head, isComplete: true)
            }
        } catch let error as RPCError {
            throw ErrorGetDelta.from(transportError: error)
        }
    }

    /// Sends `text` carrying `linkPreview`, as a reply to `repliedTo` when set. With a `seal` the
    /// text goes out as `EncryptedContent` and the server's copy comes back decrypted.
    func sendMessage(owner: KeyPair, conversationID: ConversationID, text: String, repliedTo: MessageID?, linkPreview: MessageLinkPreview?, seal: ChatSeal?, clientMessageID: UUID, completion: @Sendable @escaping (Result<ConversationMessage, ErrorSendMessage>) -> Void) {
        let content: Flipcash_Messaging_V1_Content
        do {
            content = try seal?.seal(text: text, repliedTo: repliedTo, linkPreview: linkPreview)
                ?? .plaintext(text: text, repliedTo: repliedTo, linkPreview: linkPreview)
        } catch {
            logger.error("Failed to encrypt message")
            completion(.failure(.encryptionFailed))
            return
        }
        send(content, owner: owner, conversationID: conversationID, seal: seal, clientMessageID: clientMessageID, completion: completion)
    }

    func sendMediaMessage(owner: KeyPair, conversationID: ConversationID, blobID: BlobID, caption: String?, repliedTo: MessageID?, clientMessageID: UUID, completion: @Sendable @escaping (Result<ConversationMessage, ErrorSendMessage>) -> Void) {
        let media = Flipcash_Messaging_V1_Content.with {
            $0.media = .with {
                $0.items = [.with {
                    $0.renditions = [.with {
                        $0.role = .original
                        $0.blobID = .with { $0.value = blobID.data }
                    }]
                }]
                if let caption {
                    $0.caption = .with { $0.text = caption }
                }
            }
        }
        // A reply wraps the media one level deeper on the wire. The domain model keeps it flat —
        // see `ConversationMessage.init?(_:)`, which unwraps it back.
        let content = repliedTo.map { repliedTo in
            Flipcash_Messaging_V1_Content.with {
                $0.reply = .with {
                    $0.repliedMessageID = repliedTo.proto
                    $0.content = [media]
                }
            }
        } ?? media
        send(content, owner: owner, conversationID: conversationID, seal: nil, clientMessageID: clientMessageID, completion: completion)
    }

    /// Sends `photo`, its caption and reply inside the sealed plaintext, as `EncryptedContent`.
    func sendSealedMediaMessage(owner: KeyPair, conversationID: ConversationID, photo: SealedPhoto, caption: String?, repliedTo: MessageID?, seal: ChatSeal, clientMessageID: UUID, completion: @Sendable @escaping (Result<ConversationMessage, ErrorSendMessage>) -> Void) {
        let content: Flipcash_Messaging_V1_Content
        do {
            content = try seal.seal(photo: photo, caption: caption, repliedTo: repliedTo)
        } catch {
            logger.error("Failed to encrypt photo message")
            completion(.failure(.encryptionFailed))
            return
        }
        send(content, owner: owner, conversationID: conversationID, seal: seal, clientMessageID: clientMessageID, completion: completion)
    }

    /// Sends a widget naming the payment request `id`, sealed with `seal`, as `EncryptedContent`.
    func sendPaymentRequestMessage(owner: KeyPair, conversationID: ConversationID, paymentRequestID id: PaymentRequestID, seal: ChatSeal, clientMessageID: UUID, completion: @Sendable @escaping (Result<ConversationMessage, ErrorSendMessage>) -> Void) {
        let content: Flipcash_Messaging_V1_Content
        do {
            content = try seal.seal(paymentRequest: id)
        } catch {
            logger.error("Failed to encrypt payment request message")
            completion(.failure(.encryptionFailed))
            return
        }
        send(content, owner: owner, conversationID: conversationID, seal: seal, clientMessageID: clientMessageID, completion: completion)
    }

    private func send(_ content: Flipcash_Messaging_V1_Content, owner: KeyPair, conversationID: ConversationID, seal: ChatSeal?, clientMessageID: UUID, completion: @Sendable @escaping (Result<ConversationMessage, ErrorSendMessage>) -> Void) {
        let request = Flipcash_Messaging_V1_SendMessageRequest.with {
            $0.chatID = conversationID.proto
            $0.content = [content]
            $0.clientMessageID = .with { $0.value = clientMessageID.data }
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.sendMessage(request, options: .unaryDefault)
                let error = ErrorSendMessage(rawValue: response.result.rawValue) ?? .unknown
                if error == .ok, response.hasMessage, let message = ConversationMessage(response.message) {
                    let opened = seal?.open(message) ?? message
                    await MainActor.run { completion(.success(opened)) }
                } else {
                    logger.error("Failed to send message")
                    await MainActor.run { completion(.failure(error == .ok ? .unknown : error)) }
                }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    func editMessage(
        owner: KeyPair,
        conversationID: ConversationID,
        messageID: MessageID,
        text: String,
        repliedTo: MessageID?,
        linkPreview: MessageLinkPreview?,
        seal: ChatSeal?,
        expectedEventSequence: UInt64,
        completion: @Sendable @escaping (Result<MessageMutation, ErrorEditMessage>) -> Void
    ) {
        let content: Flipcash_Messaging_V1_Content
        do {
            // The edit replaces the whole content, reply wrapper included, so a reply has to restate
            // its target or the server stores it as a plain message.
            content = try seal?.seal(text: text, repliedTo: repliedTo, linkPreview: linkPreview)
                ?? .plaintext(text: text, repliedTo: repliedTo, linkPreview: linkPreview)
        } catch {
            logger.error("Failed to encrypt edited message")
            completion(.failure(.encryptionFailed))
            return
        }
        edit(owner: owner, conversationID: conversationID, messageID: messageID, to: content, seal: seal, expectedEventSequence: expectedEventSequence, completion: completion)
    }

    /// Changes the caption of `photo`, this user's photo message, to `caption`, leaving the photo
    /// and any reply as they were sent. A sealed photo is resealed with `seal` from its own
    /// ciphertext; a plaintext one goes back as plaintext.
    func editCaption(
        owner: KeyPair,
        conversationID: ConversationID,
        photo: ConversationMessage,
        caption: String,
        seal: ChatSeal?,
        expectedEventSequence: UInt64,
        completion: @Sendable @escaping (Result<MessageMutation, ErrorEditMessage>) -> Void
    ) {
        let content: Flipcash_Messaging_V1_Content
        do {
            if photo.sealed != nil {
                guard let seal else { throw CaptionEditFailure.notOwnSealedPhoto }
                content = try seal.sealCaptionEdit(of: photo, to: caption)
            } else {
                content = try .captionEdit(of: photo.content, to: caption, repliedTo: photo.repliedTo)
            }
        } catch {
            logger.error("Failed to build caption edit", metadata: ["error": "\(error)"])
            completion(.failure(photo.sealed != nil ? .encryptionFailed : .cannotEdit))
            return
        }
        edit(owner: owner, conversationID: conversationID, messageID: photo.id, to: content, seal: seal, expectedEventSequence: expectedEventSequence, completion: completion)
    }

    private func edit(
        owner: KeyPair,
        conversationID: ConversationID,
        messageID: MessageID,
        to content: Flipcash_Messaging_V1_Content,
        seal: ChatSeal?,
        expectedEventSequence: UInt64,
        completion: @Sendable @escaping (Result<MessageMutation, ErrorEditMessage>) -> Void
    ) {
        let request = Flipcash_Messaging_V1_EditMessageRequest.with {
            $0.chatID = conversationID.proto
            $0.messageID = messageID.proto
            $0.content = [content]
            $0.expectedEventSequence = expectedEventSequence
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.editMessage(request, options: .unaryDefault)
                let error = ErrorEditMessage(rawValue: response.result.rawValue) ?? .unknown
                switch error {
                case .ok, .conflict:
                    guard response.hasMessage, let message = ConversationMessage(response.message) else {
                        logger.error("Edit message response carried no message")
                        await MainActor.run { completion(.failure(error == .ok ? .unknown : error)) }
                        return
                    }
                    let opened = seal?.open(message) ?? message
                    await MainActor.run {
                        completion(.success(MessageMutation(message: opened, isConflict: error == .conflict)))
                    }
                case .denied, .messageNotFound, .cannotEdit, .encryptionNotAllowed, .encryptionRequired, .encryptionFailed, .unknown, .transportFailure, .cancelled, .rejected:
                    logger.error("Failed to edit message")
                    await MainActor.run { completion(.failure(error)) }
                }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    func deleteMessage(
        owner: KeyPair,
        conversationID: ConversationID,
        messageID: MessageID,
        expectedEventSequence: UInt64,
        completion: @Sendable @escaping (Result<MessageMutation, ErrorDeleteMessage>) -> Void
    ) {
        let request = Flipcash_Messaging_V1_DeleteMessageRequest.with {
            $0.chatID = conversationID.proto
            $0.messageID = messageID.proto
            $0.expectedEventSequence = expectedEventSequence
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.deleteMessage(request, options: .unaryDefault)
                let error = ErrorDeleteMessage(rawValue: response.result.rawValue) ?? .unknown
                switch error {
                case .ok, .conflict:
                    guard response.hasMessage, let message = ConversationMessage(response.message) else {
                        logger.error("Delete message response carried no message")
                        await MainActor.run { completion(.failure(error == .ok ? .unknown : error)) }
                        return
                    }
                    await MainActor.run {
                        completion(.success(MessageMutation(message: message, isConflict: error == .conflict)))
                    }
                case .denied, .messageNotFound, .cannotDelete, .unknown, .transportFailure, .cancelled, .rejected:
                    logger.error("Failed to delete message")
                    await MainActor.run { completion(.failure(error)) }
                }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    func advancePointer(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, completion: @Sendable @escaping (Result<Void, ErrorAdvancePointer>) -> Void) {
        let request = Flipcash_Messaging_V1_AdvancePointerRequest.with {
            $0.chatID = conversationID.proto
            $0.pointerType = .read
            $0.newValue = messageID.proto
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.advancePointer(request, options: .unaryDefault)
                let error = ErrorAdvancePointer(rawValue: response.result.rawValue) ?? .unknown
                await MainActor.run { completion(error == .ok ? .success(()) : .failure(error)) }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    /// Sends 1-100 pointer moves in one call. Each move succeeds or fails on its own, so the batch
    /// answers with one result per advance, in request order.
    func batchAdvancePointer(owner: KeyPair, advances: [PointerAdvance], completion: @Sendable @escaping (Result<[Result<Void, ErrorAdvancePointer>], ErrorBatchAdvancePointer>) -> Void) {
        let request = Flipcash_Messaging_V1_BatchAdvancePointerRequest.with {
            $0.advances = advances.map(\.proto)
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.batchAdvancePointer(request, options: .unaryDefault)
                let result = Self.batchAdvancePointerResult(response, advanceCount: advances.count)
                await MainActor.run { completion(result) }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    /// The per-advance results of a batch, or the failure it reported; an OK whose result count
    /// doesn't match the request is malformed and fails as unknown.
    static func batchAdvancePointerResult(_ response: Flipcash_Messaging_V1_BatchAdvancePointerResponse, advanceCount: Int) -> Result<[Result<Void, ErrorAdvancePointer>], ErrorBatchAdvancePointer> {
        let error = ErrorBatchAdvancePointer(rawValue: response.result.rawValue) ?? .unknown
        switch error {
        case .ok:
            guard response.results.count == advanceCount else {
                return .failure(.unknown)
            }
            return .success(response.results.map { result in
                let error = ErrorAdvancePointer(rawValue: result.rawValue) ?? .unknown
                return error == .ok ? .success(()) : .failure(error)
            })
        case .unknown, .transportFailure, .cancelled, .rejected:
            return .failure(error)
        }
    }

    func notifyIsTyping(owner: KeyPair, conversationID: ConversationID, state: TypingState, completion: @Sendable @escaping (Result<Void, ErrorNotifyIsTyping>) -> Void) {
        let request = Flipcash_Messaging_V1_NotifyIsTypingRequest.with {
            $0.chatID = conversationID.proto
            $0.state = state.proto
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.notifyIsTyping(request, options: .unaryDefault)
                let error = ErrorNotifyIsTyping(rawValue: response.result.rawValue) ?? .unknown
                await MainActor.run { completion(error == .ok ? .success(()) : .failure(error)) }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    func addReaction(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, emoji: String, completion: @Sendable @escaping (Result<EmojiReaction, ErrorAddReaction>) -> Void) {
        let request = Flipcash_Messaging_V1_AddReactionRequest.with {
            $0.chatID = conversationID.proto
            $0.messageID = messageID.proto
            $0.emoji = .with { $0.value = emoji }
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.addReaction(request, options: .unaryDefault)
                let result = Self.addReactionResult(response)
                if case .failure = result {
                    logger.error("Failed to add reaction")
                }
                await MainActor.run { completion(result) }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    func removeReaction(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, emoji: String, completion: @Sendable @escaping (Result<EmojiReaction, ErrorRemoveReaction>) -> Void) {
        let request = Flipcash_Messaging_V1_RemoveReactionRequest.with {
            $0.chatID = conversationID.proto
            $0.messageID = messageID.proto
            $0.emoji = .with { $0.value = emoji }
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.removeReaction(request, options: .unaryDefault)
                let result = Self.removeReactionResult(response)
                if case .failure = result {
                    logger.error("Failed to remove reaction")
                }
                await MainActor.run { completion(result) }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    func getReactors(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, emoji: String, pageSize: Int, pagingToken: Data?, completion: @Sendable @escaping (Result<ReactorPage, ErrorGetReactors>) -> Void) {
        let request = Flipcash_Messaging_V1_GetReactorsRequest.with {
            $0.chatID = conversationID.proto
            $0.messageID = messageID.proto
            $0.emoji = .with { $0.value = emoji }
            $0.options = .with {
                $0.pageSize = Int32(pageSize)
                if let pagingToken {
                    $0.pagingToken = .with { $0.value = pagingToken }
                }
            }
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.getReactors(request, options: .unaryDefault)
                let result = Self.reactorsResult(response)
                if case .failure = result {
                    logger.error("Failed to get reactors")
                }
                await MainActor.run { completion(result) }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    /// The current reactions on up to 100 messages, keyed by message; a message with none is absent.
    func getReactionSummaries(owner: KeyPair, conversationID: ConversationID, messageIDs: [MessageID], completion: @Sendable @escaping (Result<[MessageID: ReactionState], ErrorGetReactionSummaries>) -> Void) {
        let request = Flipcash_Messaging_V1_GetReactionSummariesRequest.with {
            $0.chatID = conversationID.proto
            $0.messageIds = .with { $0.messageIds = messageIDs.map(\.proto) }
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.getReactionSummaries(request, options: .unaryDefault)
                let result = Self.reactionSummariesResult(response)
                if case .failure = result {
                    logger.error("Failed to get reaction summaries")
                }
                await MainActor.run { completion(result) }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    /// Where the return of a DM cash message stands. `paymentIntentID` is set only for the message's
    /// single receiver.
    func getCashMessageReturnStatus(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, completion: @Sendable @escaping (Result<CashReturnStatus, ErrorGetCashMessageReturnStatus>) -> Void) {
        let request = Flipcash_Messaging_V1_GetCashMessageReturnStatusRequest.with {
            $0.chatID = conversationID.proto
            $0.messageID = messageID.proto
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.getCashMessageReturnStatus(request, options: .unaryDefault)
                let result = Self.cashMessageReturnStatusResult(response)
                if case .failure(let error) = result {
                    logger.error("Failed to get cash message return status", metadata: ["error": "\(error)"])
                }
                await MainActor.run { completion(result) }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(.unknown)) }
            }
        }
    }

    // MARK: - Cash return response mapping

    /// The return status, or the failure reported. The intent id is read only on OK.
    static func cashMessageReturnStatusResult(_ response: Flipcash_Messaging_V1_GetCashMessageReturnStatusResponse) -> Result<CashReturnStatus, ErrorGetCashMessageReturnStatus> {
        let error = ErrorGetCashMessageReturnStatus(rawValue: response.result.rawValue) ?? .unknown
        switch error {
        case .ok:
            let state: CashReturnStatus.State = switch response.status {
            case .available: .available
            case .returned: .returned
            case .unknown, .UNRECOGNIZED: .unknown
            }
            return .success(CashReturnStatus(
                state: state,
                paymentIntentID: response.hasPaymentIntentID ? response.paymentIntentID.value : nil
            ))
        case .denied, .notFound, .unknown, .transportFailure, .cancelled, .rejected:
            return .failure(error)
        }
    }

    // MARK: - Reaction response mapping

    /// The reaction an add answered with, or the failure it reported; an OK without a reaction is
    /// malformed and fails as unknown.
    static func addReactionResult(_ response: Flipcash_Messaging_V1_AddReactionResponse) -> Result<EmojiReaction, ErrorAddReaction> {
        let error = ErrorAddReaction(rawValue: response.result.rawValue) ?? .unknown
        switch error {
        case .ok:
            return response.hasReaction ? .success(EmojiReaction(response.reaction)) : .failure(.unknown)
        case .denied, .messageNotFound, .cannotReact, .tooManyReactionTypes, .unknown, .transportFailure, .cancelled, .rejected:
            return .failure(error)
        }
    }

    /// The reaction a remove answered with, or the failure it reported.
    static func removeReactionResult(_ response: Flipcash_Messaging_V1_RemoveReactionResponse) -> Result<EmojiReaction, ErrorRemoveReaction> {
        let error = ErrorRemoveReaction(rawValue: response.result.rawValue) ?? .unknown
        switch error {
        case .ok:
            return response.hasReaction ? .success(EmojiReaction(response.reaction)) : .failure(.unknown)
        case .denied, .messageNotFound, .cannotRemoveBoosted, .unknown, .transportFailure, .cancelled, .rejected:
            return .failure(error)
        }
    }

    /// Each message's reactions, or the failure reported.
    static func reactionSummariesResult(_ response: Flipcash_Messaging_V1_GetReactionSummariesResponse) -> Result<[MessageID: ReactionState], ErrorGetReactionSummaries> {
        let error = ErrorGetReactionSummaries(rawValue: response.result.rawValue) ?? .unknown
        switch error {
        case .ok:
            return .success(Dictionary(
                response.summaries.map { (MessageID($0.messageID), ReactionState($0)) },
                uniquingKeysWith: { _, last in last }
            ))
        case .denied, .unknown, .transportFailure, .cancelled, .rejected:
            return .failure(error)
        }
    }

    /// The page of reactors, or the failure reported.
    static func reactorsResult(_ response: Flipcash_Messaging_V1_GetReactorsResponse) -> Result<ReactorPage, ErrorGetReactors> {
        let error = ErrorGetReactors(rawValue: response.result.rawValue) ?? .unknown
        switch error {
        case .ok:
            return .success(ReactorPage(
                reactors: response.reactors.compactMap(Reactor.init),
                nextPageToken: response.hasMore_p && response.hasPagingToken ? response.pagingToken.value : nil,
                version: response.version
            ))
        case .denied, .messageNotFound, .unknown, .transportFailure, .cancelled, .rejected:
            return .failure(error)
        }
    }
}

// MARK: - Errors -

public enum ErrorGetMessage: Int, Error {
    case ok
    case denied
    case notFound
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

public enum ErrorGetMessages: Int, Error {
    case ok
    case denied
    case notFound
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

public enum ErrorGetDelta: Int, Error {
    case ok
    case denied
    case resetRequired
    case unknown          = -1
    case transportFailure = -2
    case cancelled        = -3
    case rejected         = -4
}

public enum ErrorSendMessage: Int, Error {
    case ok
    case denied
    /// The content is EncryptedContent and the chat is not a DM.
    case encryptionNotAllowed
    /// The chat requires encrypted content and the message was not.
    case encryptionRequired
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
    /// This client could not encrypt the message, so it was not sent.
    case encryptionFailed = -5
}

public enum ErrorEditMessage: Int, Error {
    case ok
    case denied
    case messageNotFound
    case cannotEdit
    case conflict
    /// The content is EncryptedContent and the chat is not a DM.
    case encryptionNotAllowed
    /// The chat requires encrypted content and the edit was not.
    case encryptionRequired
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
    /// This client could not encrypt the edit, so it was not sent.
    case encryptionFailed = -5
}

public enum ErrorDeleteMessage: Int, Error {
    case ok
    case denied
    case messageNotFound
    case cannotDelete
    case conflict
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

public enum ErrorAdvancePointer: Int, Error {
    case ok
    case denied
    case messageNotFound
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

/// The batch-level result of a BatchAdvancePointer call; per-advance failures are `ErrorAdvancePointer`.
public enum ErrorBatchAdvancePointer: Int, Error {
    case ok
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

public enum ErrorNotifyIsTyping: Int, Error {
    case ok
    case denied
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

extension ErrorGetMessage: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .notFound: .info
        case .unknown, .rejected: .error
        }
    }
}

extension ErrorGetMessages: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .notFound: .info
        case .unknown, .rejected: .error
        }
    }
}

extension ErrorGetDelta: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        // `resetRequired` is a routine "cursor too old, re-sync" outcome, `denied` an expected
        // membership/business result, and `.cancelled` app-initiated teardown — none is a client defect.
        case .denied, .resetRequired, .cancelled: .info
        case .unknown, .rejected: .error
        }
    }
}

extension ErrorSendMessage: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        // Denied is an expected membership/business outcome; encryptionNotAllowed is a client-side
        // contract violation (sending EncryptedContent outside a DM), not a server hiccup.
        case .denied: .info
        case .encryptionNotAllowed: .error
        // Plaintext sent to a chat that requires encryption; this client cannot yet encrypt for
        // private chats, so reaching it is a client gap.
        case .encryptionRequired: .error
        // Shared-core refused to encrypt, which only malformed keys cause.
        case .encryptionFailed: .error
        case .unknown, .rejected: .error
        }
    }
}

extension ErrorEditMessage: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        // `conflict` is the concurrency guard doing its job, and the rest are expected
        // membership/business outcomes — none is a client defect.
        case .denied, .messageNotFound, .cannotEdit, .conflict: .info
        // A client-side contract violation (sending EncryptedContent outside a DM), not a server hiccup.
        case .encryptionNotAllowed: .error
        // Plaintext sent to a chat that requires encryption; this client cannot yet encrypt for
        // private chats, so reaching it is a client gap.
        case .encryptionRequired: .error
        // Shared-core refused to encrypt, which only malformed keys cause.
        case .encryptionFailed: .error
        case .unknown, .rejected: .error
        }
    }
}

extension ErrorDeleteMessage: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .messageNotFound, .cannotDelete, .conflict: .info
        case .unknown, .rejected: .error
        }
    }
}

extension ErrorAdvancePointer: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .messageNotFound: .info
        case .unknown, .rejected: .error
        }
    }
}

extension ErrorBatchAdvancePointer: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .unknown, .rejected: .error
        }
    }
}

extension ErrorNotifyIsTyping: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied: .info
        case .unknown, .rejected: .error
        }
    }
}

public enum ErrorAddReaction: Int, Error {
    case ok
    case denied
    case messageNotFound
    case cannotReact
    case tooManyReactionTypes
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

public enum ErrorRemoveReaction: Int, Error {
    case ok
    case denied
    case messageNotFound
    /// The caller paid to boost the emoji, and a boosted reaction is permanent.
    case cannotRemoveBoosted
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

public enum ErrorGetReactors: Int, Error {
    case ok
    case denied
    case messageNotFound
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

extension ErrorAddReaction: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .messageNotFound, .cannotReact, .tooManyReactionTypes: .info
        case .unknown, .rejected: .error
        }
    }

    /// The failure `ReactionState` settles the call with.
    public var reactionFailure: ReactionFailure {
        switch self {
        case .messageNotFound: .messageNotFound
        case .cannotReact: .cannotReact
        case .tooManyReactionTypes: .tooManyReactionTypes
        case .denied: .denied
        case .ok, .unknown, .transportFailure, .cancelled, .rejected: .network
        }
    }
}

extension ErrorRemoveReaction: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .messageNotFound, .cannotRemoveBoosted: .info
        case .unknown, .rejected: .error
        }
    }

    /// The failure `ReactionState` settles the call with.
    public var reactionFailure: ReactionFailure {
        switch self {
        case .messageNotFound: .messageNotFound
        case .cannotRemoveBoosted: .cannotRemoveBoosted
        case .denied: .denied
        case .ok, .unknown, .transportFailure, .cancelled, .rejected: .network
        }
    }
}

public enum ErrorGetReactionSummaries: Int, Error {
    case ok
    case denied
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

extension ErrorGetReactionSummaries: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled, .denied: .info
        case .unknown, .rejected: .error
        }
    }
}

extension ErrorGetReactors: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .messageNotFound: .info
        case .unknown, .rejected: .error
        }
    }
}

public enum ErrorGetCashMessageReturnStatus: Int, Error {
    case ok
    /// The caller is not a member of the chat.
    case denied
    /// The chat has no such message, or the message offers no return.
    case notFound
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

extension ErrorGetCashMessageReturnStatus: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .notFound: .info
        case .unknown, .rejected: .error
        }
    }
}
