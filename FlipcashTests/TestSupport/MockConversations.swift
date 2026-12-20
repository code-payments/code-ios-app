//
//  MockConversations.swift
//  FlipcashTests
//

import Foundation
import FlipcashCore
@testable import Flipcash

/// Scriptable conformer for the conversation capability protocols. Records
/// every call; the test sets scripted responses before driving the controller.
final class MockConversations: ConversationFetching, ConversationMembership, ConversationViewerSettings, ConversationMessaging, ConversationEventStreaming, @unchecked Sendable {

    struct Sent: Sendable {
        let conversationID: ConversationID
        let text: String
        let repliedTo: MessageID?
        var linkPreview: MessageLinkPreview? = nil
    }
    /// One `sendMediaMessage` call.
    struct SentMedia: Sendable, Equatable {
        let conversationID: ConversationID
        let blobID: BlobID
        let caption: String?
        let repliedTo: MessageID?
        let clientMessageID: UUID
        /// The sealed metadata the photo went out with, nil for a plaintext photo.
        var sealed: SealedPhoto? = nil
    }
    struct TypingCall: Sendable { let conversationID: ConversationID; let state: TypingState }
    /// A scripted `GetDelta` batch: one `onBatch` call with these messages + checkpoint.
    struct DeltaBatch: Sendable { let messages: [ConversationMessage]; let checkpoint: UInt64? }

    /// One add or remove reaction call.
    struct Reacted: Sendable, Equatable {
        let op: ReactionCall.Op
        let messageID: MessageID
        let emoji: String
    }

    struct Edited: Sendable, Equatable {
        let conversationID: ConversationID
        let messageID: MessageID
        let text: String
        let repliedTo: MessageID?
        var linkPreview: MessageLinkPreview? = nil
        let expectedEventSequence: UInt64
        /// Whether this was `editCaption`, whose `text` is the new caption.
        var isCaption = false
    }

    struct Deleted: Sendable, Equatable {
        let conversationID: ConversationID
        let messageID: MessageID
        let expectedEventSequence: UInt64
    }

    private let lock = NSLock()

    private var _getChatHandler: (@Sendable (ConversationID) async throws -> Conversation)?
    private var _joinChatHandler: (@Sendable (ConversationID) async throws -> Conversation)?
    private var _feed: [Conversation] = []
    private var _groupFeed: [Conversation] = []
    private var _joined: [ConversationID] = []
    private var _left: [ConversationID] = []
    private var _joinError: Error?
    private var _leaveError: Error?
    private var _muted: [(conversationID: ConversationID, mute: ConversationMuteState)] = []
    private var _unmuted: [ConversationID] = []
    private var _viewerStateResult: ConversationViewerState?
    private var _muteError: Error?
    private var _archivedFeed: [Conversation] = []
    private var _archivedGroupFeed: [Conversation] = []
    private var _archivedFeedCalls: [ConversationFolderRead] = []
    private var _archivedFeedError: Error?
    private var _archived: [ConversationID] = []
    private var _unarchived: [ConversationID] = []
    private var _archiveErrors: [ConversationID: Error] = [:]
    private var _archiveError: Error?
    private var _archiveVersion: UInt64 = 0
    private var _unarchiveChatResult: Conversation??
    private var _archiveDelay: Duration = .zero
    private var _follows: [Bool] = []
    private var _messages: [ConversationMessage] = []
    private var _olderMessages: [ConversationMessage] = []
    private var _olderQueries: [MessageID] = []
    private var _singleMessages: [MessageID: ConversationMessage] = [:]
    private var _singleMessageError: Error?
    private var _singleMessageQueries: [MessageID] = []
    private var _latestPageQueries: [ConversationID] = []
    private var _sendResult: ConversationMessage?
    private var _sendError: Error?
    private var _sentClientIDs: [UUID] = []
    private var _stoppedSends: [UUID] = []
    private var _sent: [Sent] = []
    private var _sentMedia: [SentMedia] = []
    private var _mediaSendError: Error?
    private var _photoSeal: ChatSeal?
    private var _edited: [Edited] = []
    private var _reacted: [Reacted] = []
    private var _reactionHandler: (@Sendable (Reacted) async throws -> EmojiReaction)?
    private var _reactionSummaries: [MessageID: ReactionState] = [:]
    private var _reactionSummaryRequests: [[MessageID]] = []
    private var _deleted: [Deleted] = []
    private var _editResult: MessageMutation?
    private var _editError: (any Error)?
    private var _deleteResult: MessageMutation?
    private var _deleteError: (any Error)?
    private var _markedRead: [MessageID] = []
    private var _markReadError: Error?
    private var _pointerBatches: [[PointerAdvance]] = []
    private var _pointerBatchError: Error?
    private var _failingPointerAdvances: [ConversationID: ErrorAdvancePointer] = [:]
    private var _heldPointerCalls: Set<PointerCall> = []
    private var _pointerGateWaiters: [PointerCall: [CheckedContinuation<Void, Never>]] = [:]
    private var _typingCalls: [TypingCall] = []
    private var _typingCallsBegun = 0
    private var _heldTypingStates: Set<TypingState> = []
    private var _typingGateWaiters: [TypingState: [CheckedContinuation<Void, Never>]] = [:]
    private var _deltaBatches: [DeltaBatch] = []
    private var _deltaHead: UInt64 = 0
    private var _deltaError: Error?
    private var _deltaAfterSequences: [UInt64] = []
    private var _deltaHeld = false
    private var _deltaGateWaiters: [CheckedContinuation<Void, Never>] = []
    private var _sendHeld = false
    private var _sendGateWaiters: [CheckedContinuation<Void, Never>] = []
    private var _leaveHeld = false
    private var _leaveGateWaiters: [CheckedContinuation<Void, Never>] = []
    private var _didEnsure = false
    private var _didClose = false
    private var _streamIsHealthy = true
    private var _streamContinuation: AsyncStream<ConversationStreamEvent>.Continuation?
    private var _connectionStateContinuation: AsyncStream<EventStreamConnectionState>.Continuation?

