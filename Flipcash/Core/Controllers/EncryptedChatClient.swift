//
//  EncryptedChatClient.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import os
import FlipcashCore

private let logger = Logger(label: "flipcash.encrypted-chat")

/// The chat surface `ConversationController` talks to, with DM end-to-end encryption applied at
/// the edge: every message read from the server comes back decrypted (or marked with why it
/// couldn't be), and every text sent into an encrypting chat goes out sealed.
///
/// The controller never sees ciphertext it could decrypt, so the store, the database and the UI
/// work on plaintext. A message whose peer key can't be fetched yet passes through undecrypted
/// and unmarked; the transcript hides it until a later read decrypts it.
final class EncryptedChatClient: Sendable {

    private let client: FlipClient
    private let keyring: ChatKeyring
    /// The chat as the database holds it, for opening messages while the server can't be reached.
    private let storedConversation: @Sendable (ConversationID) -> Conversation?

    /// Every chat seen on its way through, so a message can be opened without a `GetChat`.
    private let conversations = OSAllocatedUnfairLock<[ConversationID: Conversation]>(initialState: [:])

    init(client: FlipClient, storedConversation: @escaping @Sendable (ConversationID) -> Conversation? = { _ in nil }, keyring: ChatKeyring) {
        self.client = client
        self.storedConversation = storedConversation
        self.keyring = keyring
    }

    /// Holds `conversation` as the server's current copy; tests seed a chat this way instead of a `GetChat`.
    func remember(_ conversation: Conversation) {
        conversations.withLock { $0[conversation.id] = conversation }
    }

    /// The chat `conversationID` names, fetched when it hasn't passed through yet.
    private func conversation(_ conversationID: ConversationID, owner: KeyPair) async throws -> Conversation {
        if let known = conversations.withLock({ $0[conversationID] }) { return known }
        let fetched = try await client.getChat(owner: owner, conversationID: conversationID)
        remember(fetched)
        return fetched
    }

    /// How `conversationID`'s messages open; waits on the key when the chat is neither stored nor
    /// fetchable. The stored copy is enough to open with and is not remembered, since a send needs the
    /// server's current encryption choice.
    private func opener(_ conversationID: ConversationID, owner: KeyPair) async -> ChatOpener {
        if let known = conversations.withLock({ $0[conversationID] }) ?? storedConversation(conversationID) {
            return await keyring.opener(for: known)
        }
        guard let conversation = try? await conversation(conversationID, owner: owner) else { return .awaitingKey }
        return await keyring.opener(for: conversation)
    }

    /// `conversation` remembered, with its preview message opened.
    private func opened(_ conversation: Conversation) async -> Conversation {
        remember(conversation)
        var conversation = conversation
        if let lastMessage = conversation.lastMessage, lastMessage.isAwaitingDecryption {
            conversation.lastMessage = await keyring.open(lastMessage, in: conversation)
        }
        if let summary = conversation.pinSummary, summary.latest?.message?.isAwaitingDecryption == true {
            conversation.pinSummary = summary.opened(by: await keyring.opener(for: conversation))
        }
        return conversation
    }

    /// The seal for a send into `conversationID`, nil when it goes out in plaintext.
    private func sealForSending(_ conversationID: ConversationID, owner: KeyPair) async throws -> ChatSeal? {
        try await keyring.sealForSending(in: conversation(conversationID, owner: owner))
    }

    /// The seal for a send into `conversationID`. A send with `mayGo` goes only sealed, and only if
    /// `mayGo` still passes once the seal is ready: the seal can wait on a key fetch or a chat
    /// refetch, and an account switch, a block or a lost membership in that wait must stop it.
    private func gatedSeal(_ conversationID: ConversationID, owner: KeyPair, mayGo: SendMayGo?) async throws -> ChatSeal? {
        let seal = try await sealForSending(conversationID, owner: owner)
        guard let mayGo else { return seal }
        // Never plaintext. The refusal also drops the cached chat, so a retry decides from a fresh copy.
        guard seal != nil else { throw ErrorSendMessage.encryptionRequired }
        guard await mayGo() else { throw SendStoppedBeforeRPC() }
        return seal
    }

