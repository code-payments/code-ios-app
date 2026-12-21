//
//  FlipClient+Protocols.swift
//  Flipcash
//
//  Lives in the app target so async protocol methods inherit the
//  `NonisolatedNonsendingByDefault` upcoming feature — calls preserve
//  caller isolation and don't force sending `any ContactVerifying`
//  across actor boundaries.
//

import Foundation
import FlipcashCore

/// Phone and email verification surface used by `VerificationViewModel`.
/// Each method maps 1:1 to a Flipcash backend RPC; the viewmodel drives the
/// state machine and the conformer issues the calls.
protocol ContactVerifying: AnyObject {

    func sendVerificationCode(phone: String, owner: KeyPair) async throws
    func checkVerificationCode(phone: String, code: String, owner: KeyPair) async throws

    func sendEmailVerification(email: String, owner: KeyPair) async throws
    func checkEmailCode(email: String, code: String, owner: KeyPair) async throws
}

/// Coinbase CDP JWT minting surface used by the session-scoped Coinbase
/// service. JWTs are URI-bound so each request needs one signed for that
/// exact method/path or Coinbase rejects with 401.
protocol OnrampAuthorizing: AnyObject {

    func fetchCoinbaseOnrampJWT(
        apiKey: String,
        owner: KeyPair,
        method: String,
        path: String
    ) async throws -> String
}

/// Contact-sync RPC surface used by `ContactSyncController`. Each method maps
/// 1:1 to a `flipcash.contact.v1.ContactList` server RPC (plus the matched-set
/// stream); the controller drives the state machine and the conformer issues
/// the calls. `Sendable` so the controller can hold `any ContactSyncing` as a
/// `nonisolated let` and call it from off-main `@concurrent` work.
protocol ContactSyncing: AnyObject, Sendable {

    func checkContactSync(checksum: Data, owner: KeyPair) async throws -> CheckSyncResult

    func uploadContactDelta(
        adds: [String],
        removes: [String],
        oldChecksum: Data,
        newChecksum: Data,
        owner: KeyPair
    ) async throws -> DeltaUploadResult

    func uploadAllContacts(phones: [String], checksum: Data, owner: KeyPair) async throws

    func streamFlipcashContacts(checksum: Data, owner: KeyPair) -> AsyncThrowingStream<MatchedContact, Error>
}

/// Conversation read surface used by `ConversationController` — the DM and group feeds plus a
/// single conversation by id. Maps 1:1 to the `flipcash.chat.v1.Chat` RPCs.
protocol ConversationFetching: AnyObject, Sendable {
    /// The DM feed of one `folder`. A row's archive state is in its viewer state, never in the folder
    /// it came from: a server built before archive returns the inbox for either.
    func getDmChatFeed(owner: KeyPair, type: ConversationType, folder: ConversationFolder) async throws -> [Conversation]
    /// The groups the caller is a member of in one `folder`. A group reached by link and not joined
    /// is not in it. The folder note on ``getDmChatFeed(owner:type:folder:)`` applies.
    func getGroupChatFeed(owner: KeyPair, folder: ConversationFolder) async throws -> [Conversation]
    func getChat(owner: KeyPair, conversationID: ConversationID) async throws -> Conversation
}

/// Mention suggestion surface used by `ServerMentionSearch`. Maps 1:1 to
/// `flipcash.chat.v1.Chat.GetMentionSuggestions`.
protocol MentionSuggestionFetching: AnyObject, Sendable {
    /// The people to suggest after an `@` in a group chat, most relevant first.
    func getMentionSuggestions(owner: KeyPair, conversationID: ConversationID) async throws -> [MentionSuggestion]
}

/// Group membership surface used by `ConversationController`. Separate from ``ConversationFetching``
/// because these write: they are the only chat RPCs that change what the caller is a member of.
protocol ConversationMembership: AnyObject, Sendable {
    /// Joins a chat, returning its metadata as it stands after the join.
    func joinChat(owner: KeyPair, conversationID: ConversationID) async throws -> Conversation
    /// Joins a private group through an invite link.
    func joinChat(owner: KeyPair, conversationID: ConversationID, invite: InviteJoinParameters) async throws -> Conversation
    func leaveChat(owner: KeyPair, conversationID: ConversationID) async throws
}