    var feed: [Conversation] {
        get { lock.withLock { _feed } }
        set { lock.withLock { _feed = newValue } }
    }
    /// Scripted `GetGroupChatFeed` result — the groups the caller has joined.
    var groupFeed: [Conversation] {
        get { lock.withLock { _groupFeed } }
        set { lock.withLock { _groupFeed = newValue } }
    }
    /// Conversations `joinChat` was called for, in order.
    var joined: [ConversationID] { lock.withLock { _joined } }
    /// Conversations `leaveChat` was called for, in order.
    var left: [ConversationID] { lock.withLock { _left } }
    var joinError: Error? {
        get { lock.withLock { _joinError } }
        set { lock.withLock { _joinError = newValue } }
    }
    var leaveError: Error? {
        get { lock.withLock { _leaveError } }
        set { lock.withLock { _leaveError = newValue } }
    }

    /// Every `MuteChat` call, in order, with the duration each asked for.
    var muted: [(conversationID: ConversationID, mute: ConversationMuteState)] { lock.withLock { _muted } }
    var unmuted: [ConversationID] { lock.withLock { _unmuted } }
    /// Viewer state both mute RPCs return. Unset returns one at version 1 carrying the requested
    /// mute, which is enough for any test that isn't exercising version comparison.
    var viewerStateResult: ConversationViewerState? {
        get { lock.withLock { _viewerStateResult } }
        set { lock.withLock { _viewerStateResult = newValue } }
    }
    var muteError: Error? {
        get { lock.withLock { _muteError } }
        set { lock.withLock { _muteError = newValue } }
    }