    /// Runs a send, forgetting `conversationID` when the server refuses its encryption choice so a
    /// retry decides again from a fresh copy of the chat.
    private func refetchingOnRefusal<T>(_ conversationID: ConversationID, _ send: () async throws -> T) async throws -> T {
        do {
            return try await send()
        } catch ErrorSendMessage.encryptionNotAllowed {
            conversations.withLock { _ = $0.removeValue(forKey: conversationID) }
            throw ErrorSendMessage.encryptionNotAllowed
        } catch ErrorSendMessage.encryptionRequired {
            conversations.withLock { _ = $0.removeValue(forKey: conversationID) }
            throw ErrorSendMessage.encryptionRequired
        } catch ErrorEditMessage.encryptionNotAllowed {
            conversations.withLock { _ = $0.removeValue(forKey: conversationID) }
            throw ErrorEditMessage.encryptionNotAllowed
        } catch ErrorEditMessage.encryptionRequired {
            conversations.withLock { _ = $0.removeValue(forKey: conversationID) }
            throw ErrorEditMessage.encryptionRequired
        }
    }
}

// MARK: - ConversationFetching -

extension EncryptedChatClient: ConversationFetching {

    func getDmChatFeed(owner: KeyPair, type: ConversationType, folder: ConversationFolder) async throws -> [Conversation] {
        var feed: [Conversation] = []
        for conversation in try await client.getDmChatFeed(owner: owner, type: type, folder: folder) {
            feed.append(await opened(conversation))
        }
        return feed
    }

    func getGroupChatFeed(owner: KeyPair, folder: ConversationFolder) async throws -> [Conversation] {
        var feed: [Conversation] = []
        for conversation in try await client.getGroupChatFeed(owner: owner, folder: folder) {
            feed.append(await opened(conversation))
        }
        return feed
    }

    func getChat(owner: KeyPair, conversationID: ConversationID) async throws -> Conversation {
        await opened(try await client.getChat(owner: owner, conversationID: conversationID))
    }
}

// MARK: - ConversationViewerSettings -

/// Forwards to the client, opening the chat `UnarchiveChat` returns the way a feed row is opened, so
/// an encrypted preview doesn't land sealed.
extension EncryptedChatClient: ConversationViewerSettings {

    func muteChat(owner: KeyPair, conversationID: ConversationID, mute: ConversationMuteState) async throws -> ConversationViewerState {
        try await client.muteChat(owner: owner, conversationID: conversationID, mute: mute)
    }

    func unmuteChat(owner: KeyPair, conversationID: ConversationID) async throws -> ConversationViewerState {
        try await client.unmuteChat(owner: owner, conversationID: conversationID)
    }

    func archiveChat(owner: KeyPair, conversationID: ConversationID) async throws -> ConversationViewerState {
        try await client.archiveChat(owner: owner, conversationID: conversationID)
    }

    func unarchiveChat(owner: KeyPair, conversationID: ConversationID) async throws -> (viewerState: ConversationViewerState, conversation: Conversation?) {
        let unarchived = try await client.unarchiveChat(owner: owner, conversationID: conversationID)
        guard let conversation = unarchived.conversation else { return unarchived }
        return (unarchived.viewerState, await opened(conversation))
    }
}

// MARK: - ConversationMessaging -

extension EncryptedChatClient: ConversationMessaging {

    /// One message, decrypted when it came back sealed, read under `viewMode`.
    func getMessage(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, viewMode: ConversationViewMode) async throws -> ConversationMessage? {
        guard let message = try await client.getMessage(owner: owner, conversationID: conversationID, messageID: messageID, viewMode: viewMode) else { return nil }
        guard message.isAwaitingDecryption else { return message }
        return await opener(conversationID, owner: owner).open(message)
    }