/// Per-viewer chat settings used by `ConversationController`: mute and archive. Separate from
/// ``ConversationMembership`` because nothing here changes who is in the chat: both are the viewer's
/// own state, and the server keeps them per-viewer.
protocol ConversationViewerSettings: AnyObject, Sendable {
    /// Mutes a chat until `mute` lapses, or forever. Returns the resulting viewer state, version
    /// included, so the caller can seat it under the same greater-value-wins rule the stream uses.
    func muteChat(owner: KeyPair, conversationID: ConversationID, mute: ConversationMuteState) async throws -> ConversationViewerState
    /// Unmutes a chat. Its own RPC rather than a zero-length mute — the contract has no such shape.
    func unmuteChat(owner: KeyPair, conversationID: ConversationID) async throws -> ConversationViewerState
    /// Archives a chat. Returns the resulting viewer state, version included, as ``muteChat(owner:conversationID:mute:)``
    /// does. Throws `ErrorArchiveChat`, whose `.unimplemented` is a server that predates archive.
    func archiveChat(owner: KeyPair, conversationID: ConversationID) async throws -> ConversationViewerState
    /// Unarchives a chat. Returns the resulting viewer state and the chat's current metadata when
    /// the server sent it. Throws `ErrorUnarchiveChat`.
    func unarchiveChat(owner: KeyPair, conversationID: ConversationID) async throws -> (viewerState: ConversationViewerState, conversation: Conversation?)
}

/// The last check on a pending DM's first message, run on the main actor after the seal is ready and
/// right before the send RPC, so nothing awaits between it and the send.
typealias SendMayGo = @MainActor @Sendable () -> Bool

/// A gated send whose check failed once the seal was ready. Nothing reached the server, so the
/// message can be retried.
struct SendStoppedBeforeRPC: Error {}

extension ConversationMessaging {
    func sendMessage(owner: KeyPair, conversationID: ConversationID, text: String, repliedTo: MessageID?, linkPreview: MessageLinkPreview?, clientMessageID: UUID) async throws -> ConversationMessage {
        try await sendMessage(owner: owner, conversationID: conversationID, text: text, repliedTo: repliedTo, linkPreview: linkPreview, clientMessageID: clientMessageID, mayGo: nil)
    }

    func sendMediaMessage(owner: KeyPair, conversationID: ConversationID, photo: UploadedPhoto, caption: String?, repliedTo: MessageID?, clientMessageID: UUID) async throws -> ConversationMessage {
        try await sendMediaMessage(owner: owner, conversationID: conversationID, photo: photo, caption: caption, repliedTo: repliedTo, clientMessageID: clientMessageID, mayGo: nil)
    }

    /// One message in full, the read every transcript path makes.
    func getMessage(owner: KeyPair, conversationID: ConversationID, messageID: MessageID) async throws -> ConversationMessage? {
        try await getMessage(owner: owner, conversationID: conversationID, messageID: messageID, viewMode: .full)
    }
}