    /// What an ARCHIVED-folder DM read returns; an INBOX read returns ``feed``.
    var archivedFeed: [Conversation] {
        get { lock.withLock { _archivedFeed } }
        set { lock.withLock { _archivedFeed = newValue } }
    }
    /// What an ARCHIVED-folder group read returns; an INBOX read returns ``groupFeed``.
    var archivedGroupFeed: [Conversation] {
        get { lock.withLock { _archivedGroupFeed } }
        set { lock.withLock { _archivedGroupFeed = newValue } }
    }
    /// Thrown by every ARCHIVED-folder read; INBOX reads are unaffected.
    var archivedFeedError: Error? {
        get { lock.withLock { _archivedFeedError } }
        set { lock.withLock { _archivedFeedError = newValue } }
    }
    /// Every ARCHIVED-folder read, in order. INBOX reads count in ``dmFeedCalls`` and ``groupFeedCalls``.
    var archivedFeedCalls: [ConversationFolderRead] { lock.withLock { _archivedFeedCalls } }
    var archived: [ConversationID] { lock.withLock { _archived } }
    var unarchived: [ConversationID] { lock.withLock { _unarchived } }
    /// Thrown by `archiveChat`/`unarchiveChat` for one chat, ahead of ``archiveError``.
    var archiveErrors: [ConversationID: Error] {
        get { lock.withLock { _archiveErrors } }
        set { lock.withLock { _archiveErrors = newValue } }
    }
    /// Thrown by every `archiveChat`/`unarchiveChat` without an entry in ``archiveErrors``.
    var archiveError: Error? {
        get { lock.withLock { _archiveError } }
        set { lock.withLock { _archiveError = newValue } }
    }
    /// The version of the last viewer state an archive call returned; each call returns one higher.
    var archiveVersion: UInt64 {
        get { lock.withLock { _archiveVersion } }
        set { lock.withLock { _archiveVersion = newValue } }
    }
    /// The chat `unarchiveChat` returns. Unset, it returns the chat as ``groupFeed``, ``feed``, ``archivedGroupFeed`` or ``archivedFeed`` holds it.
    var unarchiveChatResult: Conversation?? {
        get { lock.withLock { _unarchiveChatResult } }
        set { lock.withLock { _unarchiveChatResult = newValue } }
    }
    /// Held on every archive call before it answers, so a test can toggle again mid-flight.
    var archiveDelay: Duration {
        get { lock.withLock { _archiveDelay } }
        set { lock.withLock { _archiveDelay = newValue } }
    }
    /// Every `setConversationStreamFollowsArchive` value, in order.
    var follows: [Bool] { lock.withLock { _follows } }
    var messages: [ConversationMessage] {
        get { lock.withLock { _messages } }
        set { lock.withLock { _messages = newValue } }
    }
    /// Scripted older page returned when `getMessages` is called with `before != nil`.
    var olderMessages: [ConversationMessage] {
        get { lock.withLock { _olderMessages } }
        set { lock.withLock { _olderMessages = newValue } }
    }
    /// When set, older pages are cut from this server history: the newest 50 messages below `before`,
    /// like the real paging. Takes precedence over `olderMessages`.
    var olderHistory: [ConversationMessage]? {
        get { lock.withLock { _olderHistory } }
        set { lock.withLock { _olderHistory = newValue } }
    }
    private var _olderHistory: [ConversationMessage]?
    /// When set, older-page `getMessages` throws this instead of returning a page.
    var olderError: Error? {
        get { lock.withLock { _olderError } }
        set { lock.withLock { _olderError = newValue } }
    }
    private var _olderError: Error?
    /// The `before` cursors `getMessages` was paged with.
    var olderQueries: [MessageID] { lock.withLock { _olderQueries } }
    /// Messages `getMessage` returns by id; an id missing here reads as not found.
    var singleMessages: [MessageID: ConversationMessage] {
        get { lock.withLock { _singleMessages } }
        set { lock.withLock { _singleMessages = newValue } }
    }
    /// When set, `getMessage` throws this instead of returning a message.
    var singleMessageError: Error? {
        get { lock.withLock { _singleMessageError } }
        set { lock.withLock { _singleMessageError = newValue } }
    }
    /// The ids `getMessage` was asked for, in order.
    var singleMessageQueries: [MessageID] { lock.withLock { _singleMessageQueries } }
    /// The conversations `getMessages` was asked for the newest page of (`before == nil`).
    var latestPageQueries: [ConversationID] { lock.withLock { _latestPageQueries } }
    /// Forget the recorded newest-page fetches, so a test can assert on the ones its own exercise
    /// makes rather than the post-feed backfill that already ran during `start()`.
    func clearLatestPageQueries() { lock.withLock { _latestPageQueries.removeAll() } }
    var sendResult: ConversationMessage? {
        get { lock.withLock { _sendResult } }
        set { lock.withLock { _sendResult = newValue } }
    }
    /// When set, `sendMessage` throws this instead of returning a message.
    var sendError: Error? {
        get { lock.withLock { _sendError } }
        set { lock.withLock { _sendError = newValue } }
    }
    /// The client message ids `sendMessage` was called with, in order.
    var sentClientIDs: [UUID] { lock.withLock { _sentClientIDs } }
    /// Client ids of gated sends whose check failed after the hold, so they never reached the server.
    var stoppedSends: [UUID] { lock.withLock { _stoppedSends } }
    var sent: [Sent] { lock.withLock { _sent } }
    /// Every `sendMediaMessage` call, in order, including the ones that threw.
    var sentMedia: [SentMedia] { lock.withLock { _sentMedia } }
    /// Thrown by `sendMediaMessage` while set.
    var mediaSendError: Error? {
        get { lock.withLock { _mediaSendError } }
        set { lock.withLock { _mediaSendError = newValue } }
    }
    /// Returned by `photoSeal`; nil, the default, reads as a chat that takes plaintext photos.
    var photoSealResult: ChatSeal? {
        get { lock.withLock { _photoSeal } }
        set { lock.withLock { _photoSeal = newValue } }
    }
    /// The edits `editMessage` was called with, in order.
    var edited: [Edited] { lock.withLock { _edited } }
    /// The add/remove reaction calls, in order.
    var reacted: [Reacted] { lock.withLock { _reacted } }
    /// What `getReactionSummaries` answers, for the requested messages it holds.
    var reactionSummaries: [MessageID: ReactionState] {
        get { lock.withLock { _reactionSummaries } }
        set { lock.withLock { _reactionSummaries = newValue } }
    }
    /// The message ids of each `getReactionSummaries` call, in order.
    var reactionSummaryRequests: [[MessageID]] { lock.withLock { _reactionSummaryRequests } }
    /// Answers each reaction call; unset, a call fails as a transport error.
    var reactionHandler: (@Sendable (Reacted) async throws -> EmojiReaction)? {
        get { lock.withLock { _reactionHandler } }
        set { lock.withLock { _reactionHandler = newValue } }
    }
    /// The deletes `deleteMessage` was called with, in order.
    var deleted: [Deleted] { lock.withLock { _deleted } }
    var editResult: MessageMutation? {
        get { lock.withLock { _editResult } }
        set { lock.withLock { _editResult = newValue } }
    }
    /// When set, `editMessage` throws this instead of returning a mutation.
    var editError: (any Error)? {
        get { lock.withLock { _editError } }
        set { lock.withLock { _editError = newValue } }
    }
    var deleteResult: MessageMutation? {
        get { lock.withLock { _deleteResult } }
        set { lock.withLock { _deleteResult = newValue } }
    }
    /// When set, `deleteMessage` throws this instead of returning a mutation.
    var deleteError: (any Error)? {
        get { lock.withLock { _deleteError } }
        set { lock.withLock { _deleteError = newValue } }
    }
    var markedRead: [MessageID] { lock.withLock { _markedRead } }
    /// When set, `markRead` records the attempt and then throws it.
    var markReadError: Error? {
        get { lock.withLock { _markReadError } }
        set { lock.withLock { _markReadError = newValue } }
    }
    /// Every `advancePointers` call's advances, in call order.
    var pointerBatches: [[PointerAdvance]] { lock.withLock { _pointerBatches } }
    /// When set, `advancePointers` records the batch and then throws it, as a batch-level failure.
    var pointerBatchError: Error? {
        get { lock.withLock { _pointerBatchError } }
        set { lock.withLock { _pointerBatchError = newValue } }
    }
    /// Chats whose advance in a batch answers with this per-advance failure; every other advance succeeds.
    var failingPointerAdvances: [ConversationID: ErrorAdvancePointer] {
        get { lock.withLock { _failingPointerAdvances } }
        set { lock.withLock { _failingPointerAdvances = newValue } }
    }