    func getMessages(owner: KeyPair, conversationID: ConversationID, before: MessageID?) async throws -> [ConversationMessage] {
        let messages = try await client.getMessages(owner: owner, conversationID: conversationID, before: before)
        guard messages.contains(where: \.isAwaitingDecryption) else { return messages }
        return await opener(conversationID, owner: owner).open(messages)
    }

    func getDelta(
        owner: KeyPair,
        conversationID: ConversationID,
        afterSequence: UInt64,
        onBatch: @MainActor @Sendable @escaping (_ messages: [ConversationMessage], _ checkpoint: UInt64?) -> Void
    ) async throws -> UInt64 {
        // Batches arrive on a synchronous callback, so the chat's keys are fetched before it starts.
        let opener = await opener(conversationID, owner: owner)
        return try await client.getDelta(owner: owner, conversationID: conversationID, afterSequence: afterSequence) { messages, checkpoint in
            onBatch(opener.open(messages), checkpoint)
        }
    }

    func sendMessage(owner: KeyPair, conversationID: ConversationID, text: String, repliedTo: MessageID?, linkPreview: MessageLinkPreview?, clientMessageID: UUID, mayGo: SendMayGo?) async throws -> ConversationMessage {
        try await refetchingOnRefusal(conversationID) {
            let seal = try await gatedSeal(conversationID, owner: owner, mayGo: mayGo)
            return try await client.sendMessage(owner: owner, conversationID: conversationID, text: text, repliedTo: repliedTo, linkPreview: linkPreview, seal: seal, clientMessageID: clientMessageID)
        }
    }

    /// Sends a photo the way it was uploaded, after checking the chat still decides the same way: a
    /// plaintext blob never goes into a chat that encrypts, nor a sealed one into a chat that doesn't.
    func sendMediaMessage(owner: KeyPair, conversationID: ConversationID, photo: UploadedPhoto, caption: String?, repliedTo: MessageID?, clientMessageID: UUID, mayGo: SendMayGo?) async throws -> ConversationMessage {
        try await refetchingOnRefusal(conversationID) {
            let seal = try await gatedSeal(conversationID, owner: owner, mayGo: mayGo)
            return try await client.sendMediaMessage(owner: owner, conversationID: conversationID, photo: photo, caption: caption, repliedTo: repliedTo, seal: seal, clientMessageID: clientMessageID)
        }
    }

    /// Requests exist only in private groups and encrypting tip DMs, and the widget is only ever
    /// sent sealed, so a chat without a seal fails rather than sending it plain.
    func sendPaymentRequestMessage(owner: KeyPair, conversationID: ConversationID, paymentRequestID id: PaymentRequestID, clientMessageID: UUID) async throws -> ConversationMessage {
        try await refetchingOnRefusal(conversationID) {
            guard let seal = try await sealForSending(conversationID, owner: owner) else {
                throw ErrorSendMessage.encryptionRequired
            }
            return try await client.sendPaymentRequestMessage(owner: owner, conversationID: conversationID, paymentRequestID: id, seal: seal, clientMessageID: clientMessageID)
        }
    }

    func photoSeal(owner: KeyPair, conversationID: ConversationID) async throws -> ChatSeal? {
        try await sealForSending(conversationID, owner: owner)
    }

    func openingSeal(owner: KeyPair, conversationID: ConversationID) async -> ChatSeal? {
        switch await opener(conversationID, owner: owner) {
        case .seal(let seal):            seal
        case .awaitingKey, .unsupported, .unusableKey: nil
        }
    }

    func editMessage(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, text: String, repliedTo: MessageID?, linkPreview: MessageLinkPreview?, expectedEventSequence: UInt64) async throws -> MessageMutation {
        try await refetchingOnRefusal(conversationID) {
            let seal = try await sealForSending(conversationID, owner: owner)
            return try await client.editMessage(owner: owner, conversationID: conversationID, messageID: messageID, text: text, repliedTo: repliedTo, linkPreview: linkPreview, seal: seal, expectedEventSequence: expectedEventSequence)
        }
    }

