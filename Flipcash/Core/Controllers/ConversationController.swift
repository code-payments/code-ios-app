//
//  ConversationController.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import os
import SwiftUI
import FlipcashCore
import FlipcashStore
import FlipcashUI

nonisolated private let logger = Logger(label: "flipcash.conversation-controller")

/// Resolves a DM chat to the synced contact's address-book display name.
@MainActor
protocol DMContactNaming: AnyObject {
    /// Returns nil when no synced contact carries that DM chat ID.
    func contactDisplayName(forDMChat conversationID: ConversationID) -> String?
}

/// Posts a message the caller can't let the user retry, such as a cash link voided after a failure.
@MainActor
protocol ChatMessagePosting: AnyObject {
    /// Returns whether the server accepted the message.
    func postOnce(_ text: String, to conversationID: ConversationID) async -> Bool
}

/// Session-scoped owner of the DM conversation feed and the single per-user
/// event stream. Holds state in a pure `ConversationStore`, applies live
/// `ConversationStreamEvent`s, and resolves counterpart display names.
///
/// Depends on capability protocols (not a concrete client) so it is unit-testable
/// with injected mocks. Inject into views via `@Environment(ConversationController.self)`.
@MainActor
@Observable
final class ConversationController {

    /// DM conversations, most-recent activity first.
    var conversations: [Conversation] { store.conversations }

    /// The private groups the signed-in user created, archived and muted ones included.
    var hostedPrivateGroupIDs: [ConversationID] {
        store.conversations
            .filter { $0.isPrivate && $0.creator == selfUserID }
            .map(\.id)
    }
    private(set) var isLoadingFeed = false

    /// Whether the feed's contents are known: seeded from a non-empty cache, or answered by the
    /// server once. Until then an empty feed means not yet loaded, not no chats.
    private(set) var hasResolvedFeed = false

    /// The `stableID` of a just-sent optimistic message whose receipt is currently held back so it can
    /// cross-fade onto a settled bubble; the transcript mapping suppresses that row's receipt while set.
    var settlingSendID: String? { receiptSettle.settlingID }

    /// The conversation with this ID, if the feed currently holds it.
    func conversation(withID id: ConversationID) -> Conversation? {
        store.conversation(withID: id)
    }

    /// The visible feed, excluding hidden (blocked-counterpart) conversations.
    var visibleConversations: [Conversation] { conversations.filter { !$0.isHidden } }

    /// DM conversations of `type`, most-recent activity first, excluding hidden conversations.
    func conversations(of type: ConversationType) -> [Conversation] {
        conversations.filter { $0.type == type && !$0.isHidden }
    }

    /// Reconciles every conversation's hidden flag against the authoritative
    /// blocklist so a blocked counterpart's chat drops from the feed and an
    /// unblocked one returns; re-run after each feed load and on any blocklist change.
    func reconcileHidden() {
        // Until a rebuilt cache's first refresh lands, the list holds only blocks made since, so it
        // can't clear a flag the server sent; un-hiding here would persist into the kept row.
        let mayUnhide = !awaitingBlocklist
        let blocked = blockedUserIDs()
        for conversation in store.conversations {
            // `counterpart(excluding:)` picks an arbitrary member of a group, so one blocked member
            // would hide the whole chat from the feed — and this runs after every DM feed load, so a
            // group the feed never touched would vanish. Blocking is a DM relationship.
            guard conversation.type != .group else {
                if conversation.isHidden && mayUnhide { store.setHidden(false, in: conversation.id) }
                continue
            }
            let hidden = conversation.counterpart(excluding: selfUserID)?.userID.map(blocked.contains) ?? false
            if conversation.isHidden != hidden && (hidden || mayUnhide) {
                store.setHidden(hidden, in: conversation.id)
                // Blocking someone drops the draft aimed at them along with their chat.
                if hidden { chatDrafts?.remove(for: conversation.id) }
            }
        }
    }

    /// Takes the hidden set from `blocklist` and reconciles now and on each of its changes; with
    /// `blocklistRebuilt`, reconciles only hide chats until the list's first successful refresh.
    func followBlocklist(_ blocklist: BlocklistController, blocklistRebuilt: Bool) {
        blockedUserIDs = { [weak blocklist] in
            Set((blocklist?.blockedUsers ?? []).map(\.userID))
        }
        awaitingBlocklist = blocklistRebuilt && !blocklist.hasRefreshed
        blocklist.onBlocklistChanged = { [weak self, weak blocklist] in
            if blocklist?.hasRefreshed == true { self?.awaitingBlocklist = false }
            self?.reconcileHidden()
        }
        reconcileHidden()
    }

    /// The Chats tab's source rows before archive is applied: tip DMs and joined groups. Already
    /// without hidden conversations, so everything downstream inherits that exclusion.
    private var chatListSource: [Conversation] {
        ChatListSelection.source(from: conversations, isMember: { store.isMember(of: $0) })
    }

    /// The one place `Conversation` becomes the list rules' input. The list, the chips, the Archived
    /// row and the tab badge all read this, so none can disagree about which chats count.
    var chatListProjection: ChatListProjection<ConversationID> {
        // Reading the tracked pending writes here, with the store's viewer states below, is what
        // makes archiving re-render the list.
        let pending = chatArchive?.pending ?? [:]
        // Same for the marks: reading the tracked set re-renders rows, chips and the badge.
        let marked = chatMarkedUnread?.markedIDs ?? []
        let entries = chatListSource.map { conversation in
            ChatListEntry(
                id: conversation.id,
                type: conversation.type,
                lastActivity: conversation.lastActivity,
                isArchived: pending[conversation.id] ?? conversation.viewerState?.isArchived ?? false,
                isMuted: conversation.isMuted(at: .now),
                isHidden: conversation.isHidden,
                unread: chatListUnread(for: conversation, isMarked: marked.contains(conversation.id)),
                joinRequests: chatListJoinRequests(for: conversation.id)
            )
        }
        return ChatListProjection.project(entries)
    }

    /// The people waiting to join `conversationID`, newest first; empty for a chat the user doesn't host.
    func joinRequests(for conversationID: ConversationID) -> [LobbyMember] {
        hostedLobbies?.requests(for: conversationID) ?? []
    }

    /// The join requests a chat's row and list position reflect.
    func chatListJoinRequests(for conversationID: ConversationID) -> ChatListJoinRequests {
        let requests = joinRequests(for: conversationID)
        guard !requests.isEmpty else { return .none }
        return ChatListJoinRequests(count: requests.count, newestEnteredAt: requests.compactMap(\.enteredAt).max())
    }

    /// The unread state the list rules see for `conversation`, mark included.
    func chatListUnread(for conversation: Conversation) -> ChatListUnread {
        chatListUnread(for: conversation, isMarked: isMarkedUnread(conversation.id))
    }

    /// A marked chat with nothing unread is the no-count unread state; a known count wins over the mark.
    private func chatListUnread(for conversation: Conversation, isMarked: Bool) -> ChatListUnread {
        guard hasUnreadMessages(conversation) else { return isMarked ? .unknown : .count(0) }
        return unreadCount(for: conversation).map(ChatListUnread.count) ?? .unknown
    }