    /// The read-pointer RPC a test can park: `markRead` or `advancePointers`.
    enum PointerCall: Hashable, Sendable {
        case single
        case batch
    }

    /// Parks every `call` after it records its pointers until ``releasePointerCalls(_:)``, so a test
    /// can advance again while that call is provably in flight.
    func holdPointerCalls(_ call: PointerCall) {
        lock.withLock { _ = _heldPointerCalls.insert(call) }
    }

    /// Opens the gate for `call` and leaves it open.
    func releasePointerCalls(_ call: PointerCall) {
        let waiters = lock.withLock {
            _heldPointerCalls.remove(call)
            return _pointerGateWaiters.removeValue(forKey: call) ?? []
        }
        for waiter in waiters { waiter.resume() }
    }

    private func awaitPointerGate(_ call: PointerCall) async {
        await withCheckedContinuation { continuation in
            let parked = lock.withLock { () -> Bool in
                guard _heldPointerCalls.contains(call) else { return false }
                _pointerGateWaiters[call, default: []].append(continuation)
                return true
            }
            if !parked { continuation.resume() }
        }
    }

    var typingCalls: [TypingCall] { lock.withLock { _typingCalls } }
    /// Number of `notifyIsTyping` calls entered, counted before the gate — the
    /// awaitable signal that a send is in flight.
    var typingCallsBegun: Int { lock.withLock { _typingCallsBegun } }
    /// Parks every `notifyIsTyping` for `state` inside the transport until
    /// `releaseTyping(_:)`, so a test can queue further sends while the first is
    /// provably still in flight. Opt-in: ungated states are unaffected.
    func holdTyping(_ state: TypingState) {
        lock.withLock { _ = _heldTypingStates.insert(state) }
    }

    /// Opens the gate for `state` and leaves it open, so later sends of that state
    /// pass straight through.
    func releaseTyping(_ state: TypingState) {
        let waiters = lock.withLock {
            _heldTypingStates.remove(state)
            return _typingGateWaiters.removeValue(forKey: state) ?? []
        }
        for waiter in waiters { waiter.resume() }
    }

    private func awaitTypingGate(for state: TypingState) async {
        await withCheckedContinuation { continuation in
            let parked = lock.withLock { () -> Bool in
                guard _heldTypingStates.contains(state) else { return false }
                _typingGateWaiters[state, default: []].append(continuation)
                return true
            }
            if !parked { continuation.resume() }
        }
    }
    /// Batches `getDelta` delivers to `onBatch`, in order.
    var deltaBatches: [DeltaBatch] {
        get { lock.withLock { _deltaBatches } }
        set { lock.withLock { _deltaBatches = newValue } }
    }
    /// The head sequence `getDelta` returns on clean completion.
    var deltaHead: UInt64 {
        get { lock.withLock { _deltaHead } }
        set { lock.withLock { _deltaHead = newValue } }
    }
    /// When set, `getDelta` throws this after delivering any scripted batches (e.g. `.resetRequired`).
    var deltaError: Error? {
        get { lock.withLock { _deltaError } }
        set { lock.withLock { _deltaError = newValue } }
    }
    /// The `afterSequence` cursors `getDelta` was called with, in order.
    var deltaAfterSequences: [UInt64] { lock.withLock { _deltaAfterSequences } }

    /// Parks every `getDelta` after it records its cursor until `releaseDelta()`, so a test can
    /// trigger further catch-ups while the first is provably in flight.
    func holdDelta() {
        lock.withLock { _deltaHeld = true }
    }

    /// Opens the `getDelta` gate and leaves it open.
    func releaseDelta() {
        let waiters = lock.withLock {
            _deltaHeld = false
            defer { _deltaGateWaiters.removeAll() }
            return _deltaGateWaiters
        }
        for waiter in waiters { waiter.resume() }
    }

    /// Parks every `sendMessage` after it records its send until `releaseSend()`, so a test can
    /// deliver the send's echo while its reply is provably still in flight.
    func holdSend() {
        lock.withLock { _sendHeld = true }
    }

    /// Opens the `sendMessage` gate and leaves it open.
    func releaseSend() {
        let waiters = lock.withLock {
            _sendHeld = false
            defer { _sendGateWaiters.removeAll() }
            return _sendGateWaiters
        }
        for waiter in waiters { waiter.resume() }
    }

    /// Parks every `leaveChat` after it records its call until `releaseLeave()`, so a test can act
    /// while the leave is provably still in flight.
    func holdLeave() {
        lock.withLock { _leaveHeld = true }
    }