    func editCaption(owner: KeyPair, conversationID: ConversationID, photo: ConversationMessage, caption: String, expectedEventSequence: UInt64) async throws -> MessageMutation {
        try await refetchingOnRefusal(conversationID) {
            let seal = try await sealForSending(conversationID, owner: owner)
            return try await client.editCaption(owner: owner, conversationID: conversationID, photo: photo, caption: caption, seal: seal, expectedEventSequence: expectedEventSequence)
        }
    }

    func deleteMessage(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, expectedEventSequence: UInt64) async throws -> MessageMutation {
        try await client.deleteMessage(owner: owner, conversationID: conversationID, messageID: messageID, expectedEventSequence: expectedEventSequence)
    }

    func addReaction(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, emoji: String) async throws -> EmojiReaction {
        try await client.addReaction(owner: owner, conversationID: conversationID, messageID: messageID, emoji: emoji)
    }

    func removeReaction(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, emoji: String) async throws -> EmojiReaction {
        try await client.removeReaction(owner: owner, conversationID: conversationID, messageID: messageID, emoji: emoji)
    }

    func getReactors(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, emoji: String, pageSize: Int, pagingToken: Data?) async throws -> ReactorPage {
        try await client.getReactors(owner: owner, conversationID: conversationID, messageID: messageID, emoji: emoji, pageSize: pageSize, pagingToken: pagingToken)
    }

    func getReactionSummaries(owner: KeyPair, conversationID: ConversationID, messageIDs: [MessageID]) async throws -> [MessageID: ReactionState] {
        try await client.getReactionSummaries(owner: owner, conversationID: conversationID, messageIDs: messageIDs)
    }

    func getCashMessageReturnStatus(owner: KeyPair, conversationID: ConversationID, messageID: MessageID) async throws -> CashReturnStatus {
        try await client.getCashMessageReturnStatus(owner: owner, conversationID: conversationID, messageID: messageID)
    }

    func pinMessage(owner: KeyPair, conversationID: ConversationID, messageID: MessageID) async throws -> ConversationPinSummary {
        let summary = try await client.pinMessage(owner: owner, conversationID: conversationID, messageID: messageID)
        guard summary.latest?.message?.isAwaitingDecryption == true else { return summary }
        return summary.opened(by: await opener(conversationID, owner: owner))
    }

    func unpinMessage(owner: KeyPair, conversationID: ConversationID, messageID: MessageID) async throws -> ConversationPinSummary {
        let summary = try await client.unpinMessage(owner: owner, conversationID: conversationID, messageID: messageID)
        guard summary.latest?.message?.isAwaitingDecryption == true else { return summary }
        return summary.opened(by: await opener(conversationID, owner: owner))
    }

    /// One page of pins, each sealed message opened the way a transcript message is.
    func getPinnedMessages(owner: KeyPair, conversationID: ConversationID, pagingToken: Data?) async throws -> ConversationPinsPage {
        let page = try await client.getPinnedMessages(owner: owner, conversationID: conversationID, pagingToken: pagingToken)
        let sealed = page.pins.contains { $0.message?.isAwaitingDecryption == true }
            || page.summary?.latest?.message?.isAwaitingDecryption == true
        guard sealed else { return page }
        let opener = await opener(conversationID, owner: owner)
        return ConversationPinsPage(
            pins: page.pins.map { $0.opened(by: opener) },
            summary: page.summary?.opened(by: opener),
            pagingToken: page.pagingToken,
            hasMore: page.hasMore
        )
    }

    func markRead(owner: KeyPair, conversationID: ConversationID, messageID: MessageID) async throws {
        try await client.markRead(owner: owner, conversationID: conversationID, messageID: messageID)
    }