/// DM message send/read surface used by `ConversationController`. Maps to the
/// `flipcash.messaging.v1.Messaging` RPCs.
protocol ConversationMessaging: AnyObject, Sendable {
    /// Fetches one message by id, or nil when the chat has no such message. `viewMode` asks the
    /// server for the message in full or, where the viewer may not read it, redacted.
    func getMessage(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, viewMode: ConversationViewMode) async throws -> ConversationMessage?
    /// Fetches a page of messages. `before == nil` returns the newest page;
    /// pass the oldest currently-loaded id to page strictly older (history).
    func getMessages(owner: KeyPair, conversationID: ConversationID, before: MessageID?) async throws -> [ConversationMessage]
    /// Reconnect/cold-boot catch-up. Streams the messages changed since `afterSequence` to `onBatch`
    /// (each with its resume checkpoint), returning the chat's head sequence on clean completion.
    /// Throws `ErrorGetDelta.resetRequired` when the cursor is too far behind (caller re-syncs via
    /// `getMessages`).
    func getDelta(
        owner: KeyPair,
        conversationID: ConversationID,
        afterSequence: UInt64,
        onBatch: @MainActor @Sendable @escaping (_ messages: [ConversationMessage], _ checkpoint: UInt64?) -> Void
    ) async throws -> UInt64
    /// Sends `text` carrying `linkPreview`, as a reply to `repliedTo` when set. With `mayGo`, the
    /// send must go sealed (else `ErrorSendMessage.encryptionRequired`) and `mayGo` must still pass
    /// once the seal is ready (else ``SendStoppedBeforeRPC``), checked before the server is reached.
    func sendMessage(owner: KeyPair, conversationID: ConversationID, text: String, repliedTo: MessageID?, linkPreview: MessageLinkPreview?, clientMessageID: UUID, mayGo: SendMayGo?) async throws -> ConversationMessage
    /// Sends the finalized `photo` as one media message, with `caption` under it; a sealed photo
    /// goes out inside `EncryptedContent`. `mayGo` gates the send the way it does for
    /// ``sendMessage(owner:conversationID:text:repliedTo:linkPreview:clientMessageID:mayGo:)``.
    func sendMediaMessage(owner: KeyPair, conversationID: ConversationID, photo: UploadedPhoto, caption: String?, repliedTo: MessageID?, clientMessageID: UUID, mayGo: SendMayGo?) async throws -> ConversationMessage
    /// Sends a widget naming the payment request `id`; it always goes out inside `EncryptedContent`.
    func sendPaymentRequestMessage(owner: KeyPair, conversationID: ConversationID, paymentRequestID id: PaymentRequestID, clientMessageID: UUID) async throws -> ConversationMessage
    /// The seal a photo sent into `conversationID` is encrypted with, nil when it goes out in
    /// plaintext. Throws when the chat encrypts but its seal can't be built.
    func photoSeal(owner: KeyPair, conversationID: ConversationID) async throws -> ChatSeal?
    /// The seal `conversationID`'s messages open with, nil when it can't be built yet or the chat
    /// doesn't encrypt.
    func openingSeal(owner: KeyPair, conversationID: ConversationID) async -> ChatSeal?
    /// Replaces a message's text and its `linkPreview`, keeping it a reply to `repliedTo` when set. `expectedEventSequence` is the optimistic-concurrency guard: the
    /// server applies the edit only if the message still carries that sequence, and reports a
    /// conflict with the winning state otherwise.
    func editMessage(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, text: String, repliedTo: MessageID?, linkPreview: MessageLinkPreview?, expectedEventSequence: UInt64) async throws -> MessageMutation
    /// Replaces the caption of `photo`, the owner's captioned photo, keeping its photo and reply as
    /// sent, guarded by `expectedEventSequence` the same way as `editMessage`.
    func editCaption(owner: KeyPair, conversationID: ConversationID, photo: ConversationMessage, caption: String, expectedEventSequence: UInt64) async throws -> MessageMutation
    /// Tombstones a message, guarded by `expectedEventSequence` the same way as `editMessage`.
    func deleteMessage(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, expectedEventSequence: UInt64) async throws -> MessageMutation
    /// Adds the owner's reaction with `emoji`, returning the emoji's new aggregate.
    func addReaction(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, emoji: String) async throws -> EmojiReaction
    /// Removes the owner's reaction with `emoji`, returning the emoji's new aggregate.
    func removeReaction(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, emoji: String) async throws -> EmojiReaction
    /// One page of an emoji's reactors, newest first.
    func getReactors(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, emoji: String, pageSize: Int, pagingToken: Data?) async throws -> ReactorPage
    /// The current reactions on up to 100 messages, keyed by message; a message with none is absent.
    func getReactionSummaries(owner: KeyPair, conversationID: ConversationID, messageIDs: [MessageID]) async throws -> [MessageID: ReactionState]
    /// Where the return of a DM cash message stands, with the server-issued intent id a return must be submitted under.
    func getCashMessageReturnStatus(owner: KeyPair, conversationID: ConversationID, messageID: MessageID) async throws -> CashReturnStatus
    /// Pins a message, returning the chat's new pin summary. Throws `ErrorPinMessage.tooManyPins`
    /// at the server's cap.
    func pinMessage(owner: KeyPair, conversationID: ConversationID, messageID: MessageID) async throws -> ConversationPinSummary
    /// Unpins a message, returning the chat's new pin summary.
    func unpinMessage(owner: KeyPair, conversationID: ConversationID, messageID: MessageID) async throws -> ConversationPinSummary
    /// One page of the chat's pins, most recently pinned first, with sealed messages opened.
    func getPinnedMessages(owner: KeyPair, conversationID: ConversationID, pagingToken: Data?) async throws -> ConversationPinsPage
    func markRead(owner: KeyPair, conversationID: ConversationID, messageID: MessageID) async throws
    /// Moves 1-100 pointers in one call, returning each move's result in request order. Throws
    /// `ErrorBatchAdvancePointer` when the batch as a whole fails.
    func advancePointers(owner: KeyPair, advances: [PointerAdvance]) async throws -> [Result<Void, ErrorAdvancePointer>]
    func notifyIsTyping(owner: KeyPair, conversationID: ConversationID, state: TypingState) async throws
}