    /// Opens the `leaveChat` gate and leaves it open.
    func releaseLeave() {
        let waiters = lock.withLock {
            _leaveHeld = false
            defer { _leaveGateWaiters.removeAll() }
            return _leaveGateWaiters
        }
        for waiter in waiters { waiter.resume() }
    }
    var didEnsure: Bool { lock.withLock { _didEnsure } }
    var didClose: Bool { lock.withLock { _didClose } }
    /// What ``isConversationStreamLikelyHealthy()`` answers; healthy unless a test says otherwise.
    var streamIsHealthy: Bool {
        get { lock.withLock { _streamIsHealthy } }
        set { lock.withLock { _streamIsHealthy = newValue } }
    }
    /// Whether `subscribeConversationStream` has been called — events emitted
    /// before that are dropped, so tests wait on this before `emit(_:)`.
    var streamOpened: Bool { lock.withLock { _streamContinuation != nil } }
    /// Whether `subscribeConversationStream` has vended a connection-state stream — states emitted
    /// before that are dropped, so tests wait on this before `emitConnectionState(_:)`.
    var connectionStateStreamOpened: Bool { lock.withLock { _connectionStateContinuation != nil } }

    /// Push a live event onto the stream returned by `subscribeConversationStream`.
    func emit(_ event: ConversationStreamEvent) {
        lock.withLock { _streamContinuation }?.yield(event)
    }

    /// Push a connection-state transition onto the stream returned by
    /// `subscribeConversationStream`, as the streamer does on a ping or teardown.
    func emitConnectionState(_ state: EventStreamConnectionState) {
        lock.withLock { _connectionStateContinuation }?.yield(state)
    }

    // MARK: - ConversationFetching

    /// How many `GetDmChatFeed` calls have been made.
    var dmFeedCalls: Int { lock.withLock { _dmFeedCalls } }
    private var _dmFeedCalls = 0
    /// Held on every DM feed call before it answers, so a test can overlap loads or outlast a timeout.
    var feedDelay: Duration {
        get { lock.withLock { _feedDelay } }
        set { lock.withLock { _feedDelay = newValue } }
    }
    private var _feedDelay: Duration = .zero

    func getDmChatFeed(owner: KeyPair, type: ConversationType, folder: ConversationFolder) async throws -> [Conversation] {
        if folder == .archived {
            return try lock.withLock {
                _archivedFeedCalls.append(.dm(type))
                if let error = _archivedFeedError { throw error }
                return _archivedFeed.filter { $0.type == type }
            }
        }
        lock.withLock { _dmFeedCalls += 1 }
        // Read on arrival: like the server, the answer reflects the state when the request was made.
        let feed = feed
        if feedDelay > .zero { try? await Task.sleep(for: feedDelay) }
        return feed
    }

    /// How many `GetGroupChatFeed` calls have been made.
    var groupFeedCalls: Int { lock.withLock { _groupFeedCalls } }
    private var _groupFeedCalls = 0
    private var _holdsGroupFeed = false
    private var _groupFeedWaiters: [CheckedContinuation<Void, Never>] = []

    /// Parks every group feed call until `releaseGroupFeed()`, so a test can see the other feeds
    /// apply first however slowly the runner schedules the cap.
    func holdGroupFeed() {
        lock.withLock { _holdsGroupFeed = true }
    }

    /// Answers the parked group feed calls and lets later ones straight through.
    func releaseGroupFeed() {
        let waiters = lock.withLock {
            _holdsGroupFeed = false
            defer { _groupFeedWaiters = [] }
            return _groupFeedWaiters
        }
        for waiter in waiters { waiter.resume() }
    }

    func getGroupChatFeed(owner: KeyPair, folder: ConversationFolder) async throws -> [Conversation] {
        if folder == .archived {
            return try lock.withLock {
                _archivedFeedCalls.append(.group)
                if let error = _archivedFeedError { throw error }
                return _archivedGroupFeed
            }
        }
        lock.withLock { _groupFeedCalls += 1 }
        await withCheckedContinuation { continuation in
            let parked = lock.withLock { () -> Bool in
                guard _holdsGroupFeed else { return false }
                _groupFeedWaiters.append(continuation)
                return true
            }
            if !parked { continuation.resume() }
        }
        return groupFeed
    }

    /// Overrides the feed response for a single-chat read, including delayed permission changes.
    var getChatHandler: (@Sendable (ConversationID) async throws -> Conversation)? {
        get { lock.withLock { _getChatHandler } }
        set { lock.withLock { _getChatHandler = newValue } }
    }

    func getChat(owner: KeyPair, conversationID: ConversationID) async throws -> Conversation {
        if let getChatHandler { return try await getChatHandler(conversationID) }
        guard let conversation = feed.first(where: { $0.id == conversationID }) else {
            throw CancellationError()
        }
        return conversation
    }

    /// Overrides `joinChat` for tests that pause or script a join mid-flight.
    var joinChatHandler: (@Sendable (ConversationID) async throws -> Conversation)? {
        get { lock.withLock { _joinChatHandler } }
        set { lock.withLock { _joinChatHandler = newValue } }
    }

    func joinChat(owner: KeyPair, conversationID: ConversationID, invite: InviteJoinParameters) async throws -> Conversation {
        try await joinChat(owner: owner, conversationID: conversationID)
    }

    // MARK: - ConversationMembership

    /// Answers with the chat as the group feed or the DM feed holds it; a join for a chat neither
    /// knows has nothing to return, which is what the real RPC's `NOT_FOUND` becomes here.
    func joinChat(owner: KeyPair, conversationID: ConversationID) async throws -> Conversation {
        lock.withLock { _joined.append(conversationID) }
        if let joinChatHandler { return try await joinChatHandler(conversationID) }
        if let joinError { throw joinError }
        guard let conversation = (groupFeed + feed).first(where: { $0.id == conversationID }) else {
            throw ErrorJoinChat.notFound
        }
        return conversation
    }