    func advancePointers(owner: KeyPair, advances: [PointerAdvance]) async throws -> [Result<Void, ErrorAdvancePointer>] {
        try await client.advancePointers(owner: owner, advances: advances)
    }

    func notifyIsTyping(owner: KeyPair, conversationID: ConversationID, state: TypingState) async throws {
        try await client.notifyIsTyping(owner: owner, conversationID: conversationID, state: state)
    }
}

// MARK: - ConversationEventStreaming -

extension EncryptedChatClient: ConversationEventStreaming {

    func subscribeConversationStream(owner: KeyPair) async -> (events: AsyncStream<ConversationStreamEvent>, connectionState: AsyncStream<EventStreamConnectionState>) {
        let (events, connectionState) = await client.subscribeConversationStream(owner: owner)
        let (opened, continuation) = AsyncStream.makeStream(of: ConversationStreamEvent.self)
        // One event at a time, so the stream's order survives a key fetch.
        let task = Task { [self] in
            for await event in events {
                continuation.yield(await open(event, owner: owner))
            }
            continuation.finish()
        }
        continuation.onTermination = { _ in task.cancel() }
        return (opened, connectionState)
    }

    func ensureConversationStreamConnected() {
        client.ensureConversationStreamConnected()
    }

    func closeConversationStream() {
        client.closeConversationStream()
    }

    func isConversationStreamLikelyHealthy() async -> Bool {
        await client.isConversationStreamLikelyHealthy()
    }

    func setConversationStreamFollowsArchive(_ follow: Bool) async {
        await client.setConversationStreamFollowsArchive(follow)
    }

    private func open(_ event: ConversationStreamEvent, owner: KeyPair) async -> ConversationStreamEvent {
        switch event {
        case .chatEvents(let conversationID, let events):
            guard events.contains(where: { $0.mutations.contains { $0.message.isAwaitingDecryption } }) else { return event }
            let opener = await opener(conversationID, owner: owner)
            return .chatEvents(conversationID: conversationID, events: events.map { chatEvent in
                DecodedChatEvent(
                    sequence: chatEvent.sequence,
                    count: chatEvent.count,
                    mutations: chatEvent.mutations.map { $0.opened(by: opener) }
                )
            })
        case .metadataRefresh(let conversation):
            return .metadataRefresh(await opened(conversation))
        case .pinsChanged(let conversationID, let change, let summary):
            let pinned: ConversationPin? = if case .pinned(let pin) = change { pin } else { nil }
            guard pinned?.message?.isAwaitingDecryption == true || summary.latest?.message?.isAwaitingDecryption == true else { return event }
            let opener = await opener(conversationID, owner: owner)
            return .pinsChanged(
                conversationID: conversationID,
                change: pinned.map { .pinned($0.opened(by: opener)) } ?? change,
                summary: summary.opened(by: opener)
            )
        case .lastActivityChanged, .readPointersChanged, .typingChanged, .rosterChanged,
             .viewerStateChanged, .titleChanged, .pictureChanged, .coverPictureChanged, .descriptionChanged, .reactionsChanged, .lobbyChanged, .rulesChanged, .paymentRequestsChanged:
            return event
        }
    }
}

private extension DecodedMutation {
    func opened(by opener: ChatOpener) -> DecodedMutation {
        switch self {
        case .sent(let message):    .sent(opener.open(message))
        case .edited(let message):  .edited(opener.open(message))
        case .deleted(let message): .deleted(message)
        }
    }
}

private extension ConversationPin {
    func opened(by opener: ChatOpener) -> ConversationPin {
        guard let message, message.isAwaitingDecryption else { return self }
        return ConversationPin(messageID: messageID, pinnedBy: pinnedBy, pinnedAt: pinnedAt, message: opener.open(message))
    }
}

private extension ConversationPinSummary {
    func opened(by opener: ChatOpener) -> ConversationPinSummary {
        ConversationPinSummary(latest: latest?.opened(by: opener), count: count, version: version)
    }
}