    private func conversations(for ids: [ConversationID]) -> [Conversation] {
        let byID = Dictionary(chatListSource.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        return ids.compactMap { byID[$0] }
    }

    /// The chats the Chats tab lists, newest activity first: tip DMs and joined groups, minus
    /// archived ones (rule 1).
    var chatListConversations: [Conversation] {
        conversations(for: chatListProjection.main)
    }

    /// Archived chats, newest activity first. Hidden chats are excluded here too.
    var archivedConversations: [Conversation] {
        conversations(for: chatListProjection.archived)
    }

    /// Listed and archived chats together, newest activity first: what the Groups list search looks through.
    var searchableConversations: [Conversation] {
        conversations(for: chatListProjection.searchable)
    }

    /// Unread chats among ``chatListConversations``, which is what the tab badge shows.
    var unreadChatListCount: Int {
        chatListProjection.tabBadge
    }

    /// Whether the chat shows as archived: the server's archive state, with a write the server has
    /// not confirmed laid over it.
    func isArchived(_ id: ConversationID) -> Bool {
        chatArchive?.pending[id] ?? conversation(withID: id)?.viewerState?.isArchived ?? false
    }

    private func isArchived(_ conversation: Conversation) -> Bool {
        chatArchive?.pending[conversation.id] ?? conversation.viewerState?.isArchived ?? false
    }

    /// Archives the chat. It shows as archived at once, and `ArchiveChat` is sent; see
    /// ``requestArchive(_:for:)``. No event ever calls this except the user (rule 4).
    func archive(_ id: ConversationID) {
        requestArchive(true, for: id)
    }

    /// Unarchives the chat, as ``archive(_:)`` archives it.
    func unarchive(_ id: ConversationID) {
        requestArchive(false, for: id)
    }

    /// Archives every chat in `ids`.
    func archive(_ ids: [ConversationID]) {
        ids.forEach(archive)
    }

    /// Unarchives every chat in `ids`.
    func unarchive(_ ids: [ConversationID]) {
        ids.forEach(unarchive)
    }

    // MARK: - Mark unread

    /// Whether the user marked the chat unread on this device.
    func isMarkedUnread(_ id: ConversationID) -> Bool {
        chatMarkedUnread?.markedIDs.contains(id) ?? false
    }

    /// Unread messages or a mark: what decides between Mark as Read and Mark as Unread. A pending
    /// join request doesn't count; it is not something reading the chat clears.
    func isUnread(_ conversation: Conversation) -> Bool {
        hasUnreadMessages(conversation) || isMarkedUnread(conversation.id)
    }

    /// The read action a chat's swipe, menu and selection offer; nil for a chat the user hasn't
    /// joined, such as one still in Requests, which can't be marked.
    func readAction(for conversation: Conversation) -> ChatReadAction? {
        guard !ChatListSelection.source(from: [conversation], isMember: store.isMember(of:)).isEmpty else { return nil }
        return isUnread(conversation) ? .markRead : .markUnread
    }

    /// Runs `action` on one chat, and reports it when it is the action the chat offers.
    func perform(_ action: ChatReadAction, on id: ConversationID, source: ChatReadSource) {
        if let conversation = conversation(withID: id), readAction(for: conversation) == action {
            switch action {
            case .markRead:   Analytics.chatMarkedRead(chatType: conversation.type, source: source)
            case .markUnread: Analytics.chatMarkedUnread(chatType: conversation.type, source: source)
            }
        }
        switch action {
        case .markRead:   markRead(id, source: source)
        case .markUnread: markUnread(id, source: source)
        }
    }

    /// Marks the chat unread on this device. Sends nothing.
    func markUnread(_ id: ConversationID, source: ChatReadSource) {
        guard let conversation = conversation(withID: id), readAction(for: conversation) != nil else { return }
        chatMarkedUnread?.mark(id)
    }

    /// Clears the mark and advances READ to the newest message, the same call opening the chat makes,
    /// and clears the chat's delivered pushes. Other members see the receipt. A chat with nothing
    /// unread sends nothing.
    func markRead(_ id: ConversationID, source: ChatReadSource) {
        markRead([id])
    }

    /// ``markRead(_:source:)`` for each of `ids`, sending their pointers together and clearing their
    /// delivered pushes in one pass.
    private func markRead(_ ids: [ConversationID]) {
        var moved: [ConversationID] = []
        for id in ids {
            chatMarkedUnread?.clear(id)
            guard let conversation = conversation(withID: id),
                  hasUnreadMessages(conversation),
                  let newest = conversation.lastMessage?.id,
                  canAdvancePointer(id),
                  moveSelfReadPointer(to: newest, in: id)
            else { continue }
            moved.append(id)
        }
        syncReadPointers(in: moved)
        // A push can outlive its unread state, such as one for a chat read on another device.
        clearDeliveredNotifications(Set(ids))
    }

    /// Read All: reads every unread chat in the main list, muted included, and clears every mark
    /// and delivered push there. Archived chats keep theirs. Returns how many chats it read, for
    /// analytics.
    @discardableResult
    func readAllChats() -> Int {
        let unread = chatListConversations.filter(isUnread)
        markRead(unread.map(\.id))
        Analytics.chatsReadAll(count: unread.count)
        return unread.count
    }

    /// The select-mode read capsule: reads every chat in `ids`, or marks them all, per `toggle`.
    /// Read All with nothing selected goes through ``readAllChats()`` after its confirmation instead.
    /// Sends one read event per selected chat, whatever that chat's own state was.
    func apply(_ toggle: ChatSelectionReadToggle, to ids: [ConversationID]) {
        let types = ids.compactMap(conversation(withID:)).map(\.type)
        switch toggle {
        case .readAll:
            return
        case .read:
            types.forEach { Analytics.chatMarkedRead(chatType: $0, source: .selection) }
            markRead(ids)
        case .unread:
            types.forEach { Analytics.chatMarkedUnread(chatType: $0, source: .selection) }
            ids.forEach { markUnread($0, source: .selection) }
        }
    }

    /// The read capsule for a selection of `ids`.
    func readToggle(for ids: [ConversationID]) -> ChatSelectionReadToggle {
        ChatSelectionReadToggle(selectedUnread: ids.compactMap(conversation(withID:)).map(isUnread))
    }

    /// The mute capsule for a selection of `ids`.
    func muteToggle(for ids: [ConversationID]) -> ChatSelectionMute {
        ChatSelectionMute(selectedMuted: ids.map { isMuted(conversationID: $0) })
    }

    /// Whether Read All has anything to do.
    var hasUnreadInChatList: Bool {
        chatListConversations.contains(where: isUnread)
    }

    /// Called as a chat opens: opening it is reading it, so the mark goes.
    func chatOpened(_ id: ConversationID) {
        chatMarkedUnread?.clear(id)
    }

    /// Whether `conversation` holds a message that is unread for the viewer. A share payment is
    /// unread only for the member it paid, so one to someone else is looked past.
    func hasUnreadMessages(_ conversation: Conversation) -> Bool {
        conversation.hasUnread(for: selfUserID, countedThrough: newestCountingAsUnread(in: conversation))
    }

    /// The unread count a conversation row shows; nil when the chat is unread but its READ
    /// watermark's message is neither stored nor fetched yet. See
    /// ``Conversation/unreadCount(for:countedThrough:uncounted:unreadSeqAt:)`` and
    /// ``resolveUnreadCount(for:)``.
    func unreadCount(for conversation: Conversation) -> Int? {
        let newest = newestCountingAsUnread(in: conversation)
        return conversation.unreadCount(
            for: selfUserID,
            countedThrough: newest,
            uncounted: sharePaymentsToOthers(in: conversation, through: newest)
        ) { pointer in
            storedUnreadSeq(of: pointer, in: conversation.id)
                ?? watermarkStamps.stamp(for: .init(conversationID: conversation.id, messageID: pointer))
        }
    }

    /// The newest message that can be unread for the viewer: the chat's latest, or the newest
    /// stored one under it when the latest is a share payment to someone else.
    private func newestCountingAsUnread(in conversation: Conversation) -> ConversationMessage? {
        guard let latest = conversation.lastMessage else { return nil }
        if latest.countsAsUnread(for: selfUserID) { return latest }
        let revision = messageRevision   // observe: the message under the payment can land after the row draws
        return try? unreadReads.newest(in: conversation.id, revision: revision) {
            try database.newestMessageCountingAsUnread(conversationID: conversation.id, for: selfUserID)
        }
    }

    /// The stored share payments to someone else between the viewer's READ watermark and `newest`.
    /// Only a group holds any, so a DM skips the read.
    private func sharePaymentsToOthers(in conversation: Conversation, through newest: ConversationMessage?) -> Int {
        guard conversation.type == .group, let newest else { return 0 }
        let revision = messageRevision
        let after = conversation.selfReadPointer(for: selfUserID) ?? MessageID(value: 0)
        let range = UnreadReadMemo.Range(conversationID: conversation.id, after: after, through: newest.id)
        return (try? unreadReads.sharePaymentsToOthers(over: range, revision: revision) {
            try database.sharePaymentsToOthersCount(
                conversationID: conversation.id, after: after, through: newest.id, for: selfUserID
            )
        }) ?? 0
    }

    /// Fetches the READ watermark's message when ``unreadCount(for:)`` can't be known without it,
    /// so the row's count fills in. A no-op for a chat whose count is already known.
    func resolveUnreadCount(for conversation: Conversation) async {
        guard let pointer = watermarkToFetch(in: conversation) else { return }
        do {
            try await watermarkStamps.resolve(.init(conversationID: conversation.id, messageID: pointer)) {
                try await messaging.getMessage(owner: owner, conversationID: conversation.id, messageID: pointer)
            }
        } catch {
            logger.error("Failed to fetch the READ watermark's message", metadata: [
                "conversationID": "\(conversation.id)",
                "messageID": "\(pointer.value)",
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Failed to fetch the READ watermark's message")
        }
    }

    /// The READ watermark whose message the count of `conversation` still has to fetch: the chat is
    /// unread, its pointer carries no `unreadSeq`, and the message is neither stored nor fetched.
    private func watermarkToFetch(in conversation: Conversation) -> MessageID? {
        guard let pointer = conversation.watermarkNeedingStamp(for: selfUserID, countedThrough: newestCountingAsUnread(in: conversation)),
              watermarkStamps.stamp(for: .init(conversationID: conversation.id, messageID: pointer)) == nil,
              storedUnreadSeq(of: pointer, in: conversation.id) == nil
        else { return nil }
        return pointer
    }

    /// The `unreadSeq` of a message this device stores.
    private func storedUnreadSeq(of messageID: MessageID, in conversationID: ConversationID) -> UInt64? {
        let revision = messageRevision   // observe: the watermark's message can land after the row draws
        let key = ReadWatermarkStamps.Key(conversationID: conversationID, messageID: messageID)
        return try? unreadReads.storedUnreadSeq(of: key, revision: revision) {
            try database.message(id: messageID, conversationID: conversationID)?.unreadSeq
        }
    }

    /// The conversation for an id, hydrating it from the server when the feed
    /// doesn't hold it yet — the same fetch + apply + persist path stream
    /// events use, so the caller's screen finds the chat populated. Returns
    /// nil when the server doesn't know the chat either.
    ///
    /// A group held but not joined, such as one left, has its rules refreshed: the stream doesn't
    /// carry a non-member's rule changes, and a rejoin has to be weighed against the rules as they
    /// are now.
    func hydratedConversation(withID conversationID: ConversationID) async -> Conversation? {
        if let conversation = conversation(withID: conversationID) {
            guard !store.isMember(of: conversation) else { return conversation }
            await refreshRules(of: conversationID)
            return self.conversation(withID: conversationID)
        }
        do {
            let conversation = try await fetching.getChat(owner: owner, conversationID: conversationID)
            hold(conversation)
            return conversation
        } catch {
            logger.error("Failed to hydrate conversation on demand", metadata: [
                "conversationID": "\(conversationID)",
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Failed to hydrate conversation on demand")
            return nil
        }
    }

    /// Replaces a held chat's rules with the server's. Best-effort: on failure the held rules stand,
    /// and the server weighs the join against its own.
    private func refreshRules(of conversationID: ConversationID) async {
        guard let fetched = try? await fetching.getChat(owner: owner, conversationID: conversationID),
              let rules = fetched.rules else { return }
        store.applyRulesChanged(rules, in: conversationID)
        persistConversation(conversationID)
    }

    /// Holds a conversation fetched elsewhere, so a screen opened on it finds it populated. When the
    /// store already has the chat its copy is the fresher one, and only a cover it lacks is taken.
    func hold(_ conversation: Conversation) {
        if let stored = self.conversation(withID: conversation.id) {
            if stored.coverPicture == nil, let cover = conversation.coverPicture {
                applyCover(cover, to: conversation.id)
            }
            return
        }
        store.apply(.metadataRefresh(conversation))
        // The server copy, not the store's: the store drops a tombstone preview, and the
        // database wants the row so the repair below can tell the newest message was deleted.
        persistConversation(conversation)
        refreshFeedPreview(for: conversation.id)
    }

    /// Fetches the cover of a stored group whose copy has none. The feed's list rows leave the cover
    /// out, so a joined group holds one only after a full `GetChat`. A failed fetch leaves it unset.
    func fillCoverPicture(for conversationID: ConversationID) async {
        guard let stored = conversation(withID: conversationID), stored.coverPicture == nil,
              let fetched = try? await fetching.getChat(owner: owner, conversationID: conversationID),
              let cover = fetched.coverPicture else {
            return
        }
        applyCover(cover, to: conversationID)
    }

    /// Confirms the current viewer can share a sealed invite without relying on the cached permissions refresh.
    func confirmInviteHost(for id: ConversationID) async -> Bool {
        guard let fresh = try? await fetching.getChat(owner: owner, conversationID: id),
              fresh.id == id, fresh.isPrivate, fresh.creator == selfUserID, fresh.canInvite,
              fresh.members.contains(where: { $0.userID == selfUserID }) else { return false }
        return groupInfoAccess(for: id) == .host
    }

    /// Re-reads the viewer's permissions for a stored chat. The row keeps the state it was saved with
    /// and the stream only carries version changes, so a chat saved before the moderation permissions
    /// existed would never show its host the Silence and Ban actions. A failed fetch leaves it as is.
    func refreshViewerPermissions(for conversationID: ConversationID) async {
        // The transcript and the profile both ask when opened; one fetch serves a visit that
        // touches both, and a later visit asks again.
        if let last = lastPermissionsRefresh[conversationID], Date.now.timeIntervalSince(last) < 30 {
            return
        }
        lastPermissionsRefresh[conversationID] = .now
        guard conversation(withID: conversationID) != nil,
              let fetched = try? await fetching.getChat(owner: owner, conversationID: conversationID),
              let viewerState = fetched.viewerState else {
            return
        }
        if store.refreshViewerPermissions(from: viewerState, in: conversationID) {
            persistConversation(conversationID)
        }
    }

    private func applyCover(_ cover: ProfilePicture, to conversationID: ConversationID) {
        _ = store.apply(.coverPictureChanged(conversationID: conversationID, coverPicture: cover))
        persistConversation(conversationID)
    }

    /// Each group as the server answers it in full, keyed by id. A featured list's rows omit the
    /// cover; these carry it. Fetched in parallel, and a failed fetch leaves its group out.
    func fullConversations(for groups: [Conversation]) async -> [ConversationID: Conversation] {
        await withTaskGroup(of: Conversation?.self) { taskGroup in
            for group in groups {
                taskGroup.addTask { [fetching, owner] in
                    try? await fetching.getChat(owner: owner, conversationID: group.id)
                }
            }
            var full: [ConversationID: Conversation] = [:]
            for await conversation in taskGroup {
                if let conversation { full[conversation.id] = conversation }
            }
            return full
        }
    }

    /// The signed-in user, used to tell own messages from the counterpart's.
    let selfUserID: UserID

    /// The conversation currently on screen, set by `ConversationScreen` while
    /// it's visible and cleared when it leaves. Read by the push delegate to
    /// suppress foreground banners for the open chat; never drives a view, so
    /// it's excluded from observation.
    @ObservationIgnored var visibleConversationID: ConversationID? {
        didSet {
            updateArchiveFollow()
            chatCashBills?.chatBecameVisible(visibleConversationID)
        }
    }

    /// Whether the Archived screen is on screen, set by it while visible. With
    /// ``visibleConversationID`` it decides whether the stream follows archived groups.
    var isArchiveScreenVisible: Bool {
        get { archiveFollow.isArchiveScreenVisible }
        set { archiveFollow.isArchiveScreenVisible = newValue }
    }

    /// Raises the in-app pill for reactions on the user's own messages; wired at session setup.
    @ObservationIgnored var reactionAlerts: ReactionAlertController?

    /// Shows the received bill when cash to the user lands live in the open chat; wired at session setup.
    @ObservationIgnored var chatCashBills: ChatCashBillController?

    /// Downloads a photo that arrives live, so its bubble draws from the cache; wired at session setup.
    @ObservationIgnored var photoPrefetcher: ChatPhotoPrefetcher?

    var store: ConversationStore

    /// The current blocklist (wired to `BlocklistController`), used to reconcile
    /// which conversations are hidden from the feed.
    @ObservationIgnored var blockedUserIDs: () -> Set<UserID> = { [] }

    /// Removes these chats' delivered pushes from Notification Center — wired to
    /// ``PushController/clearDeliveredNotifications(for:)`` at session setup.
    @ObservationIgnored var clearDeliveredNotifications: (Set<ConversationID>) -> Void = { _ in }

    /// Set while the blocklist cache was rebuilt empty and hasn't been refreshed since, so a
    /// reconcile can hide chats but leaves every hidden flag the server and the store set.
    @ObservationIgnored private var awaitingBlocklist = false

    /// A conversation's participation rules weighed against the signed-in user — wired to
    /// ``conversationGate(session:rules:rates:)`` at session setup. The default gates nothing,
    /// which is right for every DM and for a group with no rules.
    @ObservationIgnored var gateConversation: (Conversation) -> ConversationGate = { _ in .open }

    /// Whether the transcript for `conversationID` is worth a round trip: the same line the screen's
    /// blur draws, so nothing is fetched that the screen would cover and nothing it shows goes
    /// unfetched. `GetMessages` and `GetDelta` answer `DENIED` to anyone the gate obscures — a
    /// viewer short of the listener rules, and a non-member of a group that states none. A
    /// conversation the feed doesn't hold yet is assumed readable: its rules aren't known, and
    /// refusing to fetch would leave it permanently empty.
    private func canRead(_ conversationID: ConversationID) -> Bool {
        guard let conversation = conversation(withID: conversationID) else { return true }
        let presentation = conversationGatePresentation(
            gateConversation(conversation),
            isMember: store.isMember(of: conversation)
        )
        return !presentation.obscuresTranscript
    }

    /// Whether the user's read pointer in `conversationID` can move. `AdvancePointer` is a member's
    /// write, so an eligible non-member reads the transcript without marking it read.
    private func canAdvancePointer(_ conversationID: ConversationID) -> Bool {
        guard canRead(conversationID) else { return false }
        guard let conversation = conversation(withID: conversationID) else { return true }
        return store.isMember(of: conversation)
    }

    @ObservationIgnored private let fetching: any ConversationFetching
    @ObservationIgnored private let membership: any ConversationMembership
    @ObservationIgnored private let viewerSettings: any ConversationViewerSettings
    @ObservationIgnored let messaging: any ConversationMessaging
    @ObservationIgnored private let streaming: any ConversationEventStreaming
    @ObservationIgnored private let contactNaming: any DMContactNaming
    @ObservationIgnored let database: Database
    @ObservationIgnored let owner: KeyPair
    /// When each chat last had its viewer permissions re-read, so a transcript and a profile opened together share one fetch.
    @ObservationIgnored private var lastPermissionsRefresh: [ConversationID: Date] = [:]
    /// The current launch, including the handoff to foreground sync after the first feed load.
    @ObservationIgnored private(set) var startTask: Task<Void, Never>?
    /// The feed load in flight, joined by every caller that arrives before it finishes.
    @ObservationIgnored private var feedLoadTask: Task<Void, Never>?
    /// Whether the app was backgrounded while `feedLoadTask` was in flight. Its requests went out
    /// before suspension, so it answers with what the server held then.
    @ObservationIgnored private var feedLoadInterrupted = false
    /// Which chats' held feed heads a transcript sync may plan against.
    @ObservationIgnored private var heldHeads = HeldHeadTrust()
    /// The held-head generation when `start()` began the launch, kept until the launch finishes.
    @ObservationIgnored private var launchHeadGeneration: UInt64?
    /// Whether `prepareForForeground()` already re-read the store for this return to the foreground,
    /// so `handleForeground()` doesn't read it a second time.
    @ObservationIgnored private var reloadedForForeground = false
    /// How long a reconcile waits for the slowest feed, and for unread counts, before applying what landed.
    @ObservationIgnored private let reconcileTiming: FeedReconcileTiming
    /// The transcript fetches waiting to run, shared by every feed load.
    @ObservationIgnored private var backfillQueue = BackfillQueue()
    /// The cache read's result, held for `hydrateIfReady()`; set off the main actor.
    @ObservationIgnored private let finishedCache = OSAllocatedUnfairLock<ConversationCache?>(initialState: nil)
    @ObservationIgnored private var hasAppliedCache = false
    @ObservationIgnored private var streamTask: Task<Void, Never>?
    @ObservationIgnored private var connectionStateTask: Task<Void, Never>?
    /// The latest reconnect refetch; each waits for the one before it.
    @ObservationIgnored private var reconnectRefetchTask: Task<Void, Never>?
    /// Whether the event stream has been seen `.live` at least once. The first
    /// `.live` is the initial connection (the feed/transcript are already loaded
    /// by `start()` and the screen), so it's skipped; every `.live` after it is a
    /// reconnect whose missed window needs refetching.
    @ObservationIgnored private var hasSeenStreamLive = false
    @ObservationIgnored private var hydratingConversationIDs: Set<ConversationID> = []
    /// The in-flight `AdvancePointer` send per conversation — see ``syncReadPointer(in:)``.
    @ObservationIgnored private(set) var readPointerSyncTasks: [ConversationID: Task<Void, Never>] = [:]
    /// Conversations with a `GetDelta` catch-up in flight, and whether a trigger arrived during it.
    /// Overlapping triggers (foreground + a near-simultaneous reconnect, or a gap-fill racing a
    /// reconnect) never run side by side, so two streams can't apply checkpoints out of order and
    /// regress the frontier; they fold into one more run once the current one ends.
    @ObservationIgnored private var catchUpInFlight: [ConversationID: CatchUpRun] = [:]
    /// A conversation's in-flight catch-up: whether another run was asked for during it, and the
    /// transcript syncs waiting for it to end.
    private struct CatchUpRun {
        var rerunRequested = false
        var waiters: [CheckedContinuation<Void, Never>] = []
    }
    /// Debounced live-gap catch-ups, one per conversation: a detected gap waits briefly (a late
    /// out-of-order event may close it) before spending a `GetDelta`.
    @ObservationIgnored private var gapCatchUpTasks: [ConversationID: Task<Void, Never>] = [:]
    /// Chats whose pending gap catch-up fills a stream sequence gap, so it may offer a recovered
    /// bill. A catch-up scheduled after a local write failure is not one of these.
    @ObservationIgnored private var gapBillOffers: Set<ConversationID> = []
    /// The observation of the notification extension's store-write signal, held while started.
    @ObservationIgnored private var extensionStoreWriteToken: AnyObject?
    /// The debounced reload a burst of extension store writes coalesces into.
    @ObservationIgnored private var extensionStoreWriteReload: Task<Void, Never>?
    /// Conversations with a newest-page `GetMessages`, or an opening sync's delta, in flight. Read by
    /// the backfill so it doesn't re-fetch what the open chat is already loading; `loadMessages`
    /// itself never short-circuits, because the opening screen awaits the fresh page it returns.
    @ObservationIgnored private var messageLoadsInFlight: Set<ConversationID> = []
    @ObservationIgnored private let receiptSettle: ReceiptSettleGate
    /// Holds the one-time notification ask after a request sent from the creation tray, until its
    /// ticket lands in the chat. Built on first use, since it calls back into the controller.
    @ObservationIgnored private lazy var promptHold = PaymentRequestPromptHold(receiptSettle: receiptSettle) { [weak self] in
        self?.notifyMessageAccepted()
    }
    @ObservationIgnored private let watermarkStamps = ReadWatermarkStamps()
    @ObservationIgnored private let unreadReads = UnreadReadMemo()

    /// The session's chat drafts, wired by `SessionContainer` after construction — the controller
    /// is built before the container has finished assembling, and the tests build it without one.
    /// The session's archive record, wired by `SessionAuthenticator` after construction like
    /// `chatDrafts`; tests attach one only when they exercise archive.
    @ObservationIgnored var chatArchive: ChatArchiveStore?

    /// The chats marked unread on this device, wired by `SessionAuthenticator` like ``chatArchive``.
    @ObservationIgnored var chatMarkedUnread: (any ChatMarkedUnreadStore)?
    @ObservationIgnored var lobbyRequests: LobbyRequests? {
        didSet {
            oldValue?.onCancel = nil
            lobbyRequests?.onCancel = { [weak self] conversationID in
                self?.clearLobbyState(for: conversationID)
            }
        }
    }
    /// Private groups with an invite-link `JoinChat` RPC currently in flight, so a concurrent
    /// roster/feed/refresh admission does not consume the pending lobby request or emit an
    /// approved join before the invite join settles.
    @ObservationIgnored private var inviteJoinsInFlight: Set<ConversationID> = []

    @ObservationIgnored var chatDrafts: ChatDraftStore? {
        didSet { failedSends = chatDrafts.map(FailedSendDrafts.init(store:)) }
    }

    /// Keeps the words of a send that failed — see ``FailedSendDrafts``.
    @ObservationIgnored private var failedSends: FailedSendDrafts?
    /// The session's pending photo sends, wired by `SessionContainer` like ``chatDrafts``; a controller
    /// without one keeps photo sends in memory only.
    @ObservationIgnored var pendingMedia: PendingMediaStore?

    /// Builds the uploader a photo send restored from disk finishes through, wired with
    /// ``pendingMedia``.
    @ObservationIgnored var restoredPhotoUploader: ((ConversationID) -> ChatMediaUploader)?

    /// Whether a pending DM's first photo may still go into a chat, wired at session setup to
    /// ``PendingDMOpener``'s checks. Read before each such photo posts, and around the seal a
    /// restored one uploads with. Unset, none of them posts.
    @ObservationIgnored var sealedDMSendMayGo: ((SealedDMSend, ConversationID) -> Bool)?
    /// Reads what ``sealedDMSendMayGo`` needs and may not hold yet, such as the roster of the
    /// private group that proved the DM, which nothing has read after a cold launch. Awaited before
    /// each of those checks gates a seal or a post; it decides nothing itself.
    @ObservationIgnored var sealedDMProofLoad: (@MainActor (SealedDMSend, ConversationID) async -> Void)?
    /// The photo sends that require a seal, by client id, with who they must still reach.
    @ObservationIgnored private var sealedPhotoSends: [UUID: SealedDMSend] = [:]
    /// The checks a pending DM's first text must still pass where it goes, by client id. Kept until
    /// the text is confirmed by its reply or its echo, so every retry of a failed row runs the same
    /// check.
    @ObservationIgnored private var gatedTextSends: [UUID: SendMayGo] = [:]

    /// Runs after each message send the server accepts, for the first-message push ask (spec B3).
    @ObservationIgnored var messageAccepted: (@MainActor () async -> Void)?

    /// The chip behind each photo send not yet confirmed, keyed by its client id: its local image
    /// draws the pending bubble, and a failed send uploads or posts again through it.
    @ObservationIgnored private var pendingMediaChips: [UUID: ComposerChip] = [:]
    /// The local image of each photo this session sent, newest last and capped, so its bubble keeps
    /// drawing it after confirm instead of falling back to the BlurHash while the server copy loads.
    @ObservationIgnored private var sentMediaImages: [(clientMessageID: UUID, image: UIImage)] = []
    private static let sentMediaImageLimit = 20
    /// The receive-side analytics concern (cumulative counters + received events),
    /// owned by its own unit. Exposed so `SessionContainer` can wire its rate lookup.
    @ObservationIgnored let receipts: ConversationReceiptReporter

    /// The typing-indicator concern, both directions (outgoing driver + incoming typist
    /// tracking), owned by its own unit. Reads chain through `@Observable` tracking.
    /// The typing indicators for the user's conversations.
    private let typing: ConversationTyping
    /// When the event stream follows archived groups.
    private let archiveFollow: ConversationArchiveFollow

    /// The emoji reactions concern: the user's taps, their calls, and the stream's updates.
    let reactions: ConversationReactions

    /// The pinned messages of opened chats: the fetched lists, their updates, and the user's pins.
    let pins: ConversationPins

    /// What first sends to each recipient have done this session: a start, and a payment that opens
    /// the DM, running or ended. Outlives the screens that send them.
    let firstSendAttempts = FirstSendAttempts()

    /// Moves new senders to the front of the mention picker's held suggestions. Set by the session
    /// after init.
    @ObservationIgnored var mentionSearch: ServerMentionSearch?
    /// Keeps the join requests on the user's own private groups live. Set by the session after init.
    @ObservationIgnored var hostedLobbies: HostedLobbies?
    /// Keeps the private-group rosters the user has opened live. Set by the session after init.
    @ObservationIgnored var groupRosters: GroupRosters?
    /// The session's payment request store, which live request updates apply to. Weak: the store reads
    /// this controller for seals. Set by the session after init.
    @ObservationIgnored weak var paymentRequests: PaymentRequests?
    /// Keeps a photo send running for the time iOS allows after the app leaves the screen.
    private let backgroundTasks: any BackgroundTaskAsserting

    init(
        fetching: any ConversationFetching,
        membership: any ConversationMembership,
        viewerSettings: any ConversationViewerSettings,
        messaging: any ConversationMessaging,
        streaming: any ConversationEventStreaming,
        contactNaming: any DMContactNaming,
        database: Database,
        owner: KeyPair,
        selfUserID: UserID,
        typingHeartbeatInterval: Duration = .seconds(3),
        typingTimeout: Duration = .seconds(5),
        incomingTypingExpiry: Duration = .seconds(10),
        typingStoppedLinger: Duration = ConversationTyping.defaultStoppedLinger,
        typingExpiryClock: TypingExpiryClock = .continuous,
        archiveFollowGrace: Duration = .milliseconds(500),
        archiveFollowAckTimeout: Duration = .seconds(5),
        reconcileTiming: FeedReconcileTiming = .launch,
        receipts: ConversationReceiptReporter? = nil,
        receiptSettleDelay: Duration = ReceiptSettleGate.defaultDelay,
        backgroundTasks: any BackgroundTaskAsserting = UIApplicationBackgroundTasks(name: "chat.photo.send")
    ) {
        self.receiptSettle = ReceiptSettleGate(delay: receiptSettleDelay)
        self.reconcileTiming = reconcileTiming
        self.backgroundTasks = backgroundTasks
        self.fetching = fetching
        self.membership = membership
        self.viewerSettings = viewerSettings
        self.messaging = messaging
        self.streaming = streaming
        self.contactNaming = contactNaming
        self.database = database
        self.owner = owner
        self.selfUserID = selfUserID
        self.store = ConversationStore(selfUserID: selfUserID)
        self.receipts = receipts ?? ConversationReceiptReporter(selfUserID: selfUserID)
        self.typing = ConversationTyping(
            messaging: messaging,
            owner: owner,
            selfUserID: selfUserID,
            heartbeatInterval: typingHeartbeatInterval,
            timeout: typingTimeout,
            incomingExpiry: incomingTypingExpiry,
            stoppedLinger: typingStoppedLinger,
            expiryClock: typingExpiryClock
        )
        self.archiveFollow = ConversationArchiveFollow(
            streaming: streaming,
            grace: archiveFollowGrace,
            ackTimeout: archiveFollowAckTimeout
        )
        self.reactions = ConversationReactions(
            messaging: messaging,
            database: database,
            owner: owner,
            selfUserID: selfUserID
        )
        self.pins = ConversationPins(messaging: messaging, owner: owner, selfUserID: selfUserID)
        reactions.didPersist = { [weak self] conversationID, messageIDs in
            self?.noteMessageWrite(.messages(messageIDs, in: conversationID))
        }
        pins.didChange = { [weak self] in self?.bumpMessageRevision() }
        archiveFollow.onUnanswered = { [weak self] in self?.readArchivedGroupsUnanswered() }
    }

    /// Seeds the store from the local cache so the feed, unread state, and
    /// transcripts render without a network round-trip. The merge is
    /// animation-suppressed so on-screen surfaces don't play insertion
    /// transitions for cached history.
    func hydrateFromDatabase() async {
        await hydrateFromDatabase(loading: loadCache(), unlessApplied: false)
    }

    /// Seeds the store from the cache read `start()` began, if that read has already finished. Never
    /// waits on it. Lets a screen that is about to draw take the cache in the same frame, rather than
    /// after the main actor has worked through the rest of launch.
    func hydrateIfReady() {
        guard !hasAppliedCache, let cache = finishedCache.withLock({ $0 }) else { return }
        applyCache(cache)
    }

    private typealias ConversationCache = (conversations: [Conversation], cursors: [ConversationID: UInt64], joinedGroups: Set<ConversationID>)

    /// Starts the cache read off the main actor, so it doesn't wait for the main thread to come free.
    private func loadCache() -> Task<ConversationCache, Error> {
        Task.detached { [database, finishedCache] in
            let cache = try await database.loadConversationCache()
            finishedCache.withLock { $0 = cache }
            return cache
        }
    }

    /// `unlessApplied` skips a cache `hydrateIfReady()` already took, so launch doesn't apply it twice.
    private func hydrateFromDatabase(loading load: Task<ConversationCache, Error>, unlessApplied: Bool) async {
        do {
            let cache = try await load.value
            // A start that stop() cancelled mid-read applies nothing: the session it read for has ended.
            guard !Task.isCancelled else { return }
            if unlessApplied, hasAppliedCache { return }
            applyCache(cache)
        } catch {
            logger.error("Failed to load conversation cache", metadata: ["error": "\(error)"])
            ErrorReporting.captureError(error, reason: "Failed to load conversation cache")
        }
    }

    private func applyCache(_ cache: ConversationCache) {
        hasAppliedCache = true
        withTransaction(Self.transaction(for: .cache)) {
            // Memberships seed ahead of the feed guard: they live in their own table, and a group
            // the user has joined must not sit blurred behind its own gate for as long as the group
            // feed takes to land — or for the whole session, offline.
            store.seedMemberships(cache.joinedGroups)
            guard !cache.conversations.isEmpty else { return }
            store.setFeed(cache.conversations)
            store.seedAppliedCursors(cache.cursors)
        }
        // An empty cache proves nothing — a fresh login has one — so that case waits for the feed.
        if !cache.conversations.isEmpty {
            hasResolvedFeed = true
        }
    }

    // MARK: - Lifecycle

    /// Hydrates from the local cache, opens the event stream, then loads the
    /// feed — in that order so live events aren't lost mid-load. Idempotent.
    func start() {
        guard startTask == nil else { return }
        // The read starts here rather than inside the task: at launch the main actor is busy building
        // the tab UI, and a read queued behind that lands after the Chats tab has drawn empty. The
        // Chats screen picks the result up through `hydrateIfReady()` as it appears.
        let cache = loadCache()
        extensionStoreWriteToken = ChatStoreWriteNotification.observe { [weak self] in
            Task { @MainActor in self?.handleExtensionStoreWrite() }
        }
        launchHeadGeneration = heldHeads.generation
        startTask = Task {
            await hydrateFromDatabase(loading: cache, unlessApplied: true)
            // stop() cancels before clearing `startTask`, so this also holds once a new start() has begun.
            guard !Task.isCancelled else { return }
            restorePendingMedia()
            await openStream()
            await loadFeed()
            // A cancelled launch was stopped, and the field may already belong to the next one.
            if !Task.isCancelled {
                launchHeadGeneration = nil
            }
        }
    }

    private func openStream() async {
        guard streamTask == nil else { return }
        // Subscribe once for a fresh event + connection-state stream pair (the streamer is an
        // app-lifetime singleton that vends a new pair per session, so a switched-to account isn't
        // stranded on the previous session's dead stream). Wire both loops before the feed loads so no
        // live event is lost mid-load.
        let (events, states) = await streaming.subscribeConversationStream(owner: owner)
        streamTask = Task { [weak self] in
            for await event in events {
                guard let self else { return }
                // Before the apply, the only point the held state still says archived.
                let leavingArchive = self.groupLeavingArchive(event)
                // Any mutating call on the observed store notifies every reader, even one that
                // changes nothing, and typing heartbeats arrive every few seconds per typist.
                let gap = ConversationStore.canChange(from: event) ? self.store.apply(event) : .none
                // Same turn as the store write, so the transcript's next push carries the dots
                // leaving and the message arriving as one change.
                self.clearTypistsWhoSent(event)
                self.persist(event: event)
                // Before `hydrateIfUnknown`: the user's own join carries the chat's metadata, so
                // seating it here spares a `GetChat` for a group the feed hasn't reached yet.
                self.applyRosterMembership(event)
                self.hydrateIfUnknown(event)
                self.logCounterpartRead(event)
                self.applyTyping(event)
                self.applyReactions(event)
                self.pins.apply(event)
                self.mentionSearch?.apply(event)
                self.hostedLobbies?.apply(event)
                self.groupRosters?.apply(event)
                self.applyPaymentRequests(event)
                if case .needsCatchUp(let conversationID, _) = gap {
                    self.scheduleGapCatchUp(conversationID, offersRecoveredBill: true)
                }
                if case .viewerStateChanged = event {
                    self.syncArchiveCache()
                }
                if let leavingArchive, self.conversation(withID: leavingArchive)?.viewerState?.isArchived == false {
                    self.catchUpUnarchivedGroup(leavingArchive)
                }
            }
        }
        observeConnectionState(states)
    }

    /// A reconnect can miss live events while the stream was down; the event log carries a per-chat
    /// cursor, so on reconnect we reconcile the missed window from that cursor via `GetDelta`. The first
    /// `.live` is the initial connection (already loaded by `start()`/the screen); every `.live` after
    /// it is a reconnect. This edge is a belt-and-suspenders trigger — foreground, chat-open, and a
    /// detected live gap already drive catch-up without waiting for a ping. Consumes the same
    /// subscription's connection-state stream opened by `openStream()`.
    private func observeConnectionState(_ states: AsyncStream<EventStreamConnectionState>) {
        guard connectionStateTask == nil else { return }
        connectionStateTask = Task { [weak self] in
            for await state in states {
                guard let self else { return }
                switch state {
                case .live:
                    if self.hasSeenStreamLive {
                        // Not awaited, so the pings behind it reach the bill watch when they arrive:
                        // a ping read late could anchor a cold watch (one that began with no ping
                        // seen) that began after it.
                        let previous = self.reconnectRefetchTask
                        self.reconnectRefetchTask = Task {
                            await previous?.value
                            await self.refetchAfterReconnect()
                        }
                    } else {
                        self.hasSeenStreamLive = true
                    }
                case .pinged(let serverTime, let receivedAt):
                    self.chatCashBills?.streamPinged(at: serverTime, receivedAt: receivedAt)
                case .followingArchive:
                    self.archiveFollow.noteFollowAcknowledged()
                    // The stream carries archived groups from here, so the groups read now can't
                    // miss an update. Not awaited: a reconnect queued behind it must not wait.
                    Task { await self.reloadArchivedGroups() }
                    self.catchUpOpenArchivedGroup()
                case .disconnected:
                    continue
                }
            }
        }
    }

    private func refetchAfterReconnect() async {
        logger.info("Stream reconnected, catching up the missed window", metadata: [
            "visibleConversation": visibleConversationID.map { "\($0)" } ?? "none",
        ])
        // Events sent while the stream was down may sit past every held head.
        heldHeads.drop()
        // Refresh the feed (unread + head truth) and reconcile the open transcript as a reconnect sync
        // plans it: GetDelta from the event-log cursor, then the reactions it missed. Both are
        // @MainActor (store mutations stay serial) but their network calls run off-main, so overlap
        // them rather than awaiting in series.
        async let feed: Void = loadFeed()
        let openConversationID = visibleConversationID
        var openReachedHead = true
        if let openConversationID {
            openReachedHead = await syncTranscript(for: openConversationID, trigger: .reconnect)
        }
        await feed
        if let openConversationID {
            await offerRecoveredBill(in: openConversationID)
            // A batch that failed to store is left to a retry, which offers what it stores.
            if !openReachedHead {
                scheduleGapCatchUp(openConversationID, offersRecoveredBill: true)
            }
        }
        // Lobby updates sit outside the event log, so a reconnect can only reread them.
        await hostedLobbies?.refresh(hosted: hostedPrivateGroupIDs)
    }

    /// Hands the bill watch what a reconnect or gap-fill catch-up left stored for the chat, once no
    /// catch-up of it is still writing.
    private func offerRecoveredBill(in conversationID: ConversationID) async {
        guard let chatCashBills else { return }
        await catchUpSettled(conversationID)
        chatCashBills.handleRecoveryCatchUp(in: conversationID) { since in
            do {
                return try database.messages(conversationID: conversationID, since: since)
            } catch {
                logger.error("Failed to read stored messages for the receive bill", metadata: [
                    "conversationID": "\(conversationID)",
                    "error": "\(error)",
                ])
                ErrorReporting.captureError(error, reason: "Failed to read stored messages for the receive bill")
                return []
            }
        }
    }

    // MARK: - Event-log catch-up

    /// Reconcile a conversation's transcript from its persisted event-log cursor via `GetDelta`,
    /// applying and persisting each batch's checkpoint as it arrives. One run at a time per
    /// conversation: a caller that arrives mid-run returns at once, and the running caller goes
    /// again when its run ends, so events that landed after its head aren't left for a later
    /// trigger. Any number of mid-run callers add one run. Fired on chat-open, foreground,
    /// reconnect, and a detected live gap; none of these wait for a server ping. No-ops for a
    /// conversation the client holds nothing for — no feed entry, no messages, no applied cursor.
    func catchUp(conversationID: ConversationID) async {
        await catchUpReachingHead(conversationID: conversationID)
    }

    /// ``catchUp(conversationID:)``, returning whether its last run brought the transcript to the
    /// server's head. False when it skipped the chat or returned at once because a run was in flight.
    @discardableResult
    private func catchUpReachingHead(conversationID: ConversationID) async -> Bool {
        guard conversation(withID: conversationID) != nil
            || hasMessages(for: conversationID)
            || store.appliedCursor(for: conversationID) > 0 else {
            logger.info("Skipping catch-up for a conversation the client holds nothing for", metadata: [
                "conversationID": "\(conversationID)",
            ])
            return false
        }
        guard canRead(conversationID) else {
            logger.info("Skipping catch-up for a conversation the user may not read", metadata: [
                "conversationID": "\(conversationID)",
            ])
            return false
        }
        guard catchUpInFlight[conversationID] == nil else {
            catchUpInFlight[conversationID]?.rerunRequested = true
            return false
        }
        catchUpInFlight[conversationID] = CatchUpRun()
        defer { endCatchUp(conversationID) }
        // `stop()` empties `catchUpInFlight`, which ends the loop without a rerun after logout.
        var reachedHead = false
        repeat {
            catchUpInFlight[conversationID]?.rerunRequested = false
            reachedHead = await runCatchUp(conversationID: conversationID)
        } while catchUpInFlight[conversationID]?.rerunRequested == true && !Task.isCancelled && canRead(conversationID)
        return reachedHead
    }

    /// Clears the conversation's run slot and resumes the syncs waiting on it.
    private func endCatchUp(_ conversationID: ConversationID) {
        let run = catchUpInFlight.removeValue(forKey: conversationID)
        run?.waiters.forEach { $0.resume() }
    }

    /// Returns once no catch-up of the conversation is running, without asking for another run.
    private func catchUpSettled(_ conversationID: ConversationID) async {
        while catchUpInFlight[conversationID] != nil {
            await withCheckedContinuation { continuation in
                if catchUpInFlight[conversationID] != nil {
                    catchUpInFlight[conversationID]?.waiters.append(continuation)
                } else {
                    continuation.resume()
                }
            }
        }
    }

    /// One `GetDelta` pass over a conversation, from its applied cursor to the server's head.
    /// Returns whether the transcript reached the head: every batch landed, or a reset re-synced the
    /// newest page.
    private func runCatchUp(conversationID: ConversationID) async -> Bool {
        // Every batch is reported once, when the run ends, so a multi-batch catch-up re-reads the
        // open transcript once instead of once per batch. `catchUpInFlight` keeps this slot to one run.
        defer {
            if let written = catchUpWrites.removeValue(forKey: conversationID), !written.isEmpty {
                noteMessageWrite(.messages(written, in: conversationID))
            }
        }

        let after = store.appliedCursor(for: conversationID)
        // One baseline for the whole run. A per-batch watermark would let the second
        // batch of a cold backfill count everything the first batch just seeded.
        let countedThrough = (try? database.newestMessageID(conversationID: conversationID)) ?? nil
        do {
            var anyBatchFailed = false
            let head = try await messaging.getDelta(owner: owner, conversationID: conversationID, afterSequence: after) { [weak self] messages, checkpoint in
                guard let self else { return }
                let (reconciled, pairs) = self.reconciledForPersist(messages, in: conversationID)
                // Batch + checkpoint cursor persist atomically; advance the in-memory checkpoint only
                // after the write succeeds, so a rolled-back batch isn't skipped on the next catch-up.
                let cursor = checkpoint ?? self.store.appliedCursor(for: conversationID)
                let outcome = self.persistChanges(operation: "delta-batch", scope: nil) {
                    try self.database.persistMessages(reconciled, cursor: cursor, conversationID: conversationID)
                }
                if outcome == .changed {
                    self.catchUpWrites[conversationID, default: []] += reconciled.map(\.id)
                }
                if outcome.succeeded {
                    self.commitReconciled(pairs, in: conversationID)
                    self.receipts.countReceived(reconciled, countedThrough: countedThrough, delivery: .catchUp)
                    if let checkpoint { self.store.setAppliedCursor(checkpoint, for: conversationID) }
                } else {
                    anyBatchFailed = true
                }
                // A batch of rows already stored, such as the ones the notification extension wrote,
                // leaves the preview as it was.
                if outcome != .unchanged {
                    self.refreshFeedPreview(for: conversationID)
                }
            }
            // Clean completion: the head is authoritative — but only when every batch landed. Seating
            // head over a rolled-back batch would orphan its messages from every future GetDelta.
            if anyBatchFailed {
                store.reseatCursor((try? database.catchupCursor(conversationID: conversationID)) ?? 0, for: conversationID)
                scheduleGapCatchUp(conversationID)
            } else {
                store.setAppliedCursor(head, for: conversationID)
                persistCursor(for: conversationID)
                recordTranscriptLanding(in: conversationID)
            }
            // `after` vs `head`: equal means already current; a jump means the delta window that was
            // caught up. Observable so the production catch-up cadence can be traced.
            logger.info("Chat catch-up complete", metadata: [
                "conversationID": "\(conversationID)",
                "after": "\(after)",
                "head": "\(head)",
            ])
            return !anyBatchFailed
        } catch let error as ErrorGetDelta where error == .resetRequired {
            return await resyncAfterReset(conversationID: conversationID)
        } catch {
            // Transport / denied / unknown: leave the cursor at the last persisted checkpoint so the
            // next trigger resumes from there. captureError classifies transient failures as suppressed.
            logger.error("Chat catch-up failed", metadata: [
                "conversationID": "\(conversationID)",
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Chat delta catch-up failed")
            return false
        }
    }

    /// Brings an opened or resumed chat's transcript to the server's head with the calls
    /// ``ChatTranscriptSync/plan(trigger:cursor:feedHead:)`` asks for: none for a chat stored up to
    /// its feed head, a delta from the cursor for one behind it, the newest page for one never
    /// loaded. The held head counts only while the event stream is delivering pings, and only once a
    /// feed read begun after the last background or reconnect has seated it. A catch-up
    /// already running is waited out first, and the plan starts from where it left the cursor.
    /// `onReachedHead` runs once the transcript is at the head, before the reaction refresh. Returns
    /// whether it reached the head.
    @discardableResult
    func syncTranscript(
        for conversationID: ConversationID,
        trigger: ChatTranscriptSync.Trigger,
        onReachedHead: () -> Void = {}
    ) async -> Bool {
        guard canRead(conversationID) else {
            logger.info("Skipping transcript sync for a conversation the user may not read", metadata: [
                "conversationID": "\(conversationID)",
            ])
            return false
        }
        // Asked before the wait: nothing may suspend between the wait and the catch-up it plans.
        let streamIsHealthy = await streaming.isConversationStreamLikelyHealthy()
        await catchUpSettled(conversationID)
        guard !Task.isCancelled else { return false }

        // The in-memory cursors load with the feed cache, so a chat opened before it lands reads 0
        // here while its history is already on disk.
        store.setAppliedCursor(storedCursor(for: conversationID), for: conversationID)
        // A stream that has gone quiet may have missed events past the held head.
        let headCounts = streamIsHealthy && heldHeads.counts(conversationID)
        let feedHead = headCounts ? conversation(withID: conversationID)?.latestEventSequence ?? 0 : 0
        let plan = ChatTranscriptSync.plan(
            trigger: trigger,
            cursor: store.appliedCursor(for: conversationID),
            feedHead: feedHead > 0 ? feedHead : nil
        )
        let reachedHead: Bool
        switch plan.call {
        case .newestPage:
            reachedHead = await loadMessages(for: conversationID)
        case .delta:
            // This catch-up is the chat's backfill: a queued or concurrent one would repeat it.
            backfillQueue.remove(conversationID)
            messageLoadsInFlight.insert(conversationID)
            defer { messageLoadsInFlight.remove(conversationID) }
            reachedHead = await catchUpReachingHead(conversationID: conversationID)
        case .none:
            reachedHead = true
        }
        if reachedHead { onReachedHead() }
        if plan.refreshesReactions {
            await refreshReactions(for: conversationID)
        }
        return reachedHead
    }

    /// Foreground hook (`AppDelegate` `.active`): reconcile the on-screen chat regardless of any ping.
    func catchUpOpenChat() {
        guard let visibleConversationID else { return }
        Task {
            await syncTranscript(for: visibleConversationID, trigger: .resume)
        }
    }

    /// Foreground hook (`AppDelegate` `.active`): brings the feed and every lagging conversation up to
    /// date, independent of stream health, and reconciles the open chat unless the launch is still
    /// running with no background or reconnect since it began.
    ///
    /// `ensureConnected()` no-ops when the stream still *looks* healthy, and `catchUpOpenChat()` only
    /// reconciles the chat that's currently visible - so a resume with a quietly-dead stream, or with
    /// no chat open, previously refreshed nothing. `loadFeed()` re-fetches every conversation's head and
    /// runs the same `backfillMessages`/`catchUp` (GetDelta) route `start()` and reconnect use, so a
    /// conversation the extension preloaded while suspended (cursor left at 0, deliberately not
    /// advanced - see `NotificationService.persist`) is re-fetched from the server on the same call.
    /// That fetch needs a network, though - with none, `reloadFromDatabase()` reads what the extension
    /// already wrote straight off disk first, so the row surfaces even offline. A later GetDelta that
    /// does land re-applies the same row through the ordinary upsert-by-id write, so it can't duplicate
    /// or reorder what was just reloaded. `catchUpInFlight` folds a foreground refresh that overlaps
    /// a reconnect's own catch-up of the same conversation into one more run after it.
    func handleForeground() {
        chatCashBills?.appEnteredForeground()
        if !reloadedForForeground {
            reloadFromDatabase()
        }
        reloadedForForeground = false
        // The launch's first activation follows no background or reconnect its feed read could have
        // missed, and a chat a cold link opened has just synced, so it only joins the feed read.
        if launchHeadGeneration != heldHeads.generation {
            catchUpOpenChat()
        }
        // Joining a load that was in flight across a suspension would leave the feed as it was
        // before the app went away, so wait that one out and fetch again.
        let interrupted = feedLoadInterrupted ? feedLoadTask : nil
        feedLoadInterrupted = false
        Task {
            if let interrupted {
                await interrupted.value
                if feedLoadTask == interrupted {
                    feedLoadTask = nil
                }
            }
            await loadFeed()
        }
    }

    /// Background hook (`AppDelegate` `.background`): marks a feed load still in flight as stale, so
    /// the next `handleForeground()` fetches again instead of joining it, and stops the held feed
    /// heads counting until a feed read seats them again.
    func handleBackground() {
        chatCashBills?.appEnteredBackground()
        feedLoadInterrupted = feedLoadTask != nil
        reloadedForForeground = false
        heldHeads.drop()
    }

    /// Will-enter-foreground hook (`AppDelegate`): seats what the notification extension wrote while
    /// the app was suspended before the first frame draws, so a chat with a pushed message is already
    /// in its new place rather than moving once the app is on screen. Disk only; the network work
    /// stays in `handleForeground()`.
    func prepareForForeground() {
        withTransaction(Self.transaction(for: .foreground)) {
            reloadFromDatabase()
        }
        reloadedForForeground = true
    }

    /// Re-reads every known conversation's transcript and feed preview straight from disk, with no
    /// network involved. Covers the notification extension's writes: it persists pushed messages into
    /// the shared store, which the running app's in-memory `store` never observes, since
    /// `Database.transaction` only posts `.databaseDidChange` for writes made by this process. Which
    /// chats it wrote isn't known here, so this reports a write to every chat, which bumps
    /// `messageRevision` and drops the cached transcript window so the next read re-queries the DB;
    /// `refreshFeedPreview` does the same for each chat's last-message preview and unread state, which
    /// don't come from the network-only catch-up paths. The extension also advances a chat's catch-up
    /// cursor when its delta completed (see `NotificationService.persist`), so the stored cursors are
    /// re-read too and the next catch-up starts past what the extension already wrote.
    private func reloadFromDatabase() {
        if let cursors = try? database.getCatchupCursors() {
            for (conversationID, cursor) in cursors {
                store.setAppliedCursor(cursor, for: conversationID)
            }
        }
        bumpMessageRevision()
        for conversationID in store.conversations.map(\.id) {
            refreshFeedPreview(for: conversationID)
        }
    }

    /// Reloads known chats from disk after the notification extension signals a store write, so an
    /// app that stays on screen shows pushed messages without waiting for the network. Several pushes
    /// in quick succession coalesce into one reload. A chat the app doesn't know yet still waits for
    /// the feed: the extension writes messages, never a conversation row.
    func handleExtensionStoreWrite() {
        extensionStoreWriteReload?.cancel()
        extensionStoreWriteReload = Task { [weak self] in
            try? await Task.sleep(for: .milliseconds(250))
            guard !Task.isCancelled else { return }
            self?.reloadFromDatabase()
        }
    }

    /// Refreshes from the server the reactions on up to `limit` stored messages older than `before`,
    /// or the newest when `before` is nil: one page of the transcript as the reader reveals it.
    func refreshReactions(for conversationID: ConversationID, before: UInt64? = nil, limit: Int = MessageLoader.initialWindow) async {
        guard canRead(conversationID) else { return }
        let messageIDs: [MessageID]
        do {
            messageIDs = try database.messageIDs(conversationID: conversationID, before: before, limit: min(limit, Self.reactionRefreshLimit))
        } catch {
            logger.error("Failed to read message ids for a reaction refresh", metadata: [
                "conversationID": "\(conversationID)",
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Failed to read message ids for a reaction refresh")
            return
        }
        await reactions.refresh(messageIDs, in: conversationID)
    }

    /// The most messages one `GetReactionSummaries` call takes.
    private static let reactionRefreshLimit = 100

    /// A live event exposed a gap. Debounce briefly — a late out-of-order event may close it before we
    /// spend a round trip — then reconcile from the (possibly already-advanced) cursor.
    ///
    /// - Parameter offersRecoveredBill: true for a stream sequence gap, a live write that failed before
    ///   the bill watch saw it, or a retry of a reconnect or gap-fill catch-up. A catch-up that repairs
    ///   my own outgoing write must not bill a payment another writer stored.
    private func scheduleGapCatchUp(_ conversationID: ConversationID, offersRecoveredBill: Bool = false) {
        if offersRecoveredBill { gapBillOffers.insert(conversationID) }
        gapCatchUpTasks[conversationID]?.cancel()
        gapCatchUpTasks[conversationID] = Task { [weak self] in
            try? await Task.sleep(for: .seconds(2))
            guard !Task.isCancelled else { return }
            await self?.catchUp(conversationID: conversationID)
            // A batch that failed to store rescheduled this task; its replacement owns the offer.
            guard !Task.isCancelled else { return }
            guard let self, gapBillOffers.remove(conversationID) != nil else { return }
            await offerRecoveredBill(in: conversationID)
        }
    }

    /// The catch-up cursor stored on disk for a chat, or 0 when it can't be read.
    private func storedCursor(for conversationID: ConversationID) -> UInt64 {
        do {
            return try database.catchupCursor(conversationID: conversationID)
        } catch {
            logger.error("Failed to read a chat's stored catch-up cursor", metadata: [
                "conversationID": "\(conversationID)",
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Failed to read a chat's stored catch-up cursor")
            return 0
        }
    }

    /// `RESET_REQUIRED`: the cursor is too far behind to stream a delta. Discard it, re-sync the newest
    /// page via `GetMessages`, and seat the cursor to that page's lowest event sequence — a safe floor
    /// the next catch-up backfills from, never the head (which would skip the un-loaded window).
    /// Returns whether the page landed.
    private func resyncAfterReset(conversationID: ConversationID) async -> Bool {
        logger.info("Chat catch-up reset required, re-syncing history", metadata: ["conversationID": "\(conversationID)"])
        // The stored rows were written under this cursor; the page's gap is bounded by it. The stored
        // one is read too, since the reset below zeroes it before the page lands.
        let held = max(store.appliedCursor(for: conversationID), storedCursor(for: conversationID))
        store.resetCursor(for: conversationID)
        // Persist the reset now (persistCursor won't write 0): if the re-sync below throws, the stale
        // too-far-behind cursor must not survive to the next launch and immediately re-hit RESET_REQUIRED.
        persist(operation: "reset-cursor") { try database.updateCatchupCursor(0, for: conversationID) }
        do {
            let messages = try await messaging.getMessages(owner: owner, conversationID: conversationID, before: nil)
            let (reconciled, pairs) = reconciledForPersist(messages, in: conversationID)
            let floor = messages.map(\.eventSequence).filter({ $0 > 0 }).min() ?? 0
            // Page + floor cursor land atomically (a failed write must not seat the cursor), and a
            // non-overlapping page records a history gap instead of joining the older rows.
            let ok = persist(operation: "reset-resync", scope: .conversation(conversationID)) {
                try database.persistNewestPage(reconciled, cursor: floor, heldCursor: held, conversationID: conversationID)
            }
            if ok {
                commitReconciled(pairs, in: conversationID)
                if floor > 0 { store.setAppliedCursor(floor, for: conversationID) }
                recordTranscriptLanding(in: conversationID)
            }
            refreshFeedPreview(for: conversationID)
            return ok
        } catch {
            logger.error("Failed to re-sync after catch-up reset", metadata: [
                "conversationID": "\(conversationID)",
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Failed to re-sync after chat catch-up reset")
            return false
        }
    }

    /// Persist the store's current catch-up frontier (no-op until one is established). Forward-only:
    /// the notification extension also advances the stored cursor, and a catch-up that started before
    /// its write must not land an older head over it.
    private func persistCursor(for conversationID: ConversationID) {
        let cursor = store.appliedCursor(for: conversationID)
        guard cursor > 0 else { return }
        persist(operation: "update-cursor") { _ = try database.persistMessages([], cursor: cursor, conversationID: conversationID) }
    }

    /// Surfaces a counterpart's READ pointer advance — the signal behind the
    /// "Read 3:42 PM" receipt — so it can be traced in the log stream.
    private func logCounterpartRead(_ event: ConversationStreamEvent) {
        guard case .readPointersChanged(let conversationID, let pointers) = event else { return }
        for pointer in pointers where pointer.userID != selfUserID {
            logger.info("Counterpart advanced read pointer", metadata: [
                "conversationID": "\(conversationID)",
                "messageID": "\(pointer.value.value)",
                "readAt": "\(pointer.date.map { "\($0)" } ?? "nil")",
            ])
        }
    }

    /// Takes the sender of each newly arrived message out of that conversation's typists.
    private func clearTypistsWhoSent(_ event: ConversationStreamEvent) {
        guard case .chatEvents(let conversationID, let events) = event else { return }
        for mutation in events.flatMap(\.mutations) {
            switch mutation {
            case .sent(let message):
                guard let senderID = message.senderID else { continue }
                typing.messageArrived(from: senderID, in: conversationID)
            case .edited, .deleted:
                continue
            }
        }
    }

    private func applyTyping(_ event: ConversationStreamEvent) {
        guard case .typingChanged(let conversationID, let notifications) = event else { return }
        typing.apply(notifications, in: conversationID)
    }

    private func applyPaymentRequests(_ event: ConversationStreamEvent) {
        guard case .paymentRequestsChanged(_, let updates) = event, let paymentRequests else { return }
        let stale = paymentRequests.apply(updates)
        guard !stale.isEmpty else { return }
        Task { await paymentRequests.refetch(stale) }
    }

    private func applyReactions(_ event: ConversationStreamEvent) {
        guard case .reactionsChanged(let conversationID, let updates) = event else { return }
        reactions.apply(updates, in: conversationID)
        reactionAlerts?.handle(updates, in: conversationID)
    }

    /// Returns whether another member is currently typing in the conversation.
    func isCounterpartTyping(in conversationID: ConversationID) -> Bool {
        typing.isCounterpartTyping(in: conversationID)
    }

    /// Returns the other members typing in the conversation, oldest to newest by when they started.
    func typists(in conversationID: ConversationID) -> [UserID] {
        typing.typists(in: conversationID)
    }

    func stop() {
        startTask?.cancel()
        startTask = nil
        launchHeadGeneration = nil
        feedLoadTask?.cancel()
        feedLoadTask = nil
        feedLoadInterrupted = false
        if let extensionStoreWriteToken {
            ChatStoreWriteNotification.stopObserving(extensionStoreWriteToken)
            self.extensionStoreWriteToken = nil
        }
        extensionStoreWriteReload?.cancel()
        extensionStoreWriteReload = nil
        streamTask?.cancel()
        streamTask = nil
        connectionStateTask?.cancel()
        connectionStateTask = nil
        reconnectRefetchTask?.cancel()
        reconnectRefetchTask = nil
        readPointerSyncTasks.values.forEach { $0.cancel() }
        readPointerSyncTasks.removeAll()
        gapCatchUpTasks.values.forEach { $0.cancel() }
        gapCatchUpTasks.removeAll()
        gapBillOffers.removeAll()
        // A waiting sync is resumed, never dropped, so the screen awaiting it can finish.
        for conversationID in Array(catchUpInFlight.keys) {
            endCatchUp(conversationID)
        }
        typing.stop()
        receiptSettle.cancel()
        promptHold.cancelAll()
        streaming.closeConversationStream()
    }

    /// Re-open the stream after returning from background.
    func ensureConnected() {
        streaming.ensureConversationStreamConnected()
    }

    /// Fetches metadata for a conversation the stream referenced before the
    /// feed knows it, so it joins the feed immediately. No-ops for known or
    /// in-flight conversations.
    private func hydrateIfUnknown(_ event: ConversationStreamEvent) {
        let conversationID: ConversationID
        switch event {
        case .chatEvents(let id, _), .lastActivityChanged(let id, _), .readPointersChanged(let id, _):
            conversationID = id
        case .rosterChanged(let id, let updates):
            // Don't re-fetch a chat the server no longer considers us a member of: a self-leave means
            // `GetChat` can only come back denied.
            guard !updates.contains(where: { if case .left(let userID) = $0.change { userID == selfUserID } else { false } }) else {
                return
            }
            conversationID = id
        case .metadataRefresh:
            return
        case .typingChanged, .reactionsChanged:
            // Neither is worth a metadata fetch for an unknown conversation: typing is transient, and
            // reactions land on message rows that an unknown chat does not have yet.
            return
        case .viewerStateChanged:
            // Mute is the viewer's own state, and only a chat they are in can carry it — so an
            // unknown chat here means the feed hasn't landed, and the feed will bring the state
            // with it. Nothing to fetch.
            return
        case .titleChanged, .pictureChanged, .coverPictureChanged, .descriptionChanged:
            // Only delivered to a chat's members, same reasoning as `.viewerStateChanged`: an unknown
            // chat here means the feed hasn't landed yet, and it will bring the current title/picture
            // with it. Nothing to fetch.
            return
        case .lobbyChanged:
            // Only delivered to a private chat's admitting members, who already hold the chat.
            return
        case .rulesChanged:
            // Only delivered to a chat's members, same reasoning as `.titleChanged`: the feed brings
            // the current rules with it. Nothing to fetch.
            return
        case .pinsChanged:
            // Only delivered to a chat's members, same reasoning as `.titleChanged`: `GetChat` brings
            // the current pin summary with it. Nothing to fetch.
            return
        case .paymentRequestsChanged:
            // Best-effort and only meaningful to a chat the viewer holds; the request is fetched
            // with the chat. Nothing to fetch.
            return
        }
        guard !store.contains(conversationID),
              !hydratingConversationIDs.contains(conversationID) else {
            return
        }
        hydratingConversationIDs.insert(conversationID)
        Task {
            defer { hydratingConversationIDs.remove(conversationID) }
            do {
                let conversation = try await fetching.getChat(owner: owner, conversationID: conversationID)
                store.apply(.metadataRefresh(conversation))
                persistConversation(conversation)
                refreshFeedPreview(for: conversationID)
            } catch {
                logger.error("Failed to hydrate conversation referenced by the event stream", metadata: [
                    "conversationID": "\(conversationID)",
                    "error": "\(error)",
                ])
                ErrorReporting.captureError(error, reason: "Failed to hydrate conversation referenced by the event stream")
            }
        }
    }

    // MARK: - Feed

    /// Loads every feed, then backfills transcripts behind it. A caller that arrives while a load is
    /// in flight joins it rather than starting a second: launch's `start()`, the foreground hook that
    /// fires with it, and a reconnect all converge here, and a second pass would refetch the same
    /// feeds and backfill the same chats again.
    func loadFeed() async {
        if let feedLoadTask {
            await feedLoadTask.value
            return
        }
        let task = Task { [self] in
            let loaded = await loadFeeds()
            // Every feed sync retries the archive writes the server hasn't confirmed.
            flushArchiveWrites()
            // Outside the loading flag, and after the list has been reconciled: backfill only
            // changes a row whose newest message is newer than the one it holds.
            await backfillMessages(for: loaded)
        }
        feedLoadTask = task
        await task.value
        // A foreground that outwaited an interrupted load may already have started the next one.
        if feedLoadTask == task {
            feedLoadTask = nil
        }
    }

    private func loadFeeds() async -> [Conversation] {
        isLoadingFeed = true
        defer {
            isLoadingFeed = false
            hasResolvedFeed = true
        }
        // With nothing listed there is no list to keep steady, so each feed shows as it lands. Both
        // DM feeds load concurrently and apply independently, so one type's failure doesn't drop
        // the other's conversations.
        guard !store.conversations.isEmpty else {
            async let contact = loadFeed(type: .contactDm)
            async let tip = loadFeed(type: .tipDm)
            async let groups = loadGroupFeed()
            return await contact + tip + groups
        }
        return await reconcileFeeds()
    }

    /// Fetches the three feeds together and applies them to the listed chats as one update, so the
    /// list moves once instead of once per feed, per preview and per unread count.
    ///
    /// Waits at most ``FeedReconcileTiming/feedCap`` for the slowest feed and then
    /// ``FeedReconcileTiming/unreadCap`` for unread counts; past either it applies what has landed.
    /// A feed that lands after the cap applies on its own. Backfill is not waited on.
    private func reconcileFeeds() async -> [Conversation] {
        let sources: [FeedArrivals.Source] = [.dm(.contactDm), .dm(.tipDm), .groups]
        let arrivals = FeedArrivals(expecting: sources.count)
        // Before any fetch starts: a join that lands while the feeds are in flight is newer than
        // the group snapshot, and the apply below must not read its absence as a departure.
        let groupFeedMark = store.groupFeedMark
        let headGeneration = heldHeads.generation
        let fetches = sources.map { source in
            Task { [self] in
                let feed = await fetchFeed(source)
                guard !Task.isCancelled else {
                    arrivals.arrive(source, nil)
                    return
                }
                if arrivals.isClosed {
                    guard let feed else { return }
                    withTransaction(Self.transaction(for: .feed)) {
                        applyFeed(feed, from: source, groupFeedMark: groupFeedMark, headGeneration: headGeneration)
                    }
                    await backfillMessages(for: feed.conversations)
                } else {
                    arrivals.arrive(source, feed)
                }
            }
        }
        let landed = await withTaskCancellationHandler {
            await arrivals.wait(upTo: reconcileTiming.feedCap)
        } onCancel: {
            fetches.forEach { $0.cancel() }
        }
        guard !Task.isCancelled else { return [] }

        let landedConversations: [Conversation] = landed.values.flatMap(\.conversations)
        await resolveUnreadCounts(in: landedConversations)

        withTransaction(Self.transaction(for: .feed)) {
            for (source, feed) in landed {
                applyFeed(feed, from: source, groupFeedMark: groupFeedMark, headGeneration: headGeneration)
            }
            watermarkStamps.release()
        }
        return landedConversations
    }

    /// A change to the listed chats, by where it comes from.
    enum ListApply {
        /// The disk cache's first paint, which has no earlier list to move from.
        case cache
        /// The notification extension's writes, seated before the app is on screen.
        case foreground
        /// A feed read applied while the list is on screen.
        case feed
    }

    /// The transaction a change to the listed chats applies under.
    static func transaction(for apply: ListApply) -> Transaction {
        switch apply {
        case .cache, .foreground:
            var transaction = Transaction()
            transaction.disablesAnimations = true
            return transaction
        case .feed:
            // Matches Android's animateItem: a chat the feed moves slides to its new row.
            return Transaction(animation: .default)
        }
    }

    /// Resolves the unread count of every chat in `conversations` that can't show one yet, so the
    /// numbers arrive with the list rather than popping in row by row. A READ pointer that carries
    /// its message's `unreadSeq` counts locally, as does one whose message is stored; the rest cost a
    /// `GetMessage` each. Each chat is judged by the pointer the store will hold once its copy lands.
    /// With nothing to fetch it returns at once; otherwise it gives up waiting after
    /// ``FeedReconcileTiming/unreadCap``, and the lookups keep going and fill their rows in as they land.
    private func resolveUnreadCounts(in conversations: [Conversation]) async {
        unresolvedUnreadQueue = conversations
            .map(store.mergingSelfReadPointer(into:))
            .filter { watermarkToFetch(in: $0) != nil }
        guard !unresolvedUnreadQueue.isEmpty else { return }
        watermarkStamps.hold()
        let wait = BoundedWait(expecting: unresolvedUnreadQueue.count)
        for _ in 0..<min(Self.backfillConcurrency, unresolvedUnreadQueue.count) {
            Task { [self] in
                while !Task.isCancelled, !unresolvedUnreadQueue.isEmpty {
                    await resolveUnreadCount(for: unresolvedUnreadQueue.removeFirst())
                    wait.signal()
                }
            }
        }
        await wait.wait(upTo: reconcileTiming.unreadCap)
    }

    @ObservationIgnored private var unresolvedUnreadQueue: [Conversation] = []

    private func fetchFeed(_ source: FeedArrivals.Source) async -> FolderedFeed? {
        switch source {
        case .dm(let type): await fetchFeed(type: type)
        case .groups:       await fetchGroupFeed()
        }
    }

    private func applyFeed(_ feed: FolderedFeed, from source: FeedArrivals.Source, groupFeedMark: UInt64, headGeneration: UInt64) {
        switch source {
        case .dm(let type): applyFeed(feed, type: type, requestedAt: groupFeedMark)
        case .groups:       applyGroupFeed(feed, requestedAt: groupFeedMark)
        }
        heldHeads.record(feed.conversations.map(\.id), readAt: headGeneration)
    }

    /// Loads the group feed, returning the groups the server reported — empty if the load failed or
    /// group chats are off.
    ///
    /// Deliberately not ``loadFeed(type:)``: `GetGroupChatFeed` answers only the groups the caller has
    /// *joined*. That makes it authoritative for membership, which it seats, but not for presence — a
    /// group reached by a `/chat/{id}` link and not joined is legitimately in the store and absent from
    /// this feed, so a type-scoped replace would delete it out from under its own open screen.
    @discardableResult
    func loadGroupFeed() async -> [Conversation] {
        let mark = store.groupFeedMark
        let headGeneration = heldHeads.generation
        guard let feed = await fetchGroupFeed() else { return [] }
        applyGroupFeed(feed, requestedAt: mark)
        heldHeads.record(feed.conversations.map(\.id), readAt: headGeneration)
        return feed.conversations
    }

    /// The joined groups in both folders. ``applyGroupFeed(_:requestedAt:)`` treats a joined group
    /// the list omits as left, and the inbox no longer lists archived groups.
    private func fetchGroupFeed() async -> FolderedFeed? {
        async let archivedRead = fetchArchivedFolder("group") {
            try await self.fetching.getGroupChatFeed(owner: self.owner, folder: .archived)
        }
        let inbox: [Conversation]
        do {
            inbox = try await fetching.getGroupChatFeed(owner: owner, folder: .inbox)
        } catch {
            logger.error("Failed to load group chat feed", metadata: ["error": "\(error)"])
            ErrorReporting.captureError(error, reason: "Failed to load group chat feed")
            return nil
        }
        let archived: [Conversation]? = await archivedRead
        return Self.foldered(inbox: inbox, archived: archived)
    }

    /// One feed's archived folder, or `nil` when the read failed.
    private func fetchArchivedFolder(_ feed: String, _ read: () async throws -> [Conversation]) async -> [Conversation]? {
        do {
            return try await read()
        } catch {
            logger.warning("Failed to load archived chats, skipping the prune", metadata: [
                "feed": "\(feed)",
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Failed to load archived chats")
            return nil
        }
    }

    /// The union of a feed's two folders, marked incomplete when the archived read failed.
    private static func foldered(inbox: [Conversation], archived: [Conversation]?) -> FolderedFeed {
        guard let archived else {
            return FolderedFeed(conversations: inbox, includesArchived: false)
        }
        let union: [Conversation] = ConversationFolder.union(inbox: inbox, archived: archived)
        return FolderedFeed(conversations: union, includesArchived: true)
    }

    /// The held chats among those `matching` that `feed` may omit only because they moved between
    /// folders while it was out: one with an archive write the server hasn't confirmed, or one whose
    /// archive state changed after `mark`. The inbox and archived reads are separate requests, so a
    /// chat moving between them can be in neither. The replace keeps these; the next sync settles them.
    private func movingBetweenFolders(absentFrom feed: [Conversation], since mark: UInt64, _ matching: (Conversation) -> Bool) -> [Conversation] {
        let listed = Set(feed.map(\.id))
        let moved = store.archiveMoved(since: mark)
        // Only a sent write can have moved a chat. A pending one the server hasn't taken, such as one
        // an UNIMPLEMENTED server keeps every launch, must not hold off the prune.
        let inFlight = chatArchive?.writesInFlight ?? []
        return store.conversations.filter { conversation in
            matching(conversation) && !listed.contains(conversation.id)
                && (inFlight.contains(conversation.id) || moved.contains(conversation.id))
        }
    }

    private func applyGroupFeed(_ feed: FolderedFeed, requestedAt mark: UInt64) {
        let priorMembership: [ConversationID: (wasMember: Bool, wasInLobby: Bool)] = Dictionary(
            feed.conversations.map { conversation in
                let existing = self.conversation(withID: conversation.id)
                return (conversation.id, (existing.map(isMember(of:)) ?? false, existing?.inLobby == true))
            },
            uniquingKeysWith: { first, _ in first }
        )
        let groups: [Conversation]
        if feed.includesArchived {
            groups = feed.conversations + movingBetweenFolders(absentFrom: feed.conversations, since: mark) { $0.type == .group && store.isMember(of: $0) }
            let departed = store.setGroupFeed(groups, requestedAt: mark)
            reconcileHidden()
            paymentRequests?.forget(conversations: departed)
            // Left or removed elsewhere: the server cleared the archive with the membership.
            departed.forEach { chatArchive?.drop($0) }
            noteArchiveStateSynced()
            persistChanges(operation: "replace-group-feed") {
                // Only the groups the store still counts as joined are recorded as joined: a group
                // the user left after this feed was requested is listed by it, but is not a member.
                try database.replaceGroupFeed(groups.filter { store.isMember(of: $0) }.map(withStoreMembers), departed: departed)
            }
        } else {
            // A group the inbox omits may have been archived elsewhere rather than left, so none
            // departs. The next sync that reads both folders settles them.
            groups = feed.conversations
            mergeGroups(groups, requestedAt: mark, operation: "merge-group-inbox")
            reconcileHidden()
        }
        var emitted: Set<ConversationID> = []
        for group in feed.conversations where group.type == .group && store.isMember(of: group) {
            guard !inviteJoinsInFlight.contains(group.id) else { continue }
            guard emitted.insert(group.id).inserted else { continue }
            let prior = priorMembership[group.id]
            let wasMember = prior?.wasMember ?? false
            guard !wasMember else { continue }
            let hadPendingRequest = lobbyRequests?.consume(group.id) ?? false
            if (prior?.wasInLobby == true) || hadPendingRequest {
                emitApprovedGroupJoined(for: group)
            }
        }
        resendUnsyncedReadPointers()
        // Same repair the DM feeds need: the store refuses a tombstone as a preview, so a chat whose
        // newest message is deleted seats blank without this.
        for group in groups where group.lastMessage?.isDeleted == true {
            refreshFeedPreview(for: group.id)
        }
    }

    /// Loads one DM feed type and returns the conversations the server reported,
    /// empty if the load failed.
    @discardableResult
    func loadFeed(type: ConversationType) async -> [Conversation] {
        let mark = store.groupFeedMark
        let headGeneration = heldHeads.generation
        guard let feed = await fetchFeed(type: type) else { return [] }
        applyFeed(feed, type: type, requestedAt: mark)
        heldHeads.record(feed.conversations.map(\.id), readAt: headGeneration)
        return feed.conversations
    }

    /// One DM type's chats in both folders, for the same reason as ``fetchGroupFeed()``:
    /// ``applyFeed(_:type:requestedAt:)`` replaces the type's rows.
    private func fetchFeed(type: ConversationType) async -> FolderedFeed? {
        async let archivedRead = fetchArchivedFolder("\(type)") {
            try await self.fetching.getDmChatFeed(owner: self.owner, type: type, folder: .archived)
        }
        do {
            let inbox = try await fetching.getDmChatFeed(owner: owner, type: type, folder: .inbox)
            let archived: [Conversation]? = await archivedRead
            return Self.foldered(inbox: inbox, archived: archived)
        } catch {
            logger.error("Failed to load conversation feed", metadata: [
                "type": "\(type)",
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Failed to load conversation feed")
            return nil
        }
    }

    private func applyFeed(_ feed: FolderedFeed, type: ConversationType, requestedAt mark: UInt64) {
        let conversations: [Conversation]
        if feed.includesArchived {
            conversations = feed.conversations + movingBetweenFolders(absentFrom: feed.conversations, since: mark) { $0.type == type }
            // The READ pointer is written as the store merges it, not as this copy reports it.
            let persisted = conversations.map(store.mergingSelfReadPointer(into:))
            store.setFeed(conversations, type: type)
            reconcileHidden()
            noteArchiveStateSynced()
            persistChanges(operation: "replace-feed") { try database.replaceConversationFeed(persisted, type: type) }
        } else {
            // A chat the inbox omits may have been archived elsewhere rather than removed, so none
            // is dropped. The next sync that reads both folders settles them.
            conversations = feed.conversations
            let persisted = conversations.map(store.mergingSelfReadPointer(into:))
            store.mergeFeed(conversations, type: type)
            reconcileHidden()
            syncArchiveCache()
            persistChanges(operation: "merge-inbox-feed") {
                var changed = false
                for conversation in persisted where conversation.type == type {
                    let rowChanged: Bool = try database.upsertConversation(conversation)
                    changed = changed || rowChanged
                }
                return changed
            }
        }
        resendUnsyncedReadPointers()
        // The store refuses a tombstone as a preview, so a chat whose newest message is deleted
        // seats blank here. Fill it from the newest visible message already cached — the feed
        // reloads on every launch and foreground, so without this the row stays blank until the
        // transcript is opened.
        for conversation in conversations where conversation.lastMessage?.isDeleted == true {
            refreshFeedPreview(for: conversation.id)
        }
    }

    // MARK: - Group membership

    /// Whether the signed-in user is a member of the conversation. Always true for a DM, so callers
    /// can ask it of any chat.
    func isMember(of conversation: Conversation) -> Bool {
        store.isMember(of: conversation)
    }

    /// The groups the user has joined, most-recent activity first, hidden chats excluded.
    ///
    /// The Chats list shows these rather than every group the store holds: a group reached by link and
    /// not joined is in the store so its own screen can offer the join, not so it can appear in a list
    /// the user never added it to.
    var joinedGroups: [Conversation] {
        conversations(of: .group).filter { store.isMember(of: $0) }
    }

    /// Joins a group and seats the metadata the join returns. Throws so the caller can surface the
    /// failure; nothing local moves unless the server accepted the join.
    func join(conversationID: ConversationID) async throws {
        seatJoined(try await membership.joinChat(owner: owner, conversationID: conversationID), in: conversationID)
    }

    /// Joins a private group through an invite link. Throws ``ErrorJoinChat`` as the server
    /// answered; the group is seated only once the join is accepted.
    @discardableResult
    func join(conversationID: ConversationID, invite: InviteJoinParameters) async throws -> Conversation {
        inviteJoinsInFlight.insert(conversationID)
        defer { inviteJoinsInFlight.remove(conversationID) }
        let conversation = try await membership.joinChat(owner: owner, conversationID: conversationID, invite: invite)
        seatJoined(conversation, in: conversationID)
        return conversation
    }

    private func seatJoined(_ conversation: Conversation, in conversationID: ConversationID) {
        lobbyRequests?.consume(conversationID)
        // Membership first: a response older than the held roster adds only a viewer who is a member.
        store.setMembership(true, in: conversationID)
        store.apply(.metadataRefresh(conversation))
        persistConversation(conversation)
        persistMembership(true, in: conversationID)
        refreshFeedPreview(for: conversationID)
    }

    /// Seats a group the signed-in user just created, so its screen and the Chats list have it
    /// without waiting for the next feed fetch.
    ///
    /// Separate from ``join(conversationID:)`` because there is nothing to join: `StartChat` returns
    /// the creator already seated, and the metadata it returns is the same shape `joinChat` gives
    /// back, so everything after the RPC is identical.
    func seatCreatedGroup(_ conversation: Conversation) {
        store.setMembership(true, in: conversation.id)
        store.apply(.metadataRefresh(conversation))
        persistConversation(conversation)
        persistMembership(true, in: conversation.id)
        refreshFeedPreview(for: conversation.id)
    }

    /// Refetches a private group the user asked to join and returns the server's copy, or nil when
    /// the fetch fails.
    ///
    /// There is no push for an admission, so this is how one made while the app was closed is
    /// learned: `GetChat` lists only the viewer in `members`, and only once they belong, at which
    /// point the group is seated the way ``join(conversationID:)`` seats it.
    func refreshRequestedGroup(_ conversationID: ConversationID) async -> Conversation? {
        let conversation: Conversation
        do {
            conversation = try await fetching.getChat(owner: owner, conversationID: conversationID)
        } catch {
            logger.warning("Failed to refresh a requested group", metadata: [
                "conversationID": "\(conversationID)",
                "error": "\(error)",
            ])
            return nil
        }
        let existing = self.conversation(withID: conversationID)
        let wasMember = existing.map(isMember(of:)) ?? false
        let isAdmitted = conversation.members.contains { $0.userID == selfUserID }
        if isAdmitted, !wasMember {
            if inviteJoinsInFlight.contains(conversationID) {
                seatCreatedGroup(conversation)
            } else {
                let hadPendingRequest = lobbyRequests?.consume(conversationID) ?? false
                let wasInLobby = (existing?.inLobby == true) || hadPendingRequest
                seatCreatedGroup(conversation)
                if wasInLobby {
                    emitApprovedGroupJoined(for: conversation)
                }
            }
        } else {
            hold(conversation)
            if !conversation.inLobby {
                store.clearInLobby(in: conversationID)
            }
        }
        return conversation
    }

    /// Clears the held `inLobby` flag for a conversation whose join request was withdrawn, so a
    /// subsequent join does not look like an approved lobby admission.
    func clearLobbyState(for conversationID: ConversationID) {
        store.clearInLobby(in: conversationID)
    }

    /// Seats the metadata `EditChat` returns for a chat the signed-in user just edited, so its
    /// profile and the Chats list show the new title, description, picture or cover without waiting
    /// for anything else.
    ///
    /// Applies the fields through the very mutators the matching `MetadataUpdate` stream
    /// events apply — deliberately, rather than `.metadataRefresh`. Two reasons, both load-bearing:
    ///
    /// - `.metadataRefresh` upserts the whole conversation, replacing the held row outright. The
    ///   edit response carries chat metadata, not the locally-held membership flag, viewer state or
    ///   roster, so a wholesale replace would drop them.
    /// - Both mutators are last-write-wins assignments, so when the server's own echo of this edit
    ///   arrives on the stream it re-applies identical values. The local apply and the echo are the
    ///   same write, which is what keeps an edit from landing twice.
    func applyEdit(_ conversation: Conversation) {
        if let title = conversation.title {
            store.applyTitleChanged(title, in: conversation.id)
        }
        // Unconditional, unlike the others: the response is the full post-edit metadata, and a
        // cleared description arrives as nil, which has to land as a clear.
        store.applyDescriptionChanged(conversation.description ?? "", in: conversation.id)
        if let picture = conversation.picture {
            store.applyPictureChanged(picture, in: conversation.id)
        }
        if let coverPicture = conversation.coverPicture {
            store.applyCoverPictureChanged(coverPicture, in: conversation.id)
        }
        if let rules = conversation.rules {
            store.applyRulesChanged(rules, in: conversation.id)
        }
        persistConversation(conversation.id)
    }

    /// Leaves a group. The chat stays in the store — the screen the user left from is still on top and
    /// needs it to render the gate — but drops out of ``joinedGroups``, so it leaves the Chats list.
    ///
    /// `notFound` counts as having left. It means the server holds no membership to remove, so the
    /// local flag is the stale one and clearing it is what reconciles the two; throwing would leave
    /// the user in a chat the server says they are not in.
    func leave(conversationID: ConversationID) async throws {
        do {
            try await membership.leaveChat(owner: owner, conversationID: conversationID)
        } catch ErrorLeaveChat.notFound {
        }
        store.setMembership(false, in: conversationID)
        persistMembership(false, in: conversationID)
        // The server clears mute on leave, so the cached state is stale the moment the leave lands.
        // Dropping it locally keeps a rejoin from showing the old mute, and discards the version
        // with it so the rejoined chat's updates aren't swallowed as stale.
        store.clearViewerState(in: conversationID)
        persistConversation(conversationID)
        chatDrafts?.remove(for: conversationID)
        // The server clears archive with mute on leave, so the local record is stale the moment the
        // leave lands, and there is nothing to send. A hidden chat's record is deliberately left alone
        // elsewhere (rule 5).
        chatArchive?.drop(conversationID)
        syncArchiveCache()
        chatMarkedUnread?.clear(conversationID)
    }

    /// Records the signed-in user's own join or leave when a roster update names them, so a membership
    /// change made on another device reaches the gate and the chat list. Everyone else's joins and
    /// leaves are the store's business; this watches only for the user.
    ///
    /// A self-leave un-joins the chat rather than dropping it: the screen the user left from is still
    /// on top, and it needs the conversation to render the gate it just fell behind.
    private func applyRosterMembership(_ event: ConversationStreamEvent) {
        guard case .rosterChanged(let conversationID, let updates) = event else { return }
        for update in updates.sorted(by: { $0.rosterSummary.version < $1.rosterSummary.version }) {
            switch update.change {
            case .joined(let member, let chat):
                guard member.userID == selfUserID else { continue }
                let existing = self.conversation(withID: conversationID)
                let wasMember = existing.map(isMember(of:)) ?? false
                let inFlightInvite = inviteJoinsInFlight.contains(conversationID)
                let hadPendingRequest = !wasMember && !inFlightInvite && (lobbyRequests?.consume(conversationID) ?? false)
                let wasInLobby = (existing?.inLobby == true) || hadPendingRequest
                store.setMembership(true, in: conversationID)
                if var chat {
                    // `RosterUpdate.roster_summary` is authoritative for versioning; the summary
                    // embedded in the snapshot is never compared separately, so it is overwritten.
                    chat.rosterSummary = update.rosterSummary
                    store.apply(.metadataRefresh(chat))
                    persistConversation(chat)
                }
                persistMembership(true, in: conversationID)
                if !inFlightInvite, wasInLobby, !wasMember {
                    let resolved = self.conversation(withID: conversationID) ?? chat
                    if let resolved {
                        guard resolved.isPrivate,
                              !Self.joinedViaInvite(resolved, selfUserID: selfUserID),
                              !Self.joinedViaInvite(chat, selfUserID: selfUserID) else { continue }
                    }
                    let memberCount = resolved?.rosterSummary.memberCount ?? update.rosterSummary.memberCount
                    let admitter = resolved.flatMap { Self.admitterID(from: $0, selfUserID: selfUserID) }
                    emitApprovedGroupJoined(conversationID: conversationID, memberCount: memberCount, approvedBy: admitter)
                }
            case .left(let userID):
                guard userID == selfUserID else { continue }
                store.setMembership(false, in: conversationID)
                persistMembership(false, in: conversationID)
                // A leave elsewhere, a removal and a ban all arrive as the user's own leave. The server
                // clears mute and archive with the membership, as on a leave from here.
                store.clearViewerState(in: conversationID)
                persistConversation(conversationID)
                chatArchive?.drop(conversationID)
                syncArchiveCache()
            case .membershipChanged:
                // Names no user, so there is no own-membership change to record; the store has
                // already applied the summary.
                continue
            }
        }
    }

    private func persistMembership(_ isMember: Bool, in conversationID: ConversationID) {
        persist(operation: "set-group-membership") {
            try database.setGroupMembership(isMember, for: conversationID)
        }
    }

    private func emitApprovedGroupJoined(for conversation: Conversation) {
        guard conversation.isPrivate, !Self.joinedViaInvite(conversation, selfUserID: selfUserID) else { return }
        emitApprovedGroupJoined(
            conversationID: conversation.id,
            memberCount: conversation.rosterSummary.memberCount,
            approvedBy: Self.admitterID(from: conversation, selfUserID: selfUserID)
        )
    }

    private func emitApprovedGroupJoined(conversationID: ConversationID, memberCount: UInt64, approvedBy: UserID?) {
        let before = memberCount > 0 ? memberCount - 1 : 0
        Analytics.groupJoined(
            state: .success,
            error: nil,
            memberCount: before,
            gated: false,
            chatID: conversationID,
            joinMethod: .approved,
            source: nil,
            inviterID: nil,
            approvedBy: approvedBy
        )
    }

    static func joinedViaInvite(_ conversation: Conversation?, selfUserID: UserID) -> Bool {
        guard case .system(_, .userJoinedViaInvite(let userID, _)) = conversation?.lastMessage?.content else {
            return false
        }
        return userID == selfUserID
    }

    static func admitterID(from conversation: Conversation?, selfUserID: UserID) -> UserID? {
        guard case .system(_, .userJoined(let userID, let admitter)) = conversation?.lastMessage?.content,
              userID == selfUserID,
              let admitter,
              admitter != selfUserID else {
            return nil
        }
        return admitter
    }

    // MARK: - Mute

    /// Whether the chat is muted right now.
    ///
    /// Takes `date` so the caller can drive the recomputation: a timed mute lapses with no server
    /// signal, so there is no event to invalidate a cached answer and nothing may store one.
    func isMuted(conversationID: ConversationID, at date: Date = .now) -> Bool {
        conversation(withID: conversationID)?.isMuted(at: date) ?? false
    }

    /// Mutes a chat until `mute` lapses, or forever, seating the viewer state the server returns.
    /// Throws so the caller can surface the failure; nothing local moves unless the server accepted it.
    func mute(conversationID: ConversationID, _ mute: ConversationMuteState) async throws {
        let viewerState = try await viewerSettings.muteChat(owner: owner, conversationID: conversationID, mute: mute)
        applyViewerState(viewerState, in: conversationID)
    }

    /// Unmutes a chat. Its own RPC, not a mute of zero duration.
    func unmute(conversationID: ConversationID) async throws {
        let viewerState = try await viewerSettings.unmuteChat(owner: owner, conversationID: conversationID)
        applyViewerState(viewerState, in: conversationID)
    }

    /// Mutes every chat in `ids` until `mute` lapses, one call each, stopping at the first failure.
    func mute(_ ids: [ConversationID], _ mute: ConversationMuteState) async throws {
        for id in ids {
            try await self.mute(conversationID: id, mute)
        }
    }

    /// Unmutes every chat in `ids`, one call each, stopping at the first failure.
    func unmute(_ ids: [ConversationID]) async throws {
        for id in ids {
            try await unmute(conversationID: id)
        }
    }

    /// Seats a viewer state the RPC returned through the same version comparison a streamed
    /// `viewerStateChanged` goes through, so a response overtaken by the stream loses rather than
    /// reinstating the state it already replaced.
    private func applyViewerState(_ viewerState: ConversationViewerState, in conversationID: ConversationID) {
        store.applyViewerStateChanged(viewerState, in: conversationID)
        persistConversation(conversationID)
    }

    // MARK: - Archive

    /// What an archive or unarchive RPC came to.
    private enum ArchiveWriteOutcome {
        /// The server took it and returned the viewer state, and for an unarchive the chat.
        case applied(ConversationViewerState, Conversation?)
        /// The server predates archive (`UNIMPLEMENTED`). The write stays for a later launch.
        case serverLacksArchive
        /// The server refused it for good: `DENIED` or `NOT_FOUND`.
        case refused
        /// It didn't reach the server, the answer didn't come back, or the server failed it some
        /// other way. The next feed sync retries. `serverAnswered` is true when the server returned a
        /// status, which shows it takes archive RPCs even though it failed this one.
        case retryLater(serverAnswered: Bool)
    }

    /// Shows the change at once and sends it. The write stays pending in ``chatArchive`` until the
    /// server confirms it, so a send that fails offline is retried by the next feed sync.
    ///
    /// Mute has no offline path to share: it moves nothing until the server answers. Archive must
    /// show at once and survive a failed send, so it keeps its own pending writes.
    private func requestArchive(_ archive: Bool, for id: ConversationID) {
        guard let chatArchive else { return }
        chatArchive.request(archive, for: id)
        syncArchiveCache()
        sendArchiveWrite(for: id)
    }

    private func noteArchiveStateSynced() {
        chatArchive?.noteServerStateLoaded()
        syncArchiveCache()
    }

    /// Sends every write the server hasn't confirmed. Runs after each feed sync: that retries a write
    /// that failed offline, and uploads the records this device kept before the server stored
    /// archive state.
    private func flushArchiveWrites(except skipped: ConversationID? = nil) {
        guard let chatArchive else { return }
        for id in chatArchive.pending.keys where id != skipped {
            sendArchiveWrite(for: id)
        }
        chatArchive.markUploadedIfResolved()
    }

    private func sendArchiveWrite(for id: ConversationID) {
        guard let chatArchive, let archive = chatArchive.pending[id], chatArchive.canSendWrite(for: id) else { return }
        // The server already agrees, so there is nothing to send: a record the server already shows
        // as archived, or an unarchive of a chat it never archived.
        if chatArchive.hasServerState, (conversation(withID: id)?.viewerState?.isArchived ?? false) == archive {
            chatArchive.resolve(id, ifRequested: archive)
            syncArchiveCache()
            return
        }
        chatArchive.beginWrite(id)
        Task { [weak self, chatArchive] in
            let outcome = await self?.performArchiveWrite(archive, for: id)
            chatArchive.endWrite(id)
            guard let outcome, let self else { return }
            // No longer in flight, so a feed sync already out keeps this chat only through the stamp.
            self.store.noteArchiveMayHaveMoved(id)
            self.finishArchiveWrite(archive, for: id, outcome: outcome)
        }
    }

    private func performArchiveWrite(_ archive: Bool, for id: ConversationID) async -> ArchiveWriteOutcome {
        do {
            guard archive else {
                let unarchived = try await viewerSettings.unarchiveChat(owner: owner, conversationID: id)
                return .applied(unarchived.viewerState, unarchived.conversation)
            }
            return .applied(try await viewerSettings.archiveChat(owner: owner, conversationID: id), nil)
        } catch let error as ErrorArchiveChat {
            ErrorReporting.captureError(error, reason: "Failed to archive chat")
            return archiveWriteOutcome(
                error, isUnimplemented: error == .unimplemented, isRefused: error == .denied || error == .notFound,
                serverAnswered: error == .rejected || error == .unknown, in: id
            )
        } catch let error as ErrorUnarchiveChat {
            ErrorReporting.captureError(error, reason: "Failed to unarchive chat")
            return archiveWriteOutcome(
                error, isUnimplemented: error == .unimplemented, isRefused: error == .denied || error == .notFound,
                serverAnswered: error == .rejected || error == .unknown, in: id
            )
        } catch {
            ErrorReporting.captureError(error, reason: "Failed to sync chat archive")
            logger.warning("Archive write failed, retrying on the next sync", metadata: ["conversationID": "\(id)", "error": "\(error)"])
            return .retryLater(serverAnswered: false)
        }
    }

    /// Only `DENIED` and `NOT_FOUND` drop a write. Any other failure keeps it for the next sync:
    /// during the one-time upload a dropped write is a lost archive record, and a rejection such as
    /// an expired session can clear on its own. Keeping one costs a call per sync.
    private func archiveWriteOutcome(_ error: any Error, isUnimplemented: Bool, isRefused: Bool, serverAnswered: Bool, in id: ConversationID) -> ArchiveWriteOutcome {
        if isUnimplemented {
            logger.info("Server predates archive, keeping archive writes local", metadata: ["conversationID": "\(id)"])
            return .serverLacksArchive
        }
        if isRefused {
            logger.info("Server refused archive write, dropping it", metadata: ["conversationID": "\(id)", "error": "\(error)"])
            return .refused
        }
        logger.warning("Archive write failed, retrying on the next sync", metadata: ["conversationID": "\(id)", "error": "\(error)"])
        return .retryLater(serverAnswered: serverAnswered)
    }

    private func finishArchiveWrite(_ archive: Bool, for id: ConversationID, outcome: ArchiveWriteOutcome) {
        guard let chatArchive else { return }
        let wasProbe = !chatArchive.serverAnswersArchive
        switch outcome {
        case .applied(let viewerState, let chat):
            chatArchive.noteServerAnswersArchive()
            // The viewer state first: applied through the chat's metadata, the archive change
            // wouldn't be stamped as a move (see `ConversationStore.archiveMoved(since:)`).
            applyViewerState(viewerState, in: id)
            if let chat {
                store.apply(.metadataRefresh(chat))
                persistConversation(chat)
            }
            chatArchive.resolve(id, ifRequested: archive)
            // An archived group's updates weren't followed, so its transcript is behind.
            if !archive, conversation(withID: id)?.type == .group {
                catchUpUnarchivedGroup(id)
            }
        case .serverLacksArchive:
            chatArchive.noteServerLacksArchive()
        case .refused:
            chatArchive.noteServerAnswersArchive()
            chatArchive.resolve(id, ifRequested: archive)
        case .retryLater(let serverAnswered):
            // A rejected write mustn't hold back the rest behind it: the status shows the RPC exists.
            if serverAnswered {
                chatArchive.noteServerAnswersArchive()
            }
        }
        syncArchiveCache()
        // The first answer shows the server takes archive writes, so the ones held back go now. A
        // probe that failed waits for the next sync like any other failed write, unless the user
        // changed their mind (below).
        if wasProbe, chatArchive.serverAnswersArchive {
            flushArchiveWrites(except: id)
        }
        // The user changed their mind while this one was in flight.
        if let next = chatArchive.pending[id], next != archive {
            sendArchiveWrite(for: id)
        }
        chatArchive.markUploadedIfResolved()
    }

    /// Writes the chats the list shows as archived to the cache the extensions read, and moves
    /// FollowArchive if the open chat's archive state changed.
    private func syncArchiveCache() {
        defer { updateArchiveFollow() }
        guard let chatArchive else { return }
        var archived: [ConversationID: Date] = [:]
        for conversation in chatListSource where isArchived(conversation) {
            archived[conversation.id] = conversation.viewerState?.archive?.archivedAt ?? .now
        }
        for (id, archive) in chatArchive.pending where archive && archived[id] == nil {
            archived[id] = .now
        }
        // Before a server read, the last session's cache knows more than a chat list not loaded yet.
        if !chatArchive.hasServerState {
            for id in chatArchive.cachedIDs where chatArchive.pending[id] != false && archived[id] == nil {
                archived[id] = .now
            }
        }
        chatArchive.updateCache(archived)
    }

    /// The group `event` unarchives, if any: a viewer state without archive for a group held as
    /// archived. Read before the store applies the event.
    private func groupLeavingArchive(_ event: ConversationStreamEvent) -> ConversationID? {
        guard case .viewerStateChanged(let id, let viewerState) = event, !viewerState.isArchived,
              let held = conversation(withID: id), held.type == .group,
              held.viewerState?.isArchived == true else { return nil }
        return id
    }

    /// Catches an unarchived group's transcript up from its held cursor. Its updates weren't
    /// followed while it was archived.
    private func catchUpUnarchivedGroup(_ id: ConversationID) {
        Task { [weak self] in
            await self?.catchUp(conversationID: id)
        }
    }

    /// Catches the open chat up from its held cursor when it's an archived group, once the stream
    /// follows it. Its opening page can land before the follow takes, and the stream carried nothing
    /// for it until then. A chat holding no cursor yet waits for that page instead: a delta from zero
    /// would re-pull its whole history.
    private func catchUpOpenArchivedGroup() {
        guard let id = visibleConversationID, let conversation = conversation(withID: id),
              conversation.type == .group, isArchived(conversation),
              store.appliedCursor(for: id) > 0 else { return }
        Task { [weak self] in
            await self?.catchUp(conversationID: id)
        }
    }

    // MARK: - FollowArchive

    /// Tells ``archiveFollow`` whether the chat on screen is an archived group.
    private func updateArchiveFollow() {
        guard let id = visibleConversationID, let conversation = conversation(withID: id) else {
            archiveFollow.isArchivedGroupVisible = false
            return
        }
        archiveFollow.isArchivedGroupVisible = conversation.type == .group && isArchived(conversation)
    }

    /// Reads the archived groups anyway when a follow goes unanswered, so a server that never acks
    /// leaves them no staler than the read. Catches up no open chat: without an ack, nothing says
    /// the stream carries it.
    private func readArchivedGroupsUnanswered() {
        logger.info("Archive follow unanswered, reading the archived groups anyway")
        Task { await reloadArchivedGroups() }
    }

    /// Re-reads the archived groups once the stream follows them, so none is behind an update sent
    /// before the follow took. Merges without pruning: the archived folder alone says nothing about
    /// the groups it omits.
    private func reloadArchivedGroups() async {
        let mark = store.groupFeedMark
        let headGeneration = heldHeads.generation
        let groups: [Conversation]
        do {
            groups = try await fetching.getGroupChatFeed(owner: owner, folder: .archived)
        } catch {
            logger.warning("Failed to reload archived groups", metadata: ["error": "\(error)"])
            ErrorReporting.captureError(error, reason: "Failed to reload archived groups")
            return
        }
        mergeGroups(groups, requestedAt: mark, operation: "merge-archived-groups")
        heldHeads.record(groups.map(\.id), readAt: headGeneration)
    }

    /// Upserts `groups` and records them as joined, dropping none: for a read that may omit groups
    /// the user is still in.
    private func mergeGroups(_ groups: [Conversation], requestedAt mark: UInt64, operation: String) {
        store.mergeGroupFeed(groups, requestedAt: mark)
        persistChanges(operation: operation) {
            try database.replaceGroupFeed(groups.filter { store.isMember(of: $0) }.map(withStoreMembers), departed: [])
        }
        syncArchiveCache()
    }

    // MARK: - Backfill

    /// How many conversations backfill at once. The transcripts are wanted soon, not instantly — a
    /// login with a large feed must not open a round trip per chat at the same moment as the balance,
    /// rates, and history syncs it shares the launch with.
    private static let backfillConcurrency = 4

    /// Brings every conversation in a freshly-loaded feed up to the server's head, so a transcript is
    /// there when the chat is opened rather than fetched on arrival.
    ///
    /// Without this, chat history is only ever fetched by opening a chat, and each fresh login —
    /// switching accounts included — starts from a per-owner database with no messages in it at all.
    /// Ported from Android's `FeedSyncDelegate`, branch order included: a cursor that lags is streamed
    /// forward from where it sits, and only a conversation holding nothing falls back to the newest
    /// page. Reversing that would spend a `GetDelta(after: 0)` re-pulling whole histories.
    private func backfillMessages(for conversations: [Conversation]) async {
        // Deduped by id: the feed loads by type, and a conversation reported under more than one type
        // must not queue its transcript twice.
        var seen: Set<ConversationID> = []
        let work = conversations.compactMap { conversation -> BackfillQueue.Item? in
            guard seen.insert(conversation.id).inserted else { return nil }
            return backfill(for: conversation).map { BackfillQueue.Item(conversationID: conversation.id, kind: $0) }
        }
        guard !work.isEmpty else { return }
        logger.info("Backfilling chat history", metadata: [
            "conversations": "\(work.count)",
            "delta": "\(work.filter { $0.kind == .delta }.count)",
        ])

        backfillQueue.enqueue(work)

        // A fixed number of workers draw from the shared queue, so it drains at a steady width instead
        // of in lock-stepped batches, and a chat opened meanwhile can leave the queue early. A call
        // that arrives while workers are running only tops them up to the width.
        let workers = backfillQueue.claimWorkers(limit: Self.backfillConcurrency)
        await withTaskGroup(of: Void.self) { group in
            for _ in 0..<workers {
                group.addTask { await self.drainBackfillQueue() }
            }
        }
    }

    private func drainBackfillQueue() async {
        defer { backfillQueue.releaseWorker() }
        while let item = backfillQueue.popNext() {
            await perform(item)
        }
    }

    private func perform(_ item: BackfillQueue.Item) async {
        switch item.kind {
        case .delta:      await catchUp(conversationID: item.conversationID)
        case .newestPage: await loadMessages(for: item.conversationID)
        }
    }

    /// The work one conversation needs, or `nil` when its transcript is already current — or is
    /// already being fetched by the open chat, whose own load lands the same page.
    private func backfill(for conversation: Conversation) -> BackfillQueue.Kind? {
        let conversationID = conversation.id
        guard !messageLoadsInFlight.contains(conversationID) else { return nil }

        // The cursor, not the presence of messages, is what says whether a transcript was ever pulled:
        // the feed persists each conversation's last-message preview as a message row before this runs,
        // so "holds a message" is true for nearly every chat in a feed the client has otherwise never
        // fetched. Only a newest page or an applied delta seats a cursor.
        let cursor = store.appliedCursor(for: conversationID)
        guard cursor > 0 else { return .newestPage }
        // A zero head means the server reported no sequence for this chat — nothing to compare against.
        return conversation.latestEventSequence > cursor ? .delta : nil
    }

    // MARK: - Persistence

    /// Mirrors a stream event into the local cache. Reads from the store's
    /// post-`apply` state so monotonic rules (read pointers) hold.
    private func persist(event: ConversationStreamEvent) {
        switch event {
        case .chatEvents(let conversationID, let events):
            // Read before the write: the newest stored id is the analytics watermark,
            // and after the upsert it would already include this batch.
            let countedThrough = (try? database.newestMessageID(conversationID: conversationID)) ?? nil
            let (reconciled, pairs) = reconciledForPersist(events.flatMap { $0.mutations.map(\.message) }, in: conversationID)
            // Messages + the advanced cursor persist atomically. `store.apply` already advanced the
            // in-memory cursor optimistically, so if this write rolls back, re-seat the cursor to the
            // persisted value and catch up — otherwise the un-persisted messages are skipped by the next
            // GetDelta and lost (the store no longer holds a confirmed copy).
            let outcome = persistChanges(operation: "apply-chat-events", scope: .messages(reconciled.map(\.id), in: conversationID)) {
                try database.persistMessages(reconciled, cursor: store.appliedCursor(for: conversationID), conversationID: conversationID)
            }
            if outcome.succeeded {
                commitReconciled(pairs, in: conversationID)
                receipts.countReceived(reconciled, countedThrough: countedThrough, delivery: .live)
                chatCashBills?.handleLive(reconciled, in: conversationID, storedThrough: countedThrough)
                photoPrefetcher?.handleLive(
                    reconciled,
                    in: conversationID,
                    isGroup: conversation(withID: conversationID)?.type == .group,
                    countedThrough: countedThrough
                )
            } else {
                store.reseatCursor((try? database.catchupCursor(conversationID: conversationID)) ?? 0, for: conversationID)
                // The bill watch decides only after a successful write, so the catch-up is its only chance.
                scheduleGapCatchUp(conversationID, offersRecoveredBill: true)
            }
            if outcome != .unchanged {
                refreshFeedPreview(for: conversationID)
            }
            persistConversation(conversationID)
        case .metadataRefresh(let conversation):
            persistConversation(conversation)
            // A conversation entering the feed (e.g. re-hydrated after a stale feed snapshot dropped it)
            // regains its preview from the retained rows.
            refreshFeedPreview(for: conversation.id)
        case .lastActivityChanged(let conversationID, _),
             .readPointersChanged(let conversationID, _):
            persistConversation(conversationID)
        case .rosterChanged(let conversationID, _):
            // Persists whatever the store now holds: the roster patch it already folded into the
            // chat's member list and summary. A self-join's own snapshot arrives after this, from
            // `applyRosterMembership`, which persists it itself.
            persistConversation(conversationID)
            refreshFeedPreview(for: conversationID)
        case .viewerStateChanged(let conversationID, _):
            // Mute is cached so a chat restored cold renders muted rather than flickering unmuted
            // until the next metadata fetch — the same reason the roster summary is cached.
            persistConversation(conversationID)
        case .titleChanged(let conversationID, _),
             .pictureChanged(let conversationID, _),
             .coverPictureChanged(let conversationID, _):
            // Cached like the roster summary/mute above, so a cold restore shows the edited
            // title/picture rather than the stale one until the next full metadata fetch.
            persistConversation(conversationID)
        case .rulesChanged(let conversationID, _):
            // Rules are cached with the conversation, so a cold restore gates join/speak on the
            // edited rules rather than the stale ones.
            persistConversation(conversationID)
        case .pinsChanged(let conversationID, _, let summary):
            // The database applies the same strictly-newer rule as the store, so a stale or re-delivered
            // update never overwrites the stored pins.
            persist(operation: "apply-pin-summary") { try database.applyPinSummary(summary, for: conversationID) }
        case .paymentRequestsChanged:
            // Request state is session-only and refetched; nothing to persist.
            break
        case .descriptionChanged:
            // Description isn't persisted, so there is nothing to write. Fold this into the
            // title/picture case above if it gains a column.
            break
        case .typingChanged:
            break
        case .reactionsChanged:
            // Written by `reactions`, which also holds the taps the update has to merge with.
            break
        case .lobbyChanged:
            // Lobby membership is not cached; no consumer holds it yet.
            break
        }
    }

    /// Adopt pending sends' client ids onto server echoes, so the persisted confirmed rows keep each
    /// send's identity and the echo collapses onto the pending row instead of duplicating it. An echo
    /// carrying the client id it was sent with matches that send exactly; one without it matches by
    /// content, and only when its server id is *fresh* (not already persisted), so an identical
    /// re-delivery can't steal a send. Returns the enriched messages plus the matched pairs; the caller
    /// drops the matched pendings — via ``commitReconciled(_:in:)`` — only after the write persisting
    /// the batch succeeds, so a failed write never loses a send from the transcript.
    private func reconciledForPersist(_ messages: [ConversationMessage], in conversationID: ConversationID) -> (messages: [ConversationMessage], reconciled: [(clientID: UUID, confirmedID: MessageID)]) {
        // No pending send to reconcile against → skip the per-message existence probes (the common
        // receive/catch-up path, where every server message would otherwise cost a DB read).
        guard store.hasPendingMessages(for: conversationID) else { return (messages, []) }
        var claimed: Set<UUID> = []
        var pairs: [(clientID: UUID, confirmedID: MessageID)] = []
        let enriched = messages.map { message in
            guard message.clientMessageID == nil,
                  message.senderClientMessageID != nil
                    || !((try? database.messageExists(id: message.id, conversationID: conversationID)) ?? true),
                  let clientID = store.pendingMatch(for: message, in: conversationID, excluding: claimed)
            else { return message }
            claimed.insert(clientID)
            pairs.append((clientID, message.id))
            var reconciled = message
            reconciled.clientMessageID = clientID
            return reconciled
        }
        return (enriched, pairs)
    }

    /// Drop the pending rows whose echoes just persisted, re-anchoring later still-pending sends, and
    /// settle each send as its own reply would: the echo proves the server has it, and the reply may
    /// still be in flight or may already have failed.
    private func commitReconciled(_ pairs: [(clientID: UUID, confirmedID: MessageID)], in conversationID: ConversationID) {
        for pair in pairs {
            store.dropPending(clientMessageID: pair.clientID, confirmedAt: pair.confirmedID, in: conversationID)
            // The echo proves the server holds the text, so its check has nothing left to gate.
            gatedTextSends.removeValue(forKey: pair.clientID)
            failedSends?.didSucceed(clientMessageID: pair.clientID)
            if let chip = pendingMediaChips.removeValue(forKey: pair.clientID) {
                chip.progress.finish()
                keepSentImage(chip.image, clientMessageID: pair.clientID)
                pendingMedia?.remove(clientMessageID: pair.clientID)
            }
        }
    }

    /// Recompute the feed row's preview from the newest persisted *visible* message (the store no longer
    /// holds the confirmed transcript to derive it from).
    func refreshFeedPreview(for conversationID: ConversationID) {
        let visible = (try? database.latestMessage(conversationID: conversationID)) ?? nil
        // A newest row that is itself invisible (a tombstone) is the one case the preview must regress —
        // the never-regress guard would otherwise keep showing the deleted content.
        let newestID = (try? database.newestMessageID(conversationID: conversationID)) ?? nil
        let newestIsTombstone: Bool = {
            guard let newestID, let visible else { return false }
            return newestID.value > visible.id.value
        }()
        store.setFeedPreview(visible, in: conversationID, force: newestIsTombstone)
    }

    /// Persists the store's current version of a conversation. No-ops for
    /// conversations the store doesn't know yet.
    func persistConversation(_ conversationID: ConversationID) {
        guard let conversation = store.conversation(withID: conversationID) else { return }
        persistConversation(conversation)
    }

    private func persistConversation(_ conversation: Conversation) {
        // The one message row this writes is the chat's last message.
        let scope: MessageWriteScope = conversation.lastMessage.map { .messages([$0.id], in: conversation.id) } ?? .conversation(conversation.id)
        persistChanges(operation: "upsert-conversation", scope: scope) { try database.upsertConversation(withStoreMembers(conversation)) }
    }

    /// A server copy carrying the store's roster: a group's whole member list and its summary, and any
    /// other chat's self READ pointer merged over the held one. A group's server list is only part of
    /// the roster, and the store merges it over the members this device already knows; the database
    /// replaces a conversation's members on every write, so writing the server list would drop those
    /// members from the cache, writing an older summary would load the old count at the next launch, and
    /// a copy behind the held pointer would roll the cached one back until the next feed sync. Call
    /// after the copy has been applied to the store.
    private func withStoreMembers(_ conversation: Conversation) -> Conversation {
        guard conversation.type == .group,
              let stored = store.conversation(withID: conversation.id) else {
            return store.mergingSelfReadPointer(into: conversation)
        }
        var conversation = conversation
        conversation.members = stored.members
        conversation.rosterSummary = stored.rosterSummary
        return conversation
    }

    /// - Parameter scope: the message rows the write touches, for a message-write operation.
    @discardableResult
    func persist(operation: String, scope: MessageWriteScope = .allConversations, _ write: () throws -> Void) -> Bool {
        guard attempt(operation: operation, write) else { return false }
        // A successful confirmed-message write invalidates the DB-backed transcript window; report it
        // so the window re-reads and the views observing `messageRevision` re-evaluate.
        if Self.messageWriteOperations.contains(operation) {
            noteMessageWrite(scope)
        }
        return true
    }

    /// What a write that reports its own effect did to the stored messages.
    enum PersistOutcome {
        case changed
        /// Succeeded without changing a message row: a re-delivery of rows already stored.
        case unchanged
        case failed

        var succeeded: Bool {
            switch self {
            case .changed, .unchanged: true
            case .failed:              false
            }
        }
    }

    /// Runs a write that returns whether it changed a message row, bumping `messageRevision` only
    /// when it did. A catch-up that re-fetches what the notification extension already stored then
    /// redraws nothing, instead of invalidating every chat row's unread count once per batch.
    ///
    /// - Parameter scope: the message rows the write touches. Pass nil when the caller reports the
    ///   write itself, once for several writes.
    @discardableResult
    func persistChanges(operation: String, scope: MessageWriteScope? = .allConversations, _ write: () throws -> Bool) -> PersistOutcome {
        var changed = false
        guard attempt(operation: operation, { changed = try write() }) else { return .failed }
        guard changed else { return .unchanged }
        if let scope {
            noteMessageWrite(scope)
        }
        return .changed
    }

    private func attempt(operation: String, _ write: () throws -> Void) -> Bool {
        do {
            try write()
            return true
        } catch {
            logger.error("Failed to persist conversation state", metadata: [
                "operation": "\(operation)",
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Failed to persist conversation state [\(operation)]")
            return false
        }
    }

    /// Persist operations that write confirmed messages — the ones that must bump `messageRevision`.
    ///
    /// The live-event, catch-up, conversation and feed writes go through ``persistChanges(operation:_:)``
    /// instead, which bumps only when a row changed: they run on every launch and stream event, and
    /// mostly rewrite rows already stored.
    private static let messageWriteOperations: Set<String> = [
        "upsert-messages", "load-messages", "load-older",
        "send-message", "send-media-message", "send-payment-request", "reset-resync", "edit-message", "delete-message",
    ]

    // MARK: - Names

    /// Counterpart name shown when neither the synced contacts, the feed, nor a
    /// shared phone number provides one.
    nonisolated static let fallbackCounterpartName = Conversation.fallbackCounterpartName

    /// The counterpart's name for a conversation: the synced contact's
    /// address-book name, else the server-provided member name from the feed,
    /// else the counterpart's shared phone number, else a generic fallback.
    /// Tip DMs skip the contact lookup — their derived ids can never match a
    /// contact's, so the directory scan is a guaranteed miss.
    func displayName(for conversation: Conversation) -> String {
        conversation.displayName(selfUserID: selfUserID, contactName: contactName(for:))
    }

    /// The feed row's last-message line: the typing indicator while the
    /// counterpart types, the message text, or the cash summary, attributed to
    /// whoever wrote it. `currencyName` resolves a mint to its display name; nil —
    /// or the reserve, whose formatted amount already names itself — drops the
    /// "of …" suffix. `knownAuthors` names a group sender the chat's roster subset leaves out.
    /// `viewerAmount` restates a payment in the display currency. `requestTitle` is a payment
    /// request's title as the viewer reads it, nil while it isn't loaded or can't be opened.
    /// `requestSubject` names a request with no title on its "sent request for …" line only, like a
    /// collection's "$10 each".
    func lastMessagePreview(
        for conversation: Conversation,
        knownAuthors: KnownAuthorDirectory.Snapshot = .empty,
        viewerAmount: (ExchangedFiat) -> FiatAmount = { $0.nativeAmount },
        requestTitle: (PaymentRequestID) -> String? = { _ in nil },
        requestSubject: (PaymentRequestID) -> String? = { _ in nil },
        isValidRequest: (PaymentRequestID, UserID?) -> Bool = { _, _ in true },
        currencyName: (PublicKey) -> String?
    ) -> String? {
        if isCounterpartTyping(in: conversation.id) {
            return "Typing…"
        }
        guard let message = conversation.lastMessage else { return nil }
        return messagePreview(
            message,
            in: conversation,
            knownAuthors: knownAuthors,
            viewerAmount: viewerAmount,
            requestTitle: requestTitle,
            requestSubject: requestSubject,
            isValidRequest: isValidRequest,
            currencyName: currencyName
        )
    }

    /// One message as a line of text, attributed to whoever wrote it: what the feed row shows for
    /// the last message, and what the long-press preview shows for each of the last few.
    func messagePreview(
        _ message: ConversationMessage,
        in conversation: Conversation,
        knownAuthors: KnownAuthorDirectory.Snapshot = .empty,
        viewerAmount: (ExchangedFiat) -> FiatAmount = { $0.nativeAmount },
        requestTitle: (PaymentRequestID) -> String? = { _ in nil },
        requestSubject: (PaymentRequestID) -> String? = { _ in nil },
        isValidRequest: (PaymentRequestID, UserID?) -> Bool = { _, _ in true },
        attributed: Bool = true,
        currencyName: (PublicKey) -> String?
    ) -> String? {
        let isFromSelf = message.isFromSelf(selfUserID)
        // Unattributed lines drop the "You:" / "Name:" prefix: the preview's bubble side and sender
        // label already say who wrote them.
        let senderName = attributed
            ? groupSenderName(for: message, in: conversation, isFromSelf: isFromSelf, knownAuthors: knownAuthors)
            : nil

        switch message.content {
        case .text(let text):
            // A bare prefix says less than no line at all, so an empty body previews as nothing.
            guard !text.isEmpty else { return nil }
            let text = InviteLinkText.redacting(text)
            if isFromSelf && attributed { return "You: \(text)" }
            guard let senderName else { return text }
            return "\(senderName): \(text)"

        case .cash(let amount) where message.isSharePayment:
            // A share of a request: who paid whom, with the request's title when it can be read
            // and belongs to this chat and creator.
            let paid = viewerAmount(amount).formattedDroppingZeroFraction()
            let subject = message.paymentRequestID.flatMap { id -> String? in
                guard let receiver = message.cashReceiverID, isValidRequest(id, receiver) else { return nil }
                return requestTitle(id)
            }.map { " for \($0)" } ?? ""
            if isFromSelf { return "You paid \(paid)\(subject)" }
            let payer = message.senderID.flatMap { noticeUserName(for: $0, in: conversation, knownAuthors: knownAuthors) } ?? "Someone"
            // No receiver means no creator to check the request against, so no title either.
            guard let receiver = message.cashReceiverID else { return "\(payer) paid \(paid)" }
            let creator = receiver == selfUserID
                ? "you"
                : noticeUserName(for: receiver, in: conversation, knownAuthors: knownAuthors) ?? "Someone"
            return "\(payer) paid \(creator) \(paid)\(subject)"

        case .cash(let amount):
            let formatted = viewerAmount(amount).formatted()
            // The reserve would read "$1.00 of Dollars" — the amount alone already says it.
            var label: String
            if amount.mint != .usdf, let name = currencyName(amount.mint) {
                label = "\(formatted) of \(name)"
            } else {
                label = formatted
            }
            if message.cashPayments.count >= 2 {
                label += " to \(message.cashPayments.count) people"
            }
            let isTip = message.cashAction == .tipped
            if let senderName {
                return isTip ? "\(senderName) tipped \(label)" : "\(senderName) sent \(label)"
            }
            if isFromSelf {
                return isTip ? "You tipped \(label)" : "You sent \(label)"
            }
            // "You received" holds only where the cash came to the viewer. In a group it went to
            // the chat and the viewer may have got none of it, so the amount stands on its own.
            return conversation.type == .group ? label : "You received \(label)"

        case .media(_, let caption):
            let body = ChatMediaStrings.listPreview(caption: caption)
            if isFromSelf && attributed { return "You: \(body)" }
            guard let senderName else { return body }
            return "\(senderName): \(body)"

        case .deleted:
            return nil

        case .system(let fallbackText, let event):
            // Server-authored, so no sender prefix; a blank one previews as nothing, like an empty body.
            guard !fallbackText.isEmpty else { return nil }
            return SystemNoticeStrings.text(
                for: event,
                fallbackText: fallbackText,
                selfID: selfUserID,
                nameOf: { noticeUserName(for: $0, in: conversation, knownAuthors: knownAuthors) }
            )

        case .widget(.shareProfile):
            // The server sends it; no user is the sender to name.
            return "Shared a profile"

        case .widget(.paymentRequest(let id)):
            // A forged or mismatched widget (another chat's request or a different creator)
            // previews as nothing, matching how the transcript rejects it as unsupported.
            guard isValidRequest(id, message.senderID) else { return nil }
            // A title that hasn't loaded or won't open drops the "for …" rather than blanking the line.
            let subject = (requestTitle(id) ?? requestSubject(id)).map { " for \($0)" } ?? ""
            if isFromSelf { return "You sent request\(subject)" }
            // `senderName` is nil in a DM because the row title already names the counterpart; resolve
            // the requester here so an incoming DM request previews like a group's instead of blanking.
            let requester = senderName ?? (
                conversation.type == .group
                    ? nil
                    : message.senderID.flatMap { noticeUserName(for: $0, in: conversation, knownAuthors: knownAuthors) }
            )
            guard let requester else { return nil }
            let firstName = requester.split(separator: " ").first.map(String.init) ?? requester
            return "\(firstName) sent request\(subject)"

        case .widget(.unrecognized):
            return nil

        case .encrypted:
            // No plaintext to preview -- the row still surfaces (it's still the newest activity),
            // just with a blank subtitle, same as an empty text body above.
            return nil
        }
    }

    /// The group senders of `conversations`' last messages that neither their chat's roster nor
    /// `knownAuthors` can name, in feed order and without repeats — what the Chats list asks
    /// ``KnownAuthorDirectory/resolve(_:)`` for. A system notice has no sender, so the users it names
    /// count in their place.
    func unnamedLastMessageSenders(
        in conversations: [Conversation],
        knownAuthors: KnownAuthorDirectory.Snapshot
    ) -> [UserID] {
        var seen: Set<UserID> = []
        return conversations.flatMap { conversation -> [UserID] in
            guard conversation.type == .group, let message = conversation.lastMessage else { return [] }
            let noticeIDs = message.systemNoticeUserIDs(excluding: selfUserID).filter { userID in
                let member = noticeMember(for: userID, in: conversation, knownAuthors: knownAuthors)
                return member?.displayName.isEmpty ?? true
            }
            if !noticeIDs.isEmpty { return noticeIDs.filter { seen.insert($0).inserted } }
            guard let senderID = message.senderID,
                  !message.isFromSelf(selfUserID),
                  groupSenderName(for: message, in: conversation, isFromSelf: false, knownAuthors: knownAuthors) == nil,
                  seen.insert(senderID).inserted
            else { return [] }
            return [senderID]
        }
    }

    /// The name a system notice calls `userID`, or `nil` when neither the chat's roster nor
    /// `knownAuthors` has them; a member with no name or handle gets the generic fallback.
    private func noticeUserName(
        for userID: UserID,
        in conversation: Conversation,
        knownAuthors: KnownAuthorDirectory.Snapshot
    ) -> String? {
        noticeMember(for: userID, in: conversation, knownAuthors: knownAuthors)
            .map(ConversationLoadCoordinator.attributionName(for:))
    }

    /// The roster's member for `userID`, else the directory's, preferring whichever has a name.
    private func noticeMember(
        for userID: UserID,
        in conversation: Conversation,
        knownAuthors: KnownAuthorDirectory.Snapshot
    ) -> ConversationMember? {
        let rostered = conversation.members.first { $0.userID == userID }
        if let rostered, !rostered.displayName.isEmpty { return rostered }
        return knownAuthors.membersByUserID[userID] ?? rostered
    }

    /// The name a group row attributes its last message to, or `nil` when it should carry no
    /// attribution: the viewer's own message is covered by "You", and a DM's other party is what
    /// the row is already titled after. A sender the chat's roster subset omits is named from
    /// `knownAuthors`, and left unattributed until the directory has a name for them.
    func groupSenderName(
        for message: ConversationMessage,
        in conversation: Conversation,
        isFromSelf: Bool,
        knownAuthors: KnownAuthorDirectory.Snapshot
    ) -> String? {
        guard conversation.type == .group, !isFromSelf, let senderID = message.senderID else {
            return nil
        }
        let rosterName = conversation.members.first { $0.userID == senderID }?.displayName
        if let rosterName, !rosterName.isEmpty {
            return rosterName
        }
        let knownName = knownAuthors.membersByUserID[senderID]?.displayName
        return (knownName?.isEmpty ?? true) ? nil : knownName
    }

    func displayName(forConversationID conversationID: ConversationID) -> String {
        if let conversation = store.conversation(withID: conversationID) {
            return displayName(for: conversation)
        }
        return contactName(for: conversationID) ?? Self.fallbackCounterpartName
    }

    /// Seed values for the profile screen while the live profile loads: the
    /// counterpart's current name, handle, and avatar blurhash from the open
    /// conversation.
    func counterpartSeed(forUserID userID: UserID) -> CounterpartSeed {
        let member = conversations.flatMap(\.members).first { $0.userID == userID }
        return CounterpartSeed(
            name: member.flatMap { $0.displayName.isEmpty ? nil : $0.displayName },
            username: member?.username,
            imageData: nil,
            blurhash: member?.profilePicture?.thumbnailBlurhash
        )
    }

    /// The tip DM with `userID`, or nil when the viewer has none — what the counterpart's profile
    /// asks so it knows whether there is a chat to mute.
    ///
    /// Matched against the roster rather than through `counterpart(excluding:)`, which falls back to
    /// the first member and would answer a malformed single-member chat with the viewer themselves.
    /// Hidden chats are excluded: a blocked counterpart's DM is off the feed, and muting a chat the
    /// user can't see is not a control worth offering.
    func tipDM(withUserID userID: UserID) -> Conversation? {
        guard userID != selfUserID else { return nil }
        return conversations.first { conversation in
            conversation.type == .tipDm
                && !conversation.isHidden
                && conversation.members.contains { $0.userID == userID }
        }
    }

    /// The ID of the tip DM with `userID`, or nil when the chat hasn't started. The single "chat
    /// started" rule: the visible DM. Hidden chats are excluded, and a block takes precedence anyway.
    func tipDMID(withUserID userID: UserID) -> ConversationID? {
        tipDM(withUserID: userID)?.id
    }

    private func contactName(for conversationID: ConversationID) -> String? {
        guard let name = contactNaming.contactDisplayName(forDMChat: conversationID),
              !name.isEmpty else {
            return nil
        }
        return name
    }

    // MARK: - Conversation

    func messages(for conversationID: ConversationID) -> [ConversationMessage] {
        windowedMessages(for: conversationID, limit: Self.recentWindow)
    }

    /// Bumped after every successful confirmed-message DB write, so the views that read the transcript
    /// from the DB, not the store, re-evaluate. Pending-overlay changes re-fire through the store
    /// directly. The cached transcript window is not keyed on this: ``noteMessageWrite(_:)`` drops or
    /// patches it only for the conversation a write touched.
    private(set) var messageRevision = 0

    /// Batch writes of each running catch-up, reported once when the run ends.
    @ObservationIgnored private var catchUpWrites: [ConversationID: [MessageID]] = [:]

    /// Own sends the server has confirmed this session, per chat. Observed by the jump badge, which
    /// reads a rise as the viewer having caught up with the transcript.
    private(set) var confirmedOwnSendCounts: [ConversationID: Int] = [:]

    /// Forces the transcript to re-read its window. `persist(operation:)` does this for database
    /// writes; an overlay change writes nothing, so it has to say so explicitly.
    func bumpMessageRevision() {
        noteMessageWrite(.allConversations)
    }

    /// The message rows a confirmed write touched.
    enum MessageWriteScope {
        /// Unknown, or across the feed: every chat's window re-reads.
        case allConversations
        /// One chat's rows may have been removed or rewritten wholesale: its window re-reads.
        case conversation(ConversationID)
        /// Exactly these rows of one chat were inserted or rewritten.
        case messages([MessageID], in: ConversationID)
    }

    /// Reports a confirmed write: bumps ``messageRevision`` and brings the cached transcript window up
    /// to date. A write to another chat leaves the window alone, and a write of a few rows to the
    /// window's own chat patches those rows in, so neither re-decodes the whole window.
    func noteMessageWrite(_ scope: MessageWriteScope) {
        messageRevision &+= 1
        guard let cached = confirmedWindowCache else { return }
        switch scope {
        case .allConversations:
            confirmedWindowCache = nil
        case .conversation(let conversationID):
            if cached.key.conversationID == conversationID {
                confirmedWindowCache = nil
            }
        case .messages(let messageIDs, let conversationID):
            guard cached.key.conversationID == conversationID else { return }
            confirmedWindowCache = patchedWindowCache(cached, writing: messageIDs)
        }
    }

    /// `cached` with the rows of `messageIDs` re-read, or nil when re-reading the window is cheaper
    /// or a read fails.
    private func patchedWindowCache(
        _ cached: (key: ConfirmedWindowKey, messages: [ConversationMessage]),
        writing messageIDs: [MessageID]
    ) -> (key: ConfirmedWindowKey, messages: [ConversationMessage])? {
        let key = cached.key
        do {
            // An anchored window starts at its anchor. The newest-N window starts at the oldest of the
            // newest N stored rows, which an arrival moves up.
            let lowerBound = try key.startID ?? database.newestWindowFloor(conversationID: key.conversationID, limit: key.limit)
            let inWindow = messageIDs.filter { id in lowerBound.map { id.value >= $0 } ?? true }
            // Re-reading most of the window row by row costs more than one window read.
            guard inWindow.count * 4 <= max(cached.messages.count, 4) else { return nil }
            let rows = try database.messages(conversationID: key.conversationID, ids: inWindow)
            // A row gone from the newest-N window lets a fresh read pull an older row in to fill the
            // limit, which a patch can't see, so re-read instead.
            guard key.startID != nil || rows.count == inWindow.count else { return nil }
            return (key, Self.patchedWindow(cached.messages, written: inWindow, rows: rows, from: lowerBound))
        } catch {
            return nil
        }
    }

    /// A confirmed window after a write: `window` with every `written` row replaced by its stored copy
    /// in `rows` (dropped when absent, inserted in id order when new), and every row below
    /// `lowerBound` dropped. Equal to a fresh window read when `window` was current before the write
    /// and `written` lists every row the write touched.
    static func patchedWindow(
        _ window: [ConversationMessage],
        written: [MessageID],
        rows: [ConversationMessage],
        from lowerBound: UInt64?
    ) -> [ConversationMessage] {
        // `window` is in ascending id order, so each written row is found by binary search and the
        // patch costs O(written · log window) plus the array shifts, not a pass over every row.
        var patched = window
        if let lowerBound {
            patched.removeFirst(insertionIndex(of: lowerBound, in: patched))
        }
        let stored = Dictionary(rows.map { ($0.id.value, $0) }, uniquingKeysWith: { _, last in last })
        for id in Set(written.map(\.value)) {
            if let lowerBound, id < lowerBound { continue }
            let index = insertionIndex(of: id, in: patched)
            let present = index < patched.count && patched[index].id.value == id
            switch (present, stored[id]) {
            case (true, let row?):  patched[index] = row
            case (true, nil):       patched.remove(at: index)
            case (false, let row?): patched.insert(row, at: index)
            case (false, nil):      break
            }
        }
        return patched
    }

    /// The first index in `messages` (ascending by id) whose id is not below `id`.
    private static func insertionIndex(of id: UInt64, in messages: [ConversationMessage]) -> Int {
        var low = 0
        var high = messages.count
        while low < high {
            let mid = (low + high) / 2
            if messages[mid].id.value < id { low = mid + 1 } else { high = mid }
        }
        return low
    }

    /// Set when a mutation needs to be reported to the person who made it. The screen presents it
    /// and clears it. `nil` means there is nothing to report.
    var mutationAlert: MutationAlert?

    /// A mutation the user has to be told about, because the transcript alone will not explain it.
    struct MutationAlert: Equatable, Identifiable {
        enum Kind: String, Equatable {
            /// Another client's change won; the transcript now shows that change, not this one.
            case conflict
            /// The request never applied; the transcript has reverted.
            case failure
        }

        let action: MessageCapability
        let kind: Kind

        var id: String { "\(action.rawValue)-\(kind.rawValue)" }

        var title: String {
            switch kind {
            case .conflict: "Message Changed"
            case .failure:
                switch action {
                case .edit:   "Couldn't Edit Message"
                case .delete: "Couldn't Delete Message"
                // Neither of these mutates the transcript, so neither can raise a mutation alert.
                // Report files straight from its sheet and reports its own outcome there.
                case .copy, .reply, .report, .forward, .savePhoto, .saveAllPhotos, .pin, .unpin, .silence, .remove: "Something Went Wrong"
                }
            }
        }

        var subtitle: String {
            switch kind {
            case .conflict:
                "This message changed somewhere else, so your change wasn't applied. The chat now shows the latest version."
            case .failure:
                "Check your connection and try again."
            }
        }
    }

    /// The transcript's bounded window with the in-memory optimistic overlay applied: every confirmed
    /// message from `startID` to the newest when anchored, else the newest `limit`. The DB is the source
    /// of the confirmed rows; the store contributes only the pending overlay. Anchoring by id means an
    /// arriving message grows the window at the tail instead of sliding the oldest revealed row out.
    func windowedMessages(for conversationID: ConversationID, startingAt startID: UInt64?, limit: Int) -> [ConversationMessage] {
        _ = messageRevision   // observe: re-read when a confirmed DB write lands
        let displayed = store.displayedMessages(for: conversationID, over: confirmedWindow(for: conversationID, startingAt: startID, limit: limit))
        return reactions.displayed(displayed, in: conversationID)
    }

    /// The confirmed rows behind ``windowedMessages(for:startingAt:limit:)``, cached until
    /// ``noteMessageWrite(_:)`` reports a write to this chat that it can't patch in.
    ///
    /// The window read runs synchronously on the main actor on every observation tick, and an
    /// id-anchored window grows without bound as the reader pages back, so re-decoding it per tick
    /// is what a long group transcript feels as scroll jank. Nothing but a confirmed write can
    /// change these rows, and every such write is reported — the pending overlay is applied on top by
    /// the caller and stays live.
    private func confirmedWindow(for conversationID: ConversationID, startingAt startID: UInt64?, limit: Int) -> [ConversationMessage] {
        let key = ConfirmedWindowKey(conversationID: conversationID, startID: startID, limit: limit)
        if let cached = confirmedWindowCache, cached.key == key {
            return cached.messages
        }
        let confirmed: [ConversationMessage]
        if let startID {
            confirmed = (try? database.messages(conversationID: conversationID, from: startID)) ?? []
        } else {
            confirmed = (try? database.messagesWindow(conversationID: conversationID, before: nil, limit: limit)) ?? []
        }
        confirmedWindowCache = (key, confirmed)
        return confirmed
    }

    private struct ConfirmedWindowKey: Equatable {
        let conversationID: ConversationID
        let startID: UInt64?
        let limit: Int
    }

    /// One entry, not a table: a screen reads one chat's window, and the next open replaces it.
    @ObservationIgnored private var confirmedWindowCache: (key: ConfirmedWindowKey, messages: [ConversationMessage])?

    func windowedMessages(for conversationID: ConversationID, limit: Int) -> [ConversationMessage] {
        windowedMessages(for: conversationID, startingAt: nil, limit: limit)
    }

    /// The locally-stored copy of one message, regardless of whether it is inside the rendered
    /// window. Reply quotes read through this: a reply can point at a message far above the
    /// window, and resolving it must not page the server. Observes `messageRevision`, so a quote
    /// that resolves once history lands re-maps like any other change.
    func persistedMessage(_ messageID: MessageID, in conversationID: ConversationID) -> ConversationMessage? {
        _ = messageRevision   // observe: re-read when a confirmed DB write lands
        return (try? database.message(id: messageID, conversationID: conversationID)) ?? nil
    }

    /// Everyone with a stored message in `conversationID`, newest poster first; empty when the read fails.
    func senderIDs(in conversationID: ConversationID) -> [UserID] {
        (try? database.senderIDs(conversationID: conversationID)) ?? []
    }

    /// Where the viewer's unread messages begin, from their stored READ pointer and the messages
    /// stored after it. Read once per visit, before ``advanceReadPointer(to:in:)`` moves the
    /// pointer — see ``UnreadBoundary``.
    func unreadBoundary(for conversationID: ConversationID) -> UnreadBoundary {
        UnreadBoundary.resolve(
            readPointer: readThrough(for: conversationID),
            firstInbound: { readPointer in
                ((try? database.firstInboundMessageID(conversationID: conversationID, after: readPointer, excludingSender: selfUserID)) ?? nil)
                    .map(MessageID.init(value:))
            },
            unreadCount: { readPointer in
                inboundMessageCount(after: readPointer, in: conversationID)
            },
            hasStored: { readThrough in
                newestPersistedMessageID(through: readThrough, in: conversationID) != nil
            }
        )
    }

    /// The newest inbound id the viewer has seen: the stored READ pointer or the unsynced one ahead of
    /// it. The one value the unread divider, the jump-to-bottom badge, and
    /// ``advanceReadPointer(to:in:)`` all read, so they can't disagree.
    func readThrough(for conversationID: ConversationID) -> MessageID? {
        [
            store.selfReadPointer(for: conversationID, selfUserID: selfUserID),
            store.unsyncedSelfReadPointers[conversationID],
        ].compactMap { $0 }.max()
    }

    /// How many stored, non-deleted messages someone else sent after `messageID`.
    func inboundMessageCount(after messageID: MessageID, in conversationID: ConversationID) -> Int {
        (try? database.inboundMessageCount(conversationID: conversationID, after: messageID, excludingSender: selfUserID)) ?? 0
    }

    /// The newest message someone else sent, or nil when there is none.
    func newestInboundMessageID(in conversationID: ConversationID) -> MessageID? {
        ((try? database.newestInboundMessageID(conversationID: conversationID, excludingSender: selfUserID)) ?? nil)
    }

    /// Inbound messages the viewer hasn't seen: those after ``readThrough(for:)``, or 0 when the
    /// pointer is unknown (as ``unreadBoundary(for:)`` treats it). Observes the read pointer and
    /// `messageRevision`, so it re-evaluates when either the pointer moves or a message lands.
    func unreadBelowCount(in conversationID: ConversationID) -> Int {
        _ = messageRevision   // observe: re-count when a confirmed DB write lands
        guard let readThrough = readThrough(for: conversationID) else { return 0 }
        return inboundMessageCount(after: readThrough, in: conversationID)
    }

    /// The newest stored message id at or below `messageID`, or nil when none is stored.
    func newestPersistedMessageID(through messageID: MessageID, in conversationID: ConversationID) -> MessageID? {
        ((try? database.newestMessageID(conversationID: conversationID, through: messageID)) ?? nil).map(MessageID.init(value:))
    }

    /// The oldest confirmed id inside the newest-`limit` window — the anchor a first page-back grows
    /// from; nil when nothing is persisted.
    func oldestWindowedMessageID(for conversationID: ConversationID, limit: Int) -> UInt64? {
        ((try? database.messagesWindow(conversationID: conversationID, before: nil, limit: limit)) ?? []).first?.id.value
    }

    /// The history gap in `conversationID`'s stored rows, or nil when they are contiguous. Observes
    /// `messageRevision`, since every write that opens, narrows or closes a gap bumps it.
    func historyGap(in conversationID: ConversationID) -> HistoryGap? {
        _ = messageRevision   // observe: re-read when a confirmed DB write lands
        return (try? database.historyGap(conversationID: conversationID)) ?? nil
    }

    /// The persisted id `step` rows older than `before` — the loader's next window anchor — or nil when
    /// no older history is persisted locally (time to page the server).
    func olderAnchor(for conversationID: ConversationID, before: UInt64, step: Int) -> UInt64? {
        (try? database.olderAnchor(conversationID: conversationID, before: before, step: step)) ?? nil
    }

    /// The general "recent messages" window for the misc accessor.
    private static let recentWindow = 100

    /// The newest confirmed message, tombstones included — what the receive buzz and mark-read track, so
    /// an unresolved optimistic send never masks an incoming one, and a delete of the newest message
    /// doesn't regress the anchor to the previous row (which would buzz as if it just arrived).
    func lastConfirmedMessage(for conversationID: ConversationID) -> ConversationMessage? {
        _ = messageRevision   // observe: identity-keyed triggers must re-evaluate when a write lands
        return (try? database.newestMessage(conversationID: conversationID)) ?? nil
    }

    /// Whether the conversation holds any message — an in-flight optimistic send, or a persisted one.
    func hasMessages(for conversationID: ConversationID) -> Bool {
        _ = messageRevision
        return store.hasPendingMessages(for: conversationID) || (try? database.newestMessageID(conversationID: conversationID)).flatMap { $0 } != nil
    }

    /// Loads the newest page. Returns whether it was fetched and persisted; a skipped, failed or
    /// unpersisted load returns false and records no landing.
    @discardableResult
    func loadMessages(for conversationID: ConversationID) async -> Bool {
        guard canRead(conversationID) else {
            logger.info("Skipping message load for a conversation the user may not read", metadata: [
                "conversationID": "\(conversationID)",
            ])
            return false
        }
        messageLoadsInFlight.insert(conversationID)
        // This load is the backfill: a queued one would fetch the same page again.
        backfillQueue.remove(conversationID)
        defer { messageLoadsInFlight.remove(conversationID) }
        do {
            let messages = try await messaging.getMessages(owner: owner, conversationID: conversationID, before: nil)
            logger.info("Loaded conversation messages", metadata: [
                "conversationID": "\(conversationID)",
                "count": "\(messages.count)",
            ])
            // Establish the event-log frontier from the newest page so a following catch-up resumes from
            // head — fetching only genuinely newer messages, appended at the tail — instead of a
            // `GetDelta(after: 0)` that re-pulls the whole history and prepends it, knocking the
            // transcript off the bottom on first open. Page + cursor land atomically (a failed write
            // must not seat the cursor past messages that never persisted). A page that does not
            // overlap the stored rows records a history gap: the older rows stay, the transcript reads
            // only from the page up, and paging back fills the gap until it reaches them.
            let (reconciled, pairs) = reconciledForPersist(messages, in: conversationID)
            let head = messages.map(\.eventSequence).max() ?? 0
            let held = store.appliedCursor(for: conversationID)
            let ok = persist(operation: "load-messages", scope: .conversation(conversationID)) {
                try database.persistNewestPage(reconciled, cursor: head, heldCursor: held, conversationID: conversationID)
            }
            if ok {
                commitReconciled(pairs, in: conversationID)
                if head > 0 { store.setAppliedCursor(head, for: conversationID) }
                recordTranscriptLanding(in: conversationID)
            }
            refreshFeedPreview(for: conversationID)
            return ok
        } catch {
            logger.error("Failed to load conversation messages", metadata: [
                "conversationID": "\(conversationID)",
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Failed to load conversation messages")
            return false
        }
    }

    /// Loads per chat that brought its transcript to the server's head, from any path: a newest page
    /// (the opening load, a retry, a backfill, the gate lifting, a join, a reset re-sync) or a
    /// catch-up whose every batch landed.
    @ObservationIgnored private(set) var transcriptLandings: [ConversationID: Int] = [:]
    /// The newest inbound id stored when the latest landing finished, so the history that load
    /// brought in can be told apart from what arrives after it.
    @ObservationIgnored private(set) var newestInboundAtLanding: [ConversationID: MessageID] = [:]

    private func recordTranscriptLanding(in conversationID: ConversationID) {
        transcriptLandings[conversationID, default: 0] += 1
        newestInboundAtLanding[conversationID] = newestInboundMessageID(in: conversationID)
    }

    // MARK: - Pagination

    /// Per-conversation older-history paging state, observed so the transcript can
    /// show its top loading row and gate re-triggers.
    private struct OlderPageState { var isLoading = false; var hasMore = true }
    private var olderPageState: [ConversationID: OlderPageState] = [:]

    /// Whether older history may still exist server-side. True until an older
    /// page comes back empty (NOT_FOUND).
    func hasMoreOlderMessages(for conversationID: ConversationID) -> Bool {
        olderPageState[conversationID]?.hasMore ?? true
    }

    /// Whether an older page is currently in flight for this conversation.
    func isLoadingOlderMessages(for conversationID: ConversationID) -> Bool {
        olderPageState[conversationID]?.isLoading ?? false
    }

    /// Pages strictly older than the oldest readable message, prepends it to the in-memory window, and
    /// persists it — retention is on, so paged-in history stays in the DB and a reopen reads it locally
    /// instead of re-fetching. Above a history gap this pages before the gap's upper bound, so each
    /// page fills the gap from the top until it reaches the stored rows below it. No-ops while a page
    /// is in flight or once history is exhausted.
    func loadOlderMessages(for conversationID: ConversationID) async {
        guard canRead(conversationID) else { return }
        guard hasMoreOlderMessages(for: conversationID), !isLoadingOlderMessages(for: conversationID) else { return }
        // Page before the oldest PERSISTED readable id — the DB holds all viewed history; the store may
        // be trimmed. Rows below a history gap are not readable, so this is the gap's upper bound.
        guard let oldest = (try? database.oldestMessageID(conversationID: conversationID)).flatMap({ $0 }) else { return }

        olderPageState[conversationID, default: OlderPageState()].isLoading = true
        defer { olderPageState[conversationID]?.isLoading = false }

        do {
            let older = try await messaging.getMessages(owner: owner, conversationID: conversationID, before: oldest)
            let hadGap = (try? database.historyGap(conversationID: conversationID)) != nil
            if older.isEmpty {
                olderPageState[conversationID]?.hasMore = false
                // Nothing older on the server: rows below a gap are not part of this history.
                if hadGap {
                    _ = persist(operation: "load-older", scope: .conversation(conversationID)) { try database.persistOlderPage([], conversationID: conversationID) }
                }
            } else {
                // Retention is on, so persist the paged-in history: the next open reads it from the DB
                // instead of re-fetching. The same write narrows or closes a history gap. Prepended
                // history must not play insertion transitions — the revision bump and the resulting
                // re-read ride an animation-suppressed transaction.
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    _ = persist(operation: "load-older", scope: .conversation(conversationID)) { try database.persistOlderPage(older, conversationID: conversationID) }
                }
            }
        } catch {
            logger.error("Failed to load older conversation messages", metadata: [
                "conversationID": "\(conversationID)",
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Failed to load older conversation messages")
        }
    }

    /// Optimistically inserts the message so it appears instantly as `.sending`, then awaits the
    /// server: on success it reconciles to the confirmed message, on failure it stays in the
    /// transcript as `.failed` (never silently dropped).
    @discardableResult
    func send(
        _ text: String,
        to conversationID: ConversationID,
        repliedTo: MessageID? = nil,
        linkPreview: MessageLinkPreview? = nil,
        restoringOnFailure draft: ChatDraft? = nil,
        mayGo: SendMayGo? = nil
    ) async -> Bool {
        let clientMessageID = insertPending(text, repliedTo: repliedTo, linkPreview: linkPreview, into: conversationID)
        if let mayGo {
            gatedTextSends[clientMessageID] = mayGo
        }
        // The composer's own snapshot, carried down rather than re-derived: only the bar holds the
        // untrimmed text and the reply strip's author and snippet, and it has already cleared both
        // by the time a failure comes back.
        if let draft {
            failedSends?.willSend(draft, clientMessageID: clientMessageID, in: conversationID)
        }
        let delivered = await deliver(clientMessageID: clientMessageID, text: text, repliedTo: repliedTo, linkPreview: linkPreview, to: conversationID)
        if delivered { donateShareSuggestion(for: conversationID) }
        return delivered
    }

    /// Tells the system the user just wrote into this chat, so it is offered in the Share sheet.
    private func donateShareSuggestion(for conversationID: ConversationID) {
        guard let conversation = conversation(withID: conversationID) else { return }
        ChatShareDonor.donate(conversation, displayName: displayName(for: conversation), selfUserID: selfUserID)
    }

    /// Posts `text` the way ``send(_:to:repliedTo:restoringOnFailure:)`` does, except that a
    /// refused message leaves the transcript rather than staying there to be retried.
    func postOnce(_ text: String, to conversationID: ConversationID) async -> Bool {
        await postOnce(text, to: conversationID, mayGo: nil)
    }

    /// Posts once if the send is still allowed after the seal is ready.
    func postOnce(_ text: String, to conversationID: ConversationID, mayGo: SendMayGo?) async -> Bool {
        guard mayGo?() != false else { return false }
        let clientMessageID = insertPending(text, repliedTo: nil, linkPreview: nil, into: conversationID)
        let delivered = await deliver(clientMessageID: clientMessageID, text: text, repliedTo: nil, linkPreview: nil, to: conversationID, mayGo: mayGo)
        if !delivered {
            store.discardPending(clientMessageID: clientMessageID, in: conversationID)
        }
        return delivered
    }

    private func insertPending(_ text: String, repliedTo: MessageID?, linkPreview: MessageLinkPreview?, into conversationID: ConversationID) -> UUID {
        let clientMessageID = UUID()
        let pending = ConversationMessage(
            id: .unassigned,
            senderID: selfUserID,
            content: .text(text),
            date: .now,
            unreadSeq: 0,
            repliedTo: repliedTo,
            linkPreview: linkPreview,
            status: .sending,
            clientMessageID: clientMessageID
        )
        let anchor = (try? database.newestMessageID(conversationID: conversationID)).flatMap { $0 }?.value ?? 0
        store.insertPending(pending, anchoredTo: anchor, into: conversationID)
        receiptSettle.hold(clientMessageID.uuidString)
        return clientMessageID
    }

    /// Re-send a failed optimistic message, reusing its client id so the server (idempotent on it)
    /// returns the original message rather than creating a duplicate. Only a `.failed` row is retried,
    /// so a double-tap (or a tap during a slow in-flight retry) can't fire concurrent sends.
    func retry(clientMessageID: UUID, in conversationID: ConversationID) async {
        guard let pending = store.pendingMessage(clientMessageID: clientMessageID, in: conversationID),
              pending.status == .failed else { return }
        // A `switch` rather than a `guard case` so a pending shape with no send path (an outbox that
        // could hold `.encrypted`, say) fails loudly via the log below instead of silently never
        // retrying, and so `Content.asProto()`'s crash-free contract for `.encrypted`/`.cash`/
        // `.deleted` is exercised here too.
        switch pending.content {
        case .text(let text):
            store.markPending(clientMessageID: clientMessageID, status: .sending, in: conversationID)
            _ = await deliver(clientMessageID: clientMessageID, text: text, repliedTo: pending.repliedTo, linkPreview: pending.linkPreview, to: conversationID)
        case .media(_, let caption):
            await retryMedia(clientMessageID: clientMessageID, caption: caption, repliedTo: pending.repliedTo, in: conversationID)
        case .widget(.paymentRequest(let id)):
            store.markPending(clientMessageID: clientMessageID, status: .sending, in: conversationID)
            _ = await deliverPaymentRequest(id, clientMessageID: clientMessageID, to: conversationID, attempts: 1)
        case .encrypted, .cash, .deleted, .widget, .system:
            if case .failure(let error) = Result(catching: { try pending.content.asProto() }) {
                logger.error("Cannot retry a send this client has no path to re-send", metadata: [
                    "conversationID": "\(conversationID)",
                    "error": "\(error)",
                ])
            }
            // Nothing to resend over the send RPCs; leave it `.failed` rather than looping forever
            // or crashing.
        }
    }

    private func deliver(clientMessageID: UUID, text: String, repliedTo: MessageID?, linkPreview: MessageLinkPreview?, to conversationID: ConversationID, mayGo: SendMayGo? = nil) async -> Bool {
        // Captured before the send so success and failure report the same
        // conversation kind; an unresolved conversation reports as Unknown.
        let chatType = conversation(withID: conversationID)?.type
        do {
            let message = try await messaging.sendMessage(
                owner: owner,
                conversationID: conversationID,
                text: text,
                repliedTo: repliedTo,
                linkPreview: linkPreview,
                clientMessageID: clientMessageID,
                mayGo: mayGo ?? gatedTextSends[clientMessageID]
            )
            gatedTextSends.removeValue(forKey: clientMessageID)
            // Persist the row carrying its client id (a server copy maps it only to
            // `senderClientMessageID`) so the DB keeps the send's identity across a round-trip. The
            // pending row is dropped only once the confirmed copy is durably readable — a failed write
            // leaves the send visible (the stream echo or a catch-up reconciles it later) instead of
            // vanishing it.
            var confirmed = message
            confirmed.clientMessageID = clientMessageID
            let ok = persist(operation: "send-message", scope: .messages([confirmed.id], in: conversationID)) { try database.upsertConversationMessages([confirmed], conversationID: conversationID) }
            if ok {
                store.dropPending(clientMessageID: clientMessageID, confirmedAt: message.id, in: conversationID)
            } else {
                scheduleGapCatchUp(conversationID)
            }
            store.advanceLastActivity(to: message.date, in: conversationID)
            // The server confirmed the send, so everything up to it is seen; matches Android's
            // `MessagingDelegate` advancing its own pointer to the sent id.
            // The jump badge's hold releases only onto a pointer that moved.
            if advanceReadPointer(to: message.id, in: conversationID) {
                confirmedOwnSendCounts[conversationID, default: 0] += 1
            }
            refreshFeedPreview(for: conversationID)
            persistConversation(conversationID)
            // Outside the `ok` branch: the message reached the server either way, so a draft put
            // back by an earlier failure has been sent and must not be restored again.
            failedSends?.didSucceed(clientMessageID: clientMessageID)
            Analytics.sentMessage(chatType: chatType)
            notifyMessageAccepted()
            return true
        } catch {
            store.markPending(clientMessageID: clientMessageID, status: .failed, refused: error as? ErrorSendMessage == .denied, in: conversationID)
            // `.failed` is memory-only here — the schema has no send-status column — so the words
            // go back to the draft store, which is the only thing that survives leaving the chat.
            failedSends?.didFail(clientMessageID: clientMessageID)
            logger.error("Failed to send conversation message", metadata: [
                "conversationID": "\(conversationID)",
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Failed to send conversation message")
            Analytics.sentMessage(chatType: chatType, error: error)
            return false
        }
    }

    /// Sends the widget for the payment request `id` into `conversationID` as a pending row, retrying a
    /// failed send with the same request; returns whether it was delivered. A final failure leaves the
    /// row failed in the transcript, where a tap retries it like any message.
    ///
    /// - Parameter awaitsLanding: the sender's ticket will fly to the new row (see ``TicketFlight``).
    ///   The one-time notification ask then waits for ``paymentRequestTicketDidLand(_:)`` as well as
    ///   for the server's acceptance, so the system prompt does not cover the landing. A send that
    ///   fails never asks.
    @discardableResult
    func sendPaymentRequest(_ id: PaymentRequestID, in conversationID: ConversationID, attempts: Int = 3, awaitsLanding: Bool = false) async -> Bool {
        let clientMessageID = UUID()
        let pending = ConversationMessage(
            id: .unassigned,
            senderID: selfUserID,
            content: .widget(.paymentRequest(id)),
            date: .now,
            unreadSeq: 0,
            status: .sending,
            clientMessageID: clientMessageID
        )
        let anchor = (try? database.newestMessageID(conversationID: conversationID)).flatMap { $0 }?.value ?? 0
        store.insertPending(pending, anchoredTo: anchor, into: conversationID)
        receiptSettle.hold(clientMessageID.uuidString)
        if awaitsLanding {
            promptHold.begin(id, receiptID: clientMessageID.uuidString)
        }
        return await deliverPaymentRequest(id, clientMessageID: clientMessageID, to: conversationID, attempts: attempts)
    }

    /// The ticket of request `id`, sent with `awaitsLanding`, finished landing in the chat (or had no
    /// row to land on); see ``PaymentRequestPromptHold``.
    func paymentRequestTicketDidLand(_ id: PaymentRequestID) {
        promptHold.landed(id)
    }

    private func deliverPaymentRequest(_ id: PaymentRequestID, clientMessageID: UUID, to conversationID: ConversationID, attempts: Int) async -> Bool {
        let chatType = conversation(withID: conversationID)?.type
        var lastError: Error = ErrorSendMessage.unknown
        for attempt in 0..<attempts {
            if attempt > 0 {
                try? await Task.sleep(for: .seconds(attempt))
            }
            do {
                var confirmed = try await messaging.sendPaymentRequestMessage(
                    owner: owner,
                    conversationID: conversationID,
                    paymentRequestID: id,
                    clientMessageID: clientMessageID
                )
                confirmed.clientMessageID = clientMessageID
                if persist(operation: "send-payment-request", scope: .messages([confirmed.id], in: conversationID), { try database.upsertConversationMessages([confirmed], conversationID: conversationID) }) {
                    store.dropPending(clientMessageID: clientMessageID, confirmedAt: confirmed.id, in: conversationID)
                } else {
                    scheduleGapCatchUp(conversationID)
                }
                store.advanceLastActivity(to: confirmed.date, in: conversationID)
                if advanceReadPointer(to: confirmed.id, in: conversationID) {
                    confirmedOwnSendCounts[conversationID, default: 0] += 1
                }
                refreshFeedPreview(for: conversationID)
                persistConversation(conversationID)
                Analytics.sentMessage(chatType: chatType)
                // Released at once for a send with no landing to wait for (a manual retry).
                promptHold.accepted(id)
                return true
            } catch {
                lastError = error
                logger.warning("Failed to send payment request message", metadata: [
                    "conversationID": "\(conversationID)",
                    "attempt": "\(attempt)",
                    "error": "\(error)",
                ])
            }
        }
        promptHold.abandon(id)
        store.markPending(clientMessageID: clientMessageID, status: .failed, refused: lastError as? ErrorSendMessage == .denied, in: conversationID)
        ErrorReporting.captureError(lastError, reason: "Failed to send payment request message")
        Analytics.sentMessage(chatType: chatType, error: lastError)
        return false
    }

    /// Sends each staged chip as its own message, in chip order, with `caption` under the last and
    /// `repliedTo` on the first; returns whether every one was delivered.
    ///
    /// Every pending bubble appears at once, even for a chip still uploading. Each message is then
    /// posted only once its own chip's upload settles, so a later photo never lands before an
    /// earlier one. A chip that fails marks only its own bubble `.failed`, and the next chip still
    /// gets its turn.
    /// The seal a photo staged for `conversationID` is encrypted with, nil when the chat takes
    /// plaintext photos; throws when the chat encrypts but its seal can't be built.
    func photoSeal(for conversationID: ConversationID) async throws -> ChatSeal? {
        try await messaging.photoSeal(owner: owner, conversationID: conversationID)
    }

    /// The seal that opens `conversationID`'s payment-request text, nil while the chat's key is
    /// unknown or the chat doesn't encrypt.
    func openingSeal(for conversationID: ConversationID) async -> ChatSeal? {
        await messaging.openingSeal(owner: owner, conversationID: conversationID)
    }

    /// Decrypts `conversationID`'s end-to-end encrypted photo blobs, or nil while the chat's key is
    /// unknown or the chat doesn't encrypt.
    func mediaBlobDecrypt(for conversationID: ConversationID) async -> (@Sendable (Data, BlobID, SealedBlob) throws -> Data)? {
        guard let seal = await messaging.openingSeal(owner: owner, conversationID: conversationID) else { return nil }
        return { blob, blobID, sealed in
            do {
                return try seal.decryptBlob(blob, blobID: blobID, sealed: sealed)
            } catch {
                logger.warning("Encrypted chat photo failed to open", metadata: [
                    "conversationID": "\(conversationID)",
                    "blobID": "\(blobID)",
                    "error": "\(error)",
                ])
                throw error
            }
        }
    }

    @discardableResult
    func sendMedia(
        _ chips: [ComposerChip],
        caption: String?,
        followedBy followingText: (text: String, linkPreview: MessageLinkPreview)? = nil,
        to conversationID: ConversationID,
        repliedTo: MessageID? = nil,
        sealedFor sealed: SealedDMSend? = nil
    ) async -> Bool {
        let assertion = BackgroundTimeAssertion(assertions: backgroundTasks)
        assertion.begin()
        defer { assertion.end() }

        // A chip that failed retryably (offline, say) is sendable; tapping Send is its retry.
        for chip in chips {
            if case .failed(.retryable) = chip.state {
                chip.retryUpload()
            }
        }

        let sends = ChatMediaSendPlan.mediaMessages(chips: chips, caption: caption, replyTo: repliedTo).map { message in
            (message: message, clientMessageID: insertPendingMedia(message, into: conversationID, sealed: sealed))
        }
        // Inserted with the photos so it sits after them, and delivered after them so it lands there.
        let textMessageID = followingText.map {
            insertPending($0.text, repliedTo: nil, linkPreview: $0.linkPreview, into: conversationID)
        }

        // Every upload settles before the first post, then the posts go out back to back, so the
        // set lands as consecutive messages inside `ChatMediaGrouping.window` and draws as one stack.
        // A photo whose upload failed stays failed and retryable; the rest still post, in order.
        var photos: [UploadedPhoto?] = []
        for send in sends {
            photos.append(await awaitUpload(clientMessageID: send.clientMessageID, chip: send.message.chip, to: conversationID))
        }
        var deliveredAll = true
        for (send, photo) in zip(sends, photos) {
            guard let photo else {
                deliveredAll = false
                continue
            }
            let delivered = await postMedia(
                photo,
                clientMessageID: send.clientMessageID,
                chip: send.message.chip,
                caption: send.message.caption,
                repliedTo: send.message.replyTo,
                to: conversationID
            )
            deliveredAll = deliveredAll && delivered
        }
        if let followingText, let textMessageID {
            let delivered = await deliver(
                clientMessageID: textMessageID,
                text: followingText.text,
                repliedTo: nil,
                linkPreview: followingText.linkPreview,
                to: conversationID
            )
            deliveredAll = deliveredAll && delivered
        }
        if deliveredAll { donateShareSuggestion(for: conversationID) }
        return deliveredAll
    }

    /// The local image drawing the photo bubble whose transcript id is `messageID` — pending, or sent
    /// from this device this session — or `nil` when the row is not one of those.
    func pendingMediaImage(forMessageID messageID: String) -> UIImage? {
        guard let id = UUID(uuidString: messageID) else { return nil }
        return pendingMediaChips[id]?.image ?? sentMediaImages.last { $0.clientMessageID == id }?.image
    }

    private func keepSentImage(_ image: UIImage, clientMessageID: UUID) {
        sentMediaImages.append((clientMessageID, image))
        if sentMediaImages.count > Self.sentMediaImageLimit {
            sentMediaImages.removeFirst(sentMediaImages.count - Self.sentMediaImageLimit)
        }
    }

    /// The send progress of the pending photo bubble whose transcript id is `messageID`, or `nil`
    /// once the send is confirmed or when the row is not a photo this device is sending.
    func pendingMediaProgress(forMessageID messageID: String) -> ChatPhotoSendProgress? {
        UUID(uuidString: messageID).flatMap { pendingMediaChips[$0]?.progress }
    }

    private func insertPendingMedia(_ message: ChatMediaSendPlan.MediaMessage<ComposerChip>, into conversationID: ConversationID, sealed: SealedDMSend?) -> UUID {
        let clientMessageID = UUID()
        let chip = message.chip
        let createdAt = Date.now
        let pending = pendingMediaRow(
            chip: chip, caption: message.caption, repliedTo: message.replyTo,
            clientMessageID: clientMessageID, date: createdAt, status: .sending
        )
        let anchor = (try? database.newestMessageID(conversationID: conversationID)).flatMap { $0 }?.value ?? 0
        store.insertPending(pending, anchoredTo: anchor, into: conversationID)
        receiptSettle.hold(clientMessageID.uuidString)
        pendingMediaChips[clientMessageID] = chip
        sealedPhotoSends[clientMessageID] = sealed
        keepOnDisk(chip, clientMessageID: clientMessageID, conversationID: conversationID, createdAt: createdAt, caption: message.caption, repliedTo: message.replyTo, sealed: sealed)
        return clientMessageID
    }

    private func pendingMediaRow(
        chip: ComposerChip,
        caption: String?,
        repliedTo: MessageID?,
        clientMessageID: UUID,
        date: Date,
        status: SendStatus
    ) -> ConversationMessage {
        // A chip still preparing has no upload size yet; the source's own pixels carry the same
        // aspect ratio, which is all the bubble's clamp reads.
        let pixels = CGSize(width: chip.image.size.width * chip.image.scale, height: chip.image.size.height * chip.image.scale)
        let attachment = MediaAttachment(
            blobID: nil,
            width: chip.preparedWidth ?? Int(pixels.width.rounded()),
            height: chip.preparedHeight ?? Int(pixels.height.rounded()),
            blurhash: nil
        )
        return ConversationMessage(
            id: .unassigned,
            senderID: selfUserID,
            content: .media([attachment], caption: caption),
            date: date,
            unreadSeq: 0,
            repliedTo: repliedTo,
            status: status,
            clientMessageID: clientMessageID
        )
    }

    /// Records the send in ``pendingMedia`` and keeps its JPEG and stored photo current there as the
    /// chip produces them.
    private func keepOnDisk(
        _ chip: ComposerChip,
        clientMessageID: UUID,
        conversationID: ConversationID,
        createdAt: Date,
        caption: String?,
        repliedTo: MessageID?,
        sealed: SealedDMSend?
    ) {
        guard let pendingMedia else { return }
        pendingMedia.add(.init(
            clientMessageID: clientMessageID, conversationID: conversationID, createdAt: createdAt, caption: caption, replyTo: repliedTo,
            requiresSeal: sealed == nil ? nil : true, recipient: sealed?.recipient, startedWith: sealed?.startedWith
        ))
        chip.persist(
            onEncoded: { [weak pendingMedia] data in pendingMedia?.writeImage(data, for: clientMessageID) },
            onStored: { [weak pendingMedia] photo in pendingMedia?.setStored(photo, for: clientMessageID) }
        )
    }

    /// The uploader a restored send goes through: the chat's own, and for an entry that requires a
    /// seal, one whose seal reads the proof the checks need, then throws unless ``sealedDMSendMayGo``
    /// accepts the entry before and after the seal is read and the seal comes back, and whose every
    /// store attempt throws unless the checks still pass, so the photo never uploads plain, without
    /// its proof, or to a DM that stopped passing the checks.
    private func restoredUploader(
        for entry: PendingMediaStore.Entry,
        from uploaderFor: (ConversationID) -> ChatMediaUploader
    ) -> ChatMediaUploader {
        var uploader = uploaderFor(entry.chatID)
        guard let sealed = entry.sealedDM else { return uploader }
        let seal = uploader.seal
        let chatID = entry.chatID
        uploader.seal = { [weak self] in
            guard let self else { throw RestoredPhotoSealMissing() }
            await self.loadSealedProof(sealed, into: chatID)
            guard self.sealedSendMayGo(sealed, into: chatID) else { throw RestoredPhotoSealMissing() }
            guard let built = try await seal(), self.sealedSendMayGo(sealed, into: chatID) else { throw RestoredPhotoSealMissing() }
            return built
        }
        // The seal is read before the upload policy and any backoff, so the checks run again right
        // before every store attempt as well.
        uploader.storeMayGo = { [weak self] in
            guard let self, self.sealedSendMayGo(sealed, into: chatID) else { throw RestoredPhotoSealMissing() }
        }
        return uploader
    }

    /// Whether the photo send `sealed` describes may still go into `chatID`. One with no recorded
    /// recipient, or with no check wired, never does.
    private func sealedSendMayGo(_ sealed: SealedDMSend, into chatID: ConversationID) -> Bool {
        guard sealed.recipient != nil, let mayGo = sealedDMSendMayGo else { return false }
        return mayGo(sealed, chatID)
    }

    /// Reads the proof ``sealedSendMayGo(_:into:)`` checks, when it isn't held.
    private func loadSealedProof(_ sealed: SealedDMSend, into chatID: ConversationID) async {
        guard sealed.recipient != nil, let load = sealedDMProofLoad else { return }
        await load(sealed, chatID)
    }

    /// Puts the photo sends a killed app left behind back in their transcripts: a send whose bytes
    /// never landed as a failed row to retry, one whose bytes had landed resumed.
    func restorePendingMedia() {
        guard let pendingMedia, let uploaderFor = restoredPhotoUploader else { return }
        pendingMedia.sweepOrphans()

        var resuming: [(clientMessageID: UUID, chip: ComposerChip, entry: PendingMediaStore.Entry)] = []
        for entry in pendingMedia.entries {
            let conversationID = entry.chatID
            let recent = (try? database.messagesWindow(conversationID: conversationID, limit: Self.restoreWindow)) ?? []
            guard let jpeg = pendingMedia.imageData(for: entry), let image = UIImage(data: jpeg) else {
                pendingMedia.remove(clientMessageID: entry.clientMessageID)
                continue
            }
            if let stored = entry.stored, alreadySent(stored.blobID, in: recent) {
                pendingMedia.remove(clientMessageID: entry.clientMessageID)
                continue
            }

            // A first DM photo kept before its recipient was recorded can't be checked, so it never
            // resumes, finalizes or posts. It comes back failed, and its manifest and JPEG stay.
            let unverifiable = entry.sealedDM.map { $0.recipient == nil } ?? false
            let resumable = unverifiable ? nil : entry.stored
            let chip = ComposerChip(image: image)
            chip.restore(encoded: jpeg, stored: resumable, uploader: restoredUploader(for: entry, from: uploaderFor))
            let status: SendStatus = resumable == nil ? .failed : .sending
            let row = pendingMediaRow(
                chip: chip, caption: entry.caption, repliedTo: entry.replyTo,
                clientMessageID: entry.clientMessageID, date: entry.createdAt, status: status
            )
            let anchor = recent.filter { $0.date <= entry.createdAt }.map(\.id.value).max() ?? 0
            store.insertPending(row, anchoredTo: anchor, into: conversationID)
            receiptSettle.hold(entry.clientMessageID.uuidString)
            pendingMediaChips[entry.clientMessageID] = chip
            sealedPhotoSends[entry.clientMessageID] = entry.sealedDM
            chip.persist(
                onEncoded: { _ in },
                onStored: { [weak pendingMedia] photo in pendingMedia?.setStored(photo, for: entry.clientMessageID) }
            )
            if resumable != nil {
                resuming.append((entry.clientMessageID, chip, entry))
            }
        }

        guard !resuming.isEmpty else { return }
        Task { [weak self] in
            for send in resuming {
                guard let self, let uploaderFor = self.restoredPhotoUploader else { return }
                let uploader = self.restoredUploader(for: send.entry, from: uploaderFor)
                let assertion = BackgroundTimeAssertion(assertions: self.backgroundTasks)
                assertion.begin()
                send.chip.startUpload(using: uploader)
                _ = await self.deliverMedia(
                    clientMessageID: send.clientMessageID,
                    chip: send.chip,
                    caption: send.entry.caption,
                    repliedTo: send.entry.replyTo,
                    to: send.entry.chatID
                )
                assertion.end()
            }
        }
    }

    /// Whether `recent` holds a message this user sent that references `blobID`, so its photo already
    /// reached the server.
    private func alreadySent(_ blobID: BlobID, in recent: [ConversationMessage]) -> Bool {
        recent.contains { message in
            guard message.senderID == selfUserID else { return false }
            switch message.content {
            case .media(let attachments, _):
                return attachments.contains { $0.blobID == blobID }
            case .text, .cash, .deleted, .encrypted, .widget, .system:
                return false
            }
        }
    }

    /// How many of a chat's newest messages ``restorePendingMedia()`` searches for an already-sent photo.
    private static let restoreWindow = 100

    /// Re-sends a failed photo: posts again when its blob is finalized, uploads again first when the
    /// upload is what failed, and leaves a photo the server refused for good as it is.
    private func retryMedia(clientMessageID: UUID, caption: String?, repliedTo: MessageID?, in conversationID: ConversationID) async {
        guard let chip = pendingMediaChips[clientMessageID] else {
            logger.error("Cannot retry a photo send with no staged image", metadata: [
                "conversationID": "\(conversationID)",
            ])
            return
        }
        // A first DM photo with no recorded recipient can't be checked: its row stays failed and
        // nothing about it is sent to the server, so its bytes and manifest stay.
        if let sealed = sealedPhotoSends[clientMessageID], sealed.recipient == nil {
            logger.info("Pending DM photo with no recorded recipient kept failed", metadata: [
                "conversationID": "\(conversationID)",
            ])
            return
        }
        switch chip.state {
        case .preparing, .uploading, .uploaded:
            break
        case .failed(.retryable):
            chip.retryUpload()
        case .failed(.notRetryable):
            return
        }
        store.markPending(clientMessageID: clientMessageID, status: .sending, in: conversationID)
        let assertion = BackgroundTimeAssertion(assertions: backgroundTasks)
        assertion.begin()
        defer { assertion.end() }
        _ = await deliverMedia(clientMessageID: clientMessageID, chip: chip, caption: caption, repliedTo: repliedTo, to: conversationID)
    }

    /// Awaits `chip`'s upload, then posts its message; any failure marks the pending row `.failed`.
    private func deliverMedia(
        clientMessageID: UUID,
        chip: ComposerChip,
        caption: String?,
        repliedTo: MessageID?,
        to conversationID: ConversationID
    ) async -> Bool {
        guard let photo = await awaitUpload(clientMessageID: clientMessageID, chip: chip, to: conversationID) else { return false }
        return await postMedia(photo, clientMessageID: clientMessageID, chip: chip, caption: caption, repliedTo: repliedTo, to: conversationID)
    }

    /// Waits for `chip`'s upload, or marks the pending row failed and returns nil when it fails.
    private func awaitUpload(clientMessageID: UUID, chip: ComposerChip, to conversationID: ConversationID) async -> UploadedPhoto? {
        // Read at await time: a retry replaces the chip's task.
        guard let upload = chip.uploadTask else {
            chip.progress.fail()
            store.markPending(clientMessageID: clientMessageID, status: .failed, in: conversationID)
            logger.error("Photo send has no upload to await", metadata: ["conversationID": "\(conversationID)"])
            return nil
        }
        do {
            return try await upload.value
        } catch {
            chip.progress.fail()
            store.markPending(clientMessageID: clientMessageID, status: .failed, in: conversationID)
            if let error = error as? ChatMediaUploadError {
                // A first DM photo with no recorded recipient keeps its bytes even when refused.
                let unverifiable = sealedPhotoSends[clientMessageID].map { $0.recipient == nil } ?? false
                if error.isTerminal, !unverifiable {
                    pendingMedia?.remove(clientMessageID: clientMessageID)
                }
                // A rejection can be terminal for the stored bytes yet leave the row retryable. A
                // first DM photo keeps its check for as long as a retry can post it, and one with no
                // recorded recipient keeps the mark that holds it failed.
                if !error.isRetryable, !unverifiable {
                    sealedPhotoSends.removeValue(forKey: clientMessageID)
                }
            }
            logger.error("Failed to upload conversation photo", metadata: [
                "conversationID": "\(conversationID)",
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Failed to upload conversation photo")
            return nil
        }
    }

    /// Posts an uploaded photo and confirms its pending row, or marks the row failed.
    private func postMedia(
        _ photo: UploadedPhoto,
        clientMessageID: UUID,
        chip: ComposerChip,
        caption: String?,
        repliedTo: MessageID?,
        to conversationID: ConversationID
    ) async -> Bool {
        // A pending DM's first photo is checked where it posts, for a fresh send, a retry and one
        // restored after a relaunch alike, once the proof it needs is read. A refusal keeps it
        // failed and retryable.
        if let sealed = sealedPhotoSends[clientMessageID] {
            await loadSealedProof(sealed, into: conversationID)
        }
        if let sealed = sealedPhotoSends[clientMessageID], !sealedSendMayGo(sealed, into: conversationID) {
            chip.progress.fail()
            store.markPending(clientMessageID: clientMessageID, status: .failed, in: conversationID)
            logger.info("Pending DM photo stopped before posting: its DM no longer passes the checks", metadata: [
                "conversationID": "\(conversationID)",
            ])
            return false
        }
        let chatType = conversation(withID: conversationID)?.type
        // Checked again inside the send, after its seal wait and right before the RPC.
        var mayGo: SendMayGo?
        if let sealed = sealedPhotoSends[clientMessageID] {
            mayGo = { [weak self] () -> Bool in
                guard let self else { return false }
                return self.sealedSendMayGo(sealed, into: conversationID)
            }
        }
        chip.progress.beginSending()
        do {
            let message = try await messaging.sendMediaMessage(
                owner: owner,
                conversationID: conversationID,
                photo: photo,
                caption: caption,
                repliedTo: repliedTo,
                clientMessageID: clientMessageID,
                mayGo: mayGo
            )
            // Before the chip is dropped, so the bubble still holding it fades its overlay out.
            chip.progress.finish()
            logger.info("Sent conversation photo", metadata: [
                "conversationID": "\(conversationID)",
                "blobId": "\(photo.blobID)",
            ])
            var confirmed = message
            confirmed.clientMessageID = clientMessageID
            let ok = persist(operation: "send-media-message", scope: .messages([confirmed.id], in: conversationID)) { try database.upsertConversationMessages([confirmed], conversationID: conversationID) }
            if ok {
                // An echo that confirmed the photo first has already kept its image.
                if pendingMediaChips.removeValue(forKey: clientMessageID) != nil {
                    keepSentImage(chip.image, clientMessageID: clientMessageID)
                }
                store.dropPending(clientMessageID: clientMessageID, confirmedAt: message.id, in: conversationID)
                pendingMedia?.remove(clientMessageID: clientMessageID)
                sealedPhotoSends.removeValue(forKey: clientMessageID)
            } else {
                scheduleGapCatchUp(conversationID)
            }
            store.advanceLastActivity(to: message.date, in: conversationID)
            // The jump badge's hold releases only onto a pointer that moved.
            if advanceReadPointer(to: message.id, in: conversationID) {
                confirmedOwnSendCounts[conversationID, default: 0] += 1
            }
            refreshFeedPreview(for: conversationID)
            persistConversation(conversationID)
            Analytics.sentMessage(chatType: chatType)
            notifyMessageAccepted()
            return true
        } catch {
            chip.progress.fail()
            store.markPending(clientMessageID: clientMessageID, status: .failed, refused: error as? ErrorSendMessage == .denied, in: conversationID)
            logger.error("Failed to send conversation photo", metadata: [
                "conversationID": "\(conversationID)",
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Failed to send conversation photo")
            Analytics.sentMessage(chatType: chatType, error: error)
            return false
        }
    }

    /// Moves the viewer's READ pointer to `messageID`, the newest message someone else sent that has
    /// been on screen. Never moves it backward.
    ///
    /// The local pointer moves first, so the feed's unread state follows the screen at once, and the
    /// inbound messages it crossed report their receipts. `AdvancePointer` goes out after. When it
    /// fails, the local pointer stays ahead and the next feed load sends it again. Android's
    /// `MessagingDelegate.advanceReadPointer` works in the same order.
    ///
    /// Returns whether the pointer now sits at or past `messageID`; false when the viewer can't move it.
    @discardableResult
    func advanceReadPointer(to messageID: MessageID, in conversationID: ConversationID) -> Bool {
        // A pointer advance is denied to a non-member even when the fetch isn't, and a chat the user
        // cannot read has nothing to mark.
        guard canAdvancePointer(conversationID) else { return false }
        if moveSelfReadPointer(to: messageID, in: conversationID) {
            syncReadPointer(in: conversationID)
        }
        return true
    }

    /// Moves the local READ pointer to `messageID` and reports the receipts it crossed, leaving the
    /// send to the caller. Returns false when the pointer already sits at or past `messageID`.
    private func moveSelfReadPointer(to messageID: MessageID, in conversationID: ConversationID) -> Bool {
        // A chat not in the feed yet has no member row to hold the pointer, only the unsynced entry.
        let previous = readThrough(for: conversationID)
        if let previous, messageID <= previous { return false }
        // The pointer only moves forward, so the window it just crossed holds exactly the messages the
        // reader is seeing for the first time. The reporter keeps only the inbound ones.
        let crossed = (try? database.messages(conversationID: conversationID, after: previous, through: messageID)) ?? []
        let conversation = conversation(withID: conversationID)
        // The pointer keeps the stamp of the message it moved to, so the next count needs no lookup.
        let target = crossed.last { $0.id == messageID } ?? conversation?.lastMessage.flatMap { $0.id == messageID ? $0 : nil }
        store.advanceSelfReadPointer(to: messageID, unreadSeq: target?.unreadSeq, in: conversationID, selfUserID: selfUserID)
        receipts.reportRead(crossed, chatType: conversation?.type)
        persistConversation(conversationID)
        return true
    }

    /// Sends the viewer's unsynced READ pointer for `conversationID`, if it has one. Called as the
    /// chat closes, so an advance whose send failed gets another try then.
    func flushReadPointer(in conversationID: ConversationID) {
        syncReadPointer(in: conversationID)
    }

    /// Sends `AdvancePointer` for the local pointer until the server holds it, one call in flight per
    /// chat, counting a batch that carries the chat. A call that lands while an older one is in flight
    /// is carried by the loop, or sent once the batch returns, so a burst of advances sends the newest
    /// id rather than every step.
    private func syncReadPointer(in conversationID: ConversationID) {
        guard readPointerSyncTasks[conversationID] == nil,
              store.unsyncedSelfReadPointers[conversationID] != nil else { return }
        readPointerSyncTasks[conversationID] = Task { [weak self] in
            await self?.sendUnsyncedReadPointer(in: conversationID)
            self?.readPointerSyncTasks[conversationID] = nil
        }
    }

    private func sendUnsyncedReadPointer(in conversationID: ConversationID) async {
        while !Task.isCancelled, let target = store.unsyncedSelfReadPointers[conversationID] {
            do {
                try await messaging.markRead(owner: owner, conversationID: conversationID, messageID: target)
                store.didSyncSelfReadPointer(target, in: conversationID)
            } catch {
                reportReadPointerFailure(error, in: conversationID)
                return
            }
        }
    }

    /// The most advances one `BatchAdvancePointer` carries; the server rejects more.
    private static let pointerBatchLimit = 100

    /// Sends the unsynced READ pointers of `conversationIDs` in as few calls as it can. A single chat
    /// goes through ``syncReadPointer(in:)``; more go out as `BatchAdvancePointer` calls of up to 100.
    /// A chat with a call already in flight is left to that call.
    private func syncReadPointers(in conversationIDs: [ConversationID]) {
        var seen: Set<ConversationID> = []
        let pending = conversationIDs.filter { id in
            seen.insert(id).inserted
                && readPointerSyncTasks[id] == nil
                && store.unsyncedSelfReadPointers[id] != nil
        }
        switch pending.count {
        case 0:
            return
        case 1:
            syncReadPointer(in: pending[0])
        default:
            for chunk in pending.chunked(into: Self.pointerBatchLimit) {
                let task = Task<Void, Never> { [weak self] in
                    await self?.sendUnsyncedReadPointers(in: chunk)
                }
                for id in chunk { readPointerSyncTasks[id] = task }
            }
        }
    }

    /// Sends one `BatchAdvancePointer` for the unsynced READ pointers of `conversationIDs`, then
    /// handles each entry's result the way ``sendUnsyncedReadPointer(in:)`` handles its one call.
    private func sendUnsyncedReadPointers(in conversationIDs: [ConversationID]) async {
        // Read at send time, so each chat goes out once, at its newest pointer.
        let advances = conversationIDs.compactMap { id in
            store.unsyncedSelfReadPointers[id].map { PointerAdvance(conversationID: id, kind: .read, messageID: $0) }
        }
        // The server takes 1-100 advances, so an empty batch is never sent.
        var results: [Result<Void, any Error>] = []
        if !advances.isEmpty, !Task.isCancelled {
            results = await advancePointers(advances)
        }
        for id in conversationIDs { readPointerSyncTasks[id] = nil }
        for (advance, result) in zip(advances, results) {
            switch result {
            case .success:
                store.didSyncSelfReadPointer(advance.messageID, in: advance.conversationID)
                // An advance made while the batch was in flight goes out on its own.
                if !Task.isCancelled { syncReadPointer(in: advance.conversationID) }
            case .failure(let error):
                reportReadPointerFailure(error, in: advance.conversationID)
            }
        }
    }

    /// Each advance's result in request order; a batch that fails as a whole fails every advance.
    private func advancePointers(_ advances: [PointerAdvance]) async -> [Result<Void, any Error>] {
        do {
            return try await messaging.advancePointers(owner: owner, advances: advances).map { $0.mapError { $0 } }
        } catch {
            return advances.map { _ in .failure(error) }
        }
    }

    private func reportReadPointerFailure(_ error: any Error, in conversationID: ConversationID) {
        logger.error("Failed to advance read pointer", metadata: [
            "conversationID": "\(conversationID)",
            "error": "\(error)",
        ])
        ErrorReporting.captureError(error, reason: "Failed to advance read pointer")
    }

    /// Re-sends every READ pointer the server is behind on, after a feed load has shown which those
    /// are, and writes the kept local pointer back over the server copy the load just persisted.
    /// Receipts are not reported again; they went out with the local advance. Android's
    /// `MessagingDelegate.reportReadPointer` does the same.
    private func resendUnsyncedReadPointers() {
        let unsynced = store.unsyncedSelfReadPointers.keys.filter { canAdvancePointer($0) }
        for conversationID in unsynced { persistConversation(conversationID) }
        syncReadPointers(in: unsynced)
    }

    // MARK: - Outgoing typing

    /// Broadcasts the user's typing state as the draft text changes.
    func draftDidChange(_ text: String, in conversationID: ConversationID) {
        typing.draftDidChange(text, in: conversationID)
    }

    /// Stops broadcasting the user's typing state in the conversation.
    func stopSelfTyping(in conversationID: ConversationID) {
        typing.stopSelfTyping(in: conversationID)
    }

    /// Stops broadcasting the user's typing state and returns once the notification has been
    /// attempted, so a caller holding a background assertion can release it afterwards.
    func stopSelfTypingForBackground() async {
        await typing.stopSelfTypingAndDrain()
    }
}

/// Seed data for the profile screen before the live profile fetch returns.
struct CounterpartSeed: Sendable {

    /// The counterpart's own name, or `nil` for an account that hasn't set
    /// one — the profile screen titles those by handle instead.
    let name: String?

    let username: Username?
    let imageData: Data?
    let blurhash: String?
}

extension ConversationController: ChatMessagePosting {}

// MARK: - First-message push ask -

extension ConversationController {
    fileprivate func notifyMessageAccepted() {
        guard let messageAccepted else { return }
        Task { await messageAccepted() }
    }
}

/// A restored first DM photo found its checks failing or its seal missing. The proof or the seal
/// can turn up later, so this classifies as transient: the upload error stays retryable and the
/// photo stays on disk for the retry, which checks again before anything uploads. A photo kept
/// before its recipient was recorded fails here on every retry and stays on disk too.
private nonisolated struct RestoredPhotoSealMissing: ServerError {
    var reportingLevel: ErrorReportingLevel { .suppressed }
}

extension ConversationController {
    /// Who a pending DM's first photo goes to, and the private group that proved the DM's start, nil
    /// for a DM that was already there. `recipient` is nil only for a photo kept on disk before it
    /// was recorded, which never posts.
    nonisolated struct SealedDMSend: Equatable, Sendable {
        let recipient: UserID?
        let startedWith: ConversationID?
    }
}

extension PendingMediaStore.Entry {
    /// What a photo that requires a seal must still reach, nil for any other photo.
    fileprivate var sealedDM: ConversationController.SealedDMSend? {
        guard requiresSeal == true else { return nil }
        return .init(recipient: recipient, startedWith: startedWith.map(ConversationID.init(data:)))
    }
}