    func leaveChat(owner: KeyPair, conversationID: ConversationID) async throws {
        let held = lock.withLock {
            _left.append(conversationID)
            return _leaveHeld
        }
        if held {
            await withCheckedContinuation { continuation in
                let parked = lock.withLock { () -> Bool in
                    guard _leaveHeld else { return false }
                    _leaveGateWaiters.append(continuation)
                    return true
                }
                if !parked { continuation.resume() }
            }
        }
        if let leaveError { throw leaveError }
    }

    // MARK: - ConversationViewerSettings

    func muteChat(owner: KeyPair, conversationID: ConversationID, mute: ConversationMuteState) async throws -> ConversationViewerState {
        lock.withLock { _muted.append((conversationID, mute)) }
        if let muteError { throw muteError }
        return viewerStateResult ?? ConversationViewerState(mute: mute, version: 1)
    }

    func unmuteChat(owner: KeyPair, conversationID: ConversationID) async throws -> ConversationViewerState {
        lock.withLock { _unmuted.append(conversationID) }
        if let muteError { throw muteError }
        return viewerStateResult ?? ConversationViewerState(mute: nil, version: 1)
    }

    func archiveChat(owner: KeyPair, conversationID: ConversationID) async throws -> ConversationViewerState {
        lock.withLock { _archived.append(conversationID) }
        if archiveDelay > .zero { try? await Task.sleep(for: archiveDelay) }
        if let error = lock.withLock({ _archiveErrors[conversationID] ?? _archiveError }) { throw error }
        let version = lock.withLock { () -> UInt64 in _archiveVersion += 1; return _archiveVersion }
        return ConversationViewerState(mute: nil, version: version, archive: ConversationArchiveState(archivedAt: .now))
    }

    func unarchiveChat(owner: KeyPair, conversationID: ConversationID) async throws -> (viewerState: ConversationViewerState, conversation: Conversation?) {
        lock.withLock { _unarchived.append(conversationID) }
        if archiveDelay > .zero { try? await Task.sleep(for: archiveDelay) }
        if let error = lock.withLock({ _archiveErrors[conversationID] ?? _archiveError }) { throw error }
        let version = lock.withLock { () -> UInt64 in _archiveVersion += 1; return _archiveVersion }
        let viewerState = ConversationViewerState(mute: nil, version: version)
        let conversation: Conversation?
        if let scripted = unarchiveChatResult {
            conversation = scripted
        } else {
            let known: [Conversation] = [groupFeed, feed, archivedGroupFeed, archivedFeed].flatMap { $0 }
            conversation = known.first { $0.id == conversationID }
        }
        return (viewerState, conversation)
    }

    // MARK: - ConversationMessaging

    /// Held on every `GetMessage` call before it answers.
    var singleMessageDelay: Duration {
        get { lock.withLock { _singleMessageDelay } }
        set { lock.withLock { _singleMessageDelay = newValue } }
    }
    private var _singleMessageDelay: Duration = .zero

    /// Held on every newest-page `GetMessages` call before it answers.
    var messagesDelay: Duration {
        get { lock.withLock { _messagesDelay } }
        set { lock.withLock { _messagesDelay = newValue } }
    }
    private var _messagesDelay: Duration = .zero
    /// When set, the newest-page `getMessages` throws this instead of returning `messages`.
    var messagesError: Error? {
        get { lock.withLock { _messagesError } }
        set { lock.withLock { _messagesError = newValue } }
    }
    private var _messagesError: Error?

    func getMessage(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, viewMode: ConversationViewMode) async throws -> ConversationMessage? {
        lock.withLock { _singleMessageQueries.append(messageID) }
        if singleMessageDelay > .zero { try? await Task.sleep(for: singleMessageDelay) }
        if let error = singleMessageError { throw error }
        return singleMessages[messageID]
    }

    func getMessages(owner: KeyPair, conversationID: ConversationID, before: MessageID?) async throws -> [ConversationMessage] {
        guard let before else {
            lock.withLock { _latestPageQueries.append(conversationID) }
            if messagesDelay > .zero { try? await Task.sleep(for: messagesDelay) }
            if let error = messagesError { throw error }
            return messages
        }
        lock.withLock { _olderQueries.append(before) }
        if let error = olderError { throw error }
        if let history = olderHistory {
            return Array(history.filter { $0.id.value < before.value }.sorted { $0.id.value < $1.id.value }.suffix(50))
        }
        return olderMessages
    }

    func sendMessage(owner: KeyPair, conversationID: ConversationID, text: String, repliedTo: MessageID?, linkPreview: MessageLinkPreview?, clientMessageID: UUID, mayGo: SendMayGo?) async throws -> ConversationMessage {
        let held = lock.withLock {
            _sent.append(Sent(conversationID: conversationID, text: text, repliedTo: repliedTo, linkPreview: linkPreview))
            _sentClientIDs.append(clientMessageID)
            return _sendHeld
        }
        if held {
            await withCheckedContinuation { continuation in
                let parked = lock.withLock { () -> Bool in
                    guard _sendHeld else { return false }
                    _sendGateWaiters.append(continuation)
                    return true
                }
                if !parked { continuation.resume() }
            }
        }
        // Checked after the hold, where the real client checks it after the seal wait.
        if let mayGo, !(await mayGo()) {
            lock.withLock { _stoppedSends.append(clientMessageID) }
            throw SendStoppedBeforeRPC()
        }
        if let error = sendError { throw error }
        return sendResult ?? ConversationMessage(
            id: MessageID(value: 1), senderID: nil, content: .text(text),
            date: Date(timeIntervalSince1970: 0), unreadSeq: 0, repliedTo: repliedTo, linkPreview: linkPreview
        )
    }