/// The single per-user event stream surface used by `ConversationController`. Wraps the
/// `event.v1 StreamEvents` lifecycle behind `ConversationStreamEvent`.
protocol ConversationEventStreaming: AnyObject, Sendable {
    /// Attach this session's consumer to the single per-user event stream, returning fresh decoded-event
    /// and connection-state streams. Each session gets its own pair, so a switched-to account isn't
    /// stranded on a dead stream. The event stream carries no cursor, so the controller treats the first
    /// `.live` as the initial connection and, on each `.live` after (a reconnect), reconciles the missed
    /// window from the event-log cursor via `GetDelta`.
    func subscribeConversationStream(owner: KeyPair) async -> (events: AsyncStream<ConversationStreamEvent>, connectionState: AsyncStream<EventStreamConnectionState>)
    func ensureConversationStreamConnected()
    func closeConversationStream()
    /// Whether the event stream is open and has delivered a ping recently, so events up to now have
    /// reached the client.
    func isConversationStreamLikelyHealthy() async -> Bool
    /// Asks the stream to carry, or stop carrying, archived groups' updates. The ack arrives on the
    /// connection-state stream as `.followingArchive`. Async so successive calls keep their order.
    func setConversationStreamFollowsArchive(_ follow: Bool) async
}

/// The chat reads that `FlipClient` exposes with a defaulted `viewMode`, restated without it.
///
/// A default argument doesn't witness a protocol requirement that omits the parameter, so these
/// forward at `.full` — the only mode this app reads in. A screen that needs a redacted read belongs
/// on the protocol above, not here.
extension FlipClient {

    func getChat(owner: KeyPair, conversationID: ConversationID) async throws -> Conversation {
        try await getChat(owner: owner, conversationID: conversationID, viewMode: .full)
    }

    func getMessages(owner: KeyPair, conversationID: ConversationID, before: MessageID?) async throws -> [ConversationMessage] {
        try await getMessages(owner: owner, conversationID: conversationID, before: before, viewMode: .full)
    }

    func getDelta(
        owner: KeyPair,
        conversationID: ConversationID,
        afterSequence: UInt64,
        onBatch: @MainActor @Sendable @escaping (_ messages: [ConversationMessage], _ checkpoint: UInt64?) -> Void
    ) async throws -> UInt64 {
        try await getDelta(owner: owner, conversationID: conversationID, afterSequence: afterSequence, viewMode: .full, onBatch: onBatch)
    }
}

extension FlipClient: ContactVerifying, OnrampAuthorizing, ContactSyncing,
                      ConversationFetching, ConversationMembership, MentionSuggestionFetching,
                      ConversationViewerSettings, ConversationEventStreaming {}