    func openingSeal(owner: KeyPair, conversationID: ConversationID) async -> ChatSeal? {
        nil
    }

    func sendPaymentRequestMessage(owner: KeyPair, conversationID: ConversationID, paymentRequestID id: PaymentRequestID, clientMessageID: UUID) async throws -> ConversationMessage {
        lock.withLock { _sentClientIDs.append(clientMessageID) }
        if let error = sendError { throw error }
        return sendResult ?? ConversationMessage(
            id: MessageID(value: 1), senderID: nil, content: .widget(.paymentRequest(id)),
            date: Date(timeIntervalSince1970: 0), unreadSeq: 0
        )
    }

    func photoSeal(owner: KeyPair, conversationID: ConversationID) async throws -> ChatSeal? {
        photoSealResult
    }

    func sendMediaMessage(owner: KeyPair, conversationID: ConversationID, photo: UploadedPhoto, caption: String?, repliedTo: MessageID?, clientMessageID: UUID, mayGo: SendMayGo?) async throws -> ConversationMessage {
        if let mayGo, !(await mayGo()) {
            lock.withLock { _stoppedSends.append(clientMessageID) }
            throw SendStoppedBeforeRPC()
        }
        let blobID = photo.blobID
        let sealed: SealedPhoto?
        switch photo {
        case .plain:              sealed = nil
        case .sealed(let photo):  sealed = photo
        }
        let (count, error) = lock.withLock {
            _sentMedia.append(SentMedia(conversationID: conversationID, blobID: blobID, caption: caption, repliedTo: repliedTo, clientMessageID: clientMessageID, sealed: sealed))
            return (_sentMedia.count, _mediaSendError)
        }
        if let error { throw error }
        return ConversationMessage(
            id: MessageID(value: 100 + UInt64(count)), senderID: nil,
            content: .media([MediaAttachment(blobID: blobID, width: 4, height: 3, blurhash: nil)], caption: caption),
            date: Date(timeIntervalSince1970: 0), unreadSeq: 0, repliedTo: repliedTo
        )
    }

    func editMessage(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, text: String, repliedTo: MessageID?, linkPreview: MessageLinkPreview?, expectedEventSequence: UInt64) async throws -> MessageMutation {
        lock.withLock {
            _edited.append(Edited(conversationID: conversationID, messageID: messageID, text: text, repliedTo: repliedTo, linkPreview: linkPreview, expectedEventSequence: expectedEventSequence))
        }
        if let editError { throw editError }
        guard let editResult else { throw ErrorEditMessage.unknown }
        return editResult
    }

    func editCaption(owner: KeyPair, conversationID: ConversationID, photo: ConversationMessage, caption: String, expectedEventSequence: UInt64) async throws -> MessageMutation {
        lock.withLock {
            _edited.append(Edited(conversationID: conversationID, messageID: photo.id, text: caption, repliedTo: photo.repliedTo, expectedEventSequence: expectedEventSequence, isCaption: true))
        }
        if let editError { throw editError }
        guard let editResult else { throw ErrorEditMessage.unknown }
        return editResult
    }

    func addReaction(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, emoji: String) async throws -> EmojiReaction {
        try await react(Reacted(op: .add, messageID: messageID, emoji: emoji))
    }

    func removeReaction(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, emoji: String) async throws -> EmojiReaction {
        try await react(Reacted(op: .remove, messageID: messageID, emoji: emoji))
    }

    private func react(_ call: Reacted) async throws -> EmojiReaction {
        let handler = lock.withLock {
            _reacted.append(call)
            return _reactionHandler
        }
        guard let handler else { throw ErrorAddReaction.transportFailure }
        return try await handler(call)
    }

    func getReactors(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, emoji: String, pageSize: Int, pagingToken: Data?) async throws -> ReactorPage {
        ReactorPage(reactors: [], nextPageToken: nil, version: 0)
    }

    func getReactionSummaries(owner: KeyPair, conversationID: ConversationID, messageIDs: [MessageID]) async throws -> [MessageID: ReactionState] {
        lock.withLock {
            _reactionSummaryRequests.append(messageIDs)
            return _reactionSummaries.filter { messageIDs.contains($0.key) }
        }
    }

    func getCashMessageReturnStatus(owner: KeyPair, conversationID: ConversationID, messageID: MessageID) async throws -> CashReturnStatus {
        throw ErrorGetCashMessageReturnStatus.transportFailure
    }

    func deleteMessage(owner: KeyPair, conversationID: ConversationID, messageID: MessageID, expectedEventSequence: UInt64) async throws -> MessageMutation {
        lock.withLock {
            _deleted.append(Deleted(conversationID: conversationID, messageID: messageID, expectedEventSequence: expectedEventSequence))
        }
        if let deleteError { throw deleteError }
        guard let deleteResult else { throw ErrorDeleteMessage.unknown }
        return deleteResult
    }

    func getDelta(
        owner: KeyPair,
        conversationID: ConversationID,
        afterSequence: UInt64,
        onBatch: @MainActor @Sendable @escaping (_ messages: [ConversationMessage], _ checkpoint: UInt64?) -> Void
    ) async throws -> UInt64 {
        let held = lock.withLock {
            _deltaAfterSequences.append(afterSequence)
            return _deltaHeld
        }
        if held {
            await withCheckedContinuation { continuation in
                let parked = lock.withLock { () -> Bool in
                    guard _deltaHeld else { return false }
                    _deltaGateWaiters.append(continuation)
                    return true
                }
                if !parked { continuation.resume() }
            }
        }
        let (batches, head, error) = lock.withLock { (_deltaBatches, _deltaHead, _deltaError) }
        for batch in batches {
            await MainActor.run { onBatch(batch.messages, batch.checkpoint) }
        }
        if let error { throw error }
        return head
    }

    /// The page `getPinnedMessages` answers with; an empty page at version 0 by default.
    var pinsPage: ConversationPinsPage {
        get { lock.withLock { _pinsPage } }
        set { lock.withLock { _pinsPage = newValue } }
    }
    private var _pinsPage = ConversationPinsPage(pins: [], summary: nil, pagingToken: Data(), hasMore: false)

    /// When set, `pinMessage` throws this instead of answering.
    var pinError: Error? {
        get { lock.withLock { _pinError } }
        set { lock.withLock { _pinError = newValue } }
    }
    private var _pinError: Error?

    /// The summary `pinMessage` and `unpinMessage` answer with.
    var pinSummaryResponse: ConversationPinSummary {
        get { lock.withLock { _pinSummaryResponse } }
        set { lock.withLock { _pinSummaryResponse = newValue } }
    }
    private var _pinSummaryResponse = ConversationPinSummary(latest: nil, count: 0, version: 0)

    /// Every pin and unpin call, in order.
    var pinCalls: [(pin: Bool, messageID: MessageID)] { lock.withLock { _pinCalls } }
    private var _pinCalls: [(pin: Bool, messageID: MessageID)] = []

    /// How many times `getPinnedMessages` was called.
    var pinnedFetchCount: Int { lock.withLock { _pinnedFetchCount } }
    private var _pinnedFetchCount = 0

    func pinMessage(owner: KeyPair, conversationID: ConversationID, messageID: MessageID) async throws -> ConversationPinSummary {
        try lock.withLock {
            _pinCalls.append((true, messageID))
            if let _pinError { throw _pinError }
            return _pinSummaryResponse
        }
    }

    func unpinMessage(owner: KeyPair, conversationID: ConversationID, messageID: MessageID) async throws -> ConversationPinSummary {
        lock.withLock {
            _pinCalls.append((false, messageID))
            return _pinSummaryResponse
        }
    }

    func getPinnedMessages(owner: KeyPair, conversationID: ConversationID, pagingToken: Data?) async throws -> ConversationPinsPage {
        lock.withLock {
            _pinnedFetchCount += 1
            return _pinsPage
        }
    }

    func markRead(owner: KeyPair, conversationID: ConversationID, messageID: MessageID) async throws {
        lock.withLock { _markedRead.append(messageID) }
        await awaitPointerGate(.single)
        if let error = markReadError { throw error }
    }

    func advancePointers(owner: KeyPair, advances: [PointerAdvance]) async throws -> [Result<Void, ErrorAdvancePointer>] {
        lock.withLock { _pointerBatches.append(advances) }
        await awaitPointerGate(.batch)
        let (error, failing) = lock.withLock { (_pointerBatchError, _failingPointerAdvances) }
        if let error { throw error }
        return advances.map { advance in
            failing[advance.conversationID].map { .failure($0) } ?? .success(())
        }
    }

    func notifyIsTyping(owner: KeyPair, conversationID: ConversationID, state: TypingState) async throws {
        lock.withLock { _typingCallsBegun += 1 }
        await awaitTypingGate(for: state)
        lock.withLock { _typingCalls.append(TypingCall(conversationID: conversationID, state: state)) }
    }

    // MARK: - ConversationEventStreaming

    func subscribeConversationStream(owner: KeyPair) async -> (events: AsyncStream<ConversationStreamEvent>, connectionState: AsyncStream<EventStreamConnectionState>) {
        let (events, eventContinuation) = AsyncStream<ConversationStreamEvent>.makeStream()
        let (state, stateContinuation) = AsyncStream<EventStreamConnectionState>.makeStream()
        lock.withLock {
            _streamContinuation = eventContinuation
            _connectionStateContinuation = stateContinuation
        }
        return (events, state)
    }

    func ensureConversationStreamConnected() { lock.withLock { _didEnsure = true } }
    func closeConversationStream() { lock.withLock { _didClose = true } }
    func isConversationStreamLikelyHealthy() async -> Bool { lock.withLock { _streamIsHealthy } }
    func setConversationStreamFollowsArchive(_ follow: Bool) async { lock.withLock { _follows.append(follow) } }
}

/// One ARCHIVED-folder feed read, as ``MockConversations/archivedFeedCalls`` records it.
enum ConversationFolderRead: Equatable {
    case dm(ConversationType)
    case group
}

@MainActor
final class MockDMContactNaming: DMContactNaming {

    var names: [ConversationID: String] = [:]

    func contactDisplayName(forDMChat conversationID: ConversationID) -> String? {
        names[conversationID]
    }
}
