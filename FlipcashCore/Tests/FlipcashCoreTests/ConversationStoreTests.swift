//
//  ConversationStoreTests.swift
//  FlipcashCoreTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import Foundation
@testable import FlipcashCore

/// The store now holds only the feed, the optimistic (pending) overlay, and the catch-up cursor —
/// confirmed messages live in the database (their last-writer-wins reconciliation is covered by
/// `Database+ConversationsTests`). These tests cover the overlay positioning, the echo→pending
/// reconcile, and gap/cursor detection.
@Suite("ConversationStore overlay + cursor")
struct ConversationStoreTests {

    private func conversationID(_ byte: UInt8) -> ConversationID {
        ConversationID(data: Data(repeating: byte, count: 32))
    }

    private func conversation(_ byte: UInt8, lastActivity: TimeInterval) -> Conversation {
        Conversation(
            id: conversationID(byte),
            members: [],
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: lastActivity)
        )
    }

    private func message(_ id: UInt64, _ text: String = "hi", at: TimeInterval = 0, eventSequence: UInt64 = 0) -> ConversationMessage {
        ConversationMessage(id: MessageID(value: id), senderID: nil, content: .text(text), date: Date(timeIntervalSince1970: at), unreadSeq: 0, eventSequence: eventSequence)
    }

    private func tombstone(_ id: UInt64, at: TimeInterval = 0, eventSequence: UInt64 = 0) -> ConversationMessage {
        ConversationMessage(
            id: MessageID(value: id), senderID: nil,
            content: .deleted(.init(deletedBy: nil, deletedAt: Date(timeIntervalSince1970: at))),
            date: Date(timeIntervalSince1970: at), unreadSeq: 0, eventSequence: eventSequence
        )
    }

    private func pending(_ clientID: UUID, _ text: String, sender: UserID? = nil, at: TimeInterval = 0, status: SendStatus = .sending) -> ConversationMessage {
        ConversationMessage(id: MessageID(value: .max), senderID: sender, content: .text(text), date: Date(timeIntervalSince1970: at), unreadSeq: 0, status: status, clientMessageID: clientID)
    }

    private func displayedTexts(_ store: ConversationStore, _ id: ConversationID, over confirmed: [ConversationMessage]) -> [String] {
        store.displayedMessages(for: id, over: confirmed).map { if case .text(let t) = $0.content { t } else { "" } }
    }

    // MARK: - Feed

    @Test("A feed older than a live activity bump doesn't roll the row back")
    func feedKeepsNewerActivity() {
        var store = ConversationStore()
        store.setFeed([conversation(1, lastActivity: 100), conversation(2, lastActivity: 50)])
        store.advanceLastActivity(to: Date(timeIntervalSince1970: 900), in: conversationID(2))
        store.setFeed([conversation(1, lastActivity: 100), conversation(2, lastActivity: 50)])
        #expect(store.conversations.map(\.id) == [conversationID(2), conversationID(1)])
    }

    @Test("setFeed sorts by last activity, most recent first")
    func feedSortsByActivity() {
        var store = ConversationStore()
        store.setFeed([
            conversation(1, lastActivity: 100),
            conversation(2, lastActivity: 300),
            conversation(3, lastActivity: 200),
        ])
        #expect(store.conversations.map(\.id) == [conversationID(2), conversationID(3), conversationID(1)])
    }

    @Test("A typed setFeed replaces only that type's conversations")
    func typedFeedReplacesOnlyItsType() {
        var store = ConversationStore()
        store.setFeed([
            conversation(1, lastActivity: 100),
            typedConversation(2, type: .tipDm, lastActivity: 300),
        ])

        store.setFeed([conversation(3, lastActivity: 200)], type: .contactDm)

        #expect(store.conversations.map(\.id) == [conversationID(2), conversationID(3)])
    }

    @Test("A typed setFeed keeps the combined feed sorted by last activity")
    func typedFeedKeepsSortAcrossTypes() {
        var store = ConversationStore()
        store.setFeed([typedConversation(1, type: .tipDm, lastActivity: 100)])

        store.setFeed([
            conversation(2, lastActivity: 300),
            conversation(3, lastActivity: 50),
        ], type: .contactDm)

        #expect(store.conversations.map(\.id) == [conversationID(2), conversationID(1), conversationID(3)])
    }

    private func typedConversation(_ byte: UInt8, type: ConversationType, lastActivity: TimeInterval) -> Conversation {
        Conversation(
            id: conversationID(byte),
            members: [],
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: lastActivity),
            type: type
        )
    }

    @Test("A feed preview older than the stored one doesn't replace it, and a newer one does")
    func feedKeepsNewerPreview() {
        var store = ConversationStore()
        var row = conversation(1, lastActivity: 100)
        row.lastMessage = message(5, "live", eventSequence: 5)
        store.setFeed([row])

        var stale = conversation(1, lastActivity: 100)
        stale.lastMessage = message(3, "stale", eventSequence: 3)
        store.setFeed([stale], type: .contactDm)
        #expect(store.conversations.first?.lastMessage?.id.value == 5)
        store.setFeed([stale])
        #expect(store.conversations.first?.lastMessage?.id.value == 5)

        var fresh = conversation(1, lastActivity: 100)
        fresh.lastMessage = message(8, "fresh", eventSequence: 8)
        store.setFeed([fresh], type: .contactDm)
        #expect(store.conversations.first?.lastMessage?.id.value == 8)
    }

    @Test("advanceLastActivity ignores an equal or older date, so the order never moves back")
    func advanceActivityNeverRegresses() {
        var store = ConversationStore()
        store.setFeed([conversation(1, lastActivity: 100), conversation(2, lastActivity: 200)])
        store.advanceLastActivity(to: Date(timeIntervalSince1970: 50), in: conversationID(2))
        store.advanceLastActivity(to: Date(timeIntervalSince1970: 200), in: conversationID(2))
        #expect(store.conversations.map(\.id) == [conversationID(2), conversationID(1)])
        #expect(store.conversations.first?.lastActivity == Date(timeIntervalSince1970: 200))
    }

    @Test("setFeedPreview with an equal message leaves the row untouched")
    func equalPreviewIsANoOp() {
        var store = ConversationStore()
        var row = conversation(1, lastActivity: 100)
        row.lastMessage = message(5, "same", eventSequence: 5)
        store.setFeed([row])
        store.setFeedPreview(message(5, "same", eventSequence: 5), in: conversationID(1))
        #expect(store.conversations == [row])
    }

    @Test("setFeedPreview replaces an equal-version unsupported preview only with a copy that opened")
    func unsupportedPreviewReopens() {
        let sealed = ConversationMessage(
            id: MessageID(value: 5), senderID: nil,
            content: .encrypted(scheme: 2, nonce: Data([1]), ciphertext: Data([2])),
            date: Date(timeIntervalSince1970: 0), unreadSeq: 0, eventSequence: 5
        )
        var store = ConversationStore()
        var row = conversation(1, lastActivity: 100)
        row.lastMessage = sealed.opened(.failure(.unsupported))
        store.setFeed([row])

        store.setFeedPreview(sealed.opened(.failure(.unsupported)), in: conversationID(1))
        #expect(store.conversations.first?.lastMessage?.decryptFailure == .unsupported)
        store.setFeedPreview(sealed.opened(.success((content: .text("hi"), repliedTo: nil))), in: conversationID(1))
        #expect(store.conversations.first?.lastMessage?.content == .text("hi"))
    }

    @Test("advanceLastActivity moves the conversation to the front")
    func advanceActivityResorts() {
        var store = ConversationStore()
        store.setFeed([conversation(1, lastActivity: 100), conversation(2, lastActivity: 200)])
        store.advanceLastActivity(to: Date(timeIntervalSince1970: 999), in: conversationID(1))
        #expect(store.conversations.first?.id == conversationID(1))
    }

    @Test("setFeedPreview advances to a newer message and never regresses to an older one")
    func feedPreviewNeverRegresses() {
        var store = ConversationStore()
        store.setFeed([conversation(1, lastActivity: 100)])
        store.setFeedPreview(message(5, "newest"), in: conversationID(1))
        #expect(store.conversations.first?.lastMessage?.id.value == 5)
        store.setFeedPreview(message(2, "older"), in: conversationID(1))         // older → ignored
        #expect(store.conversations.first?.lastMessage?.id.value == 5)
        store.setFeedPreview(message(9, "newer"), in: conversationID(1))         // newer → wins
        #expect(store.conversations.first?.lastMessage?.id.value == 9)
    }

    @Test("setFeedPreview with a message newer than the row's activity moves the row up")
    func feedPreviewAdvancesActivity() {
        var store = ConversationStore()
        store.setFeed([conversation(1, lastActivity: 100), conversation(2, lastActivity: 200)])
        store.setFeedPreview(message(5, "pushed", at: 300), in: conversationID(1))
        #expect(store.conversations.map(\.id) == [conversationID(1), conversationID(2)])
        #expect(store.conversations.first?.lastActivity == Date(timeIntervalSince1970: 300))
    }

    @Test("setFeedPreview with a message older than the row's activity leaves its position")
    func feedPreviewKeepsNewerActivity() {
        var store = ConversationStore()
        store.setFeed([conversation(1, lastActivity: 100), conversation(2, lastActivity: 200)])
        store.setFeedPreview(message(5, "old", at: 50), in: conversationID(1))
        #expect(store.conversations.map(\.id) == [conversationID(2), conversationID(1)])
        #expect(store.conversations.last?.lastActivity == Date(timeIntervalSince1970: 100))
    }

    // MARK: - Deleted-message previews

    @Test("A metadata refresh whose newest message was deleted keeps the visible preview the row shows")
    func metadataRefreshDoesNotBlankTheRowWithATombstone() {
        var store = ConversationStore()
        store.setFeed([conversation(1, lastActivity: 100)])
        store.setFeedPreview(message(9, "still here"), in: conversationID(1))

        // The server reports the newest message whatever its state, so a delete arrives as a
        // tombstone at a *higher* id than the visible message the row falls back to.
        store.apply(.metadataRefresh(Conversation(
            id: conversationID(1), members: [], lastMessage: tombstone(10),
            lastActivity: Date(timeIntervalSince1970: 100)
        )))

        #expect(store.conversations.first?.lastMessage?.id.value == 9)
    }

    @Test("A feed load previewing a tombstone seats no preview, so no unread splat sits beside a blank row")
    func feedLoadDropsATombstonePreview() {
        let me = UUID()
        var store = ConversationStore()
        // Nothing cached to fall back to: the only message in the chat was deleted.
        store.setFeed([Conversation(
            id: conversationID(1),
            members: [ConversationMember(userID: me, displayName: "", readPointer: MessageID(value: 1))],
            lastMessage: tombstone(10),
            lastActivity: Date(timeIntervalSince1970: 100)
        )])

        #expect(store.conversations.first?.lastMessage == nil)
        #expect(store.conversations.first?.hasUnread(for: me) == false)
    }

    @Test("A tombstone for the previewed message drops it rather than leaving deleted content on the row")
    func deletingThePreviewedMessageClearsIt() {
        var store = ConversationStore()
        store.setFeed([conversation(1, lastActivity: 100)])
        store.setFeedPreview(message(10, "about to go"), in: conversationID(1))

        store.apply(.metadataRefresh(Conversation(
            id: conversationID(1), members: [], lastMessage: tombstone(10),
            lastActivity: Date(timeIntervalSince1970: 100)
        )))
        #expect(store.conversations.first?.lastMessage == nil)

        // The database repair then supplies the message before it — reachable now that the guard has
        // no newer preview to compare against.
        store.setFeedPreview(message(9, "still here"), in: conversationID(1))
        #expect(store.conversations.first?.lastMessage?.id.value == 9)
    }

    @Test("setFeedPreview does not re-sort the feed — activity stays feed-owned")
    func previewDoesNotResort() {
        var store = ConversationStore()
        store.setFeed([conversation(1, lastActivity: 100), conversation(2, lastActivity: 200)])
        store.setFeedPreview(message(5, "fresh"), in: conversationID(1))
        #expect(store.conversations.map(\.id) == [conversationID(2), conversationID(1)])
        #expect(store.conversations.last?.lastMessage?.id.value == 5)
    }

    // MARK: - Optimistic overlay

    @Test("insertPending shows the optimistic message after its anchor; the confirmed window is unchanged")
    func insertPendingDisplaysAfterAnchor() {
        var store = ConversationStore()
        let confirmed = [message(1), message(2)]
        let clientID = UUID()
        store.insertPending(pending(clientID, "c"), anchoredTo: 2, into: conversationID(1))
        #expect(store.displayedMessages(for: conversationID(1), over: confirmed).map(\.stableID) == ["1", "2", clientID.uuidString])
    }

    @Test("markPending flips a pending message to failed")
    func markPendingFailed() {
        var store = ConversationStore()
        let clientID = UUID()
        store.insertPending(pending(clientID, "c"), anchoredTo: 0, into: conversationID(1))
        store.markPending(clientMessageID: clientID, status: .failed, in: conversationID(1))
        #expect(store.pendingMessage(clientMessageID: clientID, in: conversationID(1))?.status == .failed)
    }

    @Test("a failed send keeps its chronological place when newer messages arrive")
    func failedSendHoldsPosition() {
        var store = ConversationStore()
        let clientID = UUID()
        store.insertPending(pending(clientID, "mine"), anchoredTo: 3, into: conversationID(1))  // sent after id 3
        store.markPending(clientMessageID: clientID, status: .failed, in: conversationID(1))
        // A newer confirmed message arrives; the failed send stays after id 3, before id 4.
        let confirmed = [message(1, "a"), message(2, "b"), message(3, "c"), message(4, "later")]
        #expect(displayedTexts(store, conversationID(1), over: confirmed) == ["a", "b", "c", "mine", "later"])
    }

    @Test("a pending anchored older than the window surfaces at the head, not the tail")
    func pendingOlderThanWindowGoesToHead() {
        var store = ConversationStore()
        let clientID = UUID()
        store.insertPending(pending(clientID, "failed", status: .failed), anchoredTo: 3, into: conversationID(1))
        // The rendered window is the newest slice (ids 11...20) — the anchor (3) scrolled out.
        let window = (11...20).map { message(UInt64($0)) }
        let displayed = store.displayedMessages(for: conversationID(1), over: window)
        #expect(displayed.first?.stableID == clientID.uuidString)   // above the window, not dumped at the tail
        #expect(displayed.last?.id.value == 20)
    }

    // MARK: - Reconcile

    @Test("pendingMatch matches a send by sender+content+window without dropping it; dropPending commits")
    func pendingMatchThenDrop() {
        let me = UUID()
        var store = ConversationStore()
        let clientID = UUID()
        store.insertPending(pending(clientID, "c", sender: me, at: 0), anchoredTo: 0, into: conversationID(1))
        let echo = ConversationMessage(id: MessageID(value: 5), senderID: me, content: .text("c"), date: Date(timeIntervalSince1970: 1), unreadSeq: 0)
        #expect(store.pendingMatch(for: echo, in: conversationID(1), excluding: []) == clientID)
        // Matching is non-destructive: the pending row survives a failed persist.
        #expect(store.pendingMessage(clientMessageID: clientID, in: conversationID(1)) != nil)
        store.dropPending(clientMessageID: clientID, confirmedAt: echo.id, in: conversationID(1))
        #expect(store.pendingMessage(clientMessageID: clientID, in: conversationID(1)) == nil)   // committed
    }

    @Test("a claimed send is excluded so one echo can't match twice in a batch")
    func claimedSendExcluded() {
        let me = UUID()
        var store = ConversationStore()
        let clientID = UUID()
        store.insertPending(pending(clientID, "c", sender: me, at: 0), anchoredTo: 0, into: conversationID(1))
        let echo = ConversationMessage(id: MessageID(value: 5), senderID: me, content: .text("c"), date: Date(timeIntervalSince1970: 1), unreadSeq: 0)
        #expect(store.pendingMatch(for: echo, in: conversationID(1), excluding: [clientID]) == nil)
    }

    @Test("a counterpart message with identical text does not match a pending self-send")
    func counterpartDoesNotReconcile() {
        let me = UUID(), them = UUID()
        var store = ConversationStore()
        let clientID = UUID()
        store.insertPending(pending(clientID, "hi", sender: me, at: 0), anchoredTo: 0, into: conversationID(1))
        let counterpart = ConversationMessage(id: MessageID(value: 5), senderID: them, content: .text("hi"), date: Date(timeIntervalSince1970: 0), unreadSeq: 0)
        #expect(store.pendingMatch(for: counterpart, in: conversationID(1), excluding: []) == nil)
        #expect(store.pendingMessage(clientMessageID: clientID, in: conversationID(1)) != nil)   // untouched
    }

    @Test("an old message outside the reconcile window does not match a fresh pending send")
    func oldMessageOutsideWindowDoesNotReconcile() {
        let me = UUID()
        var store = ConversationStore()
        let clientID = UUID()
        store.insertPending(pending(clientID, "hi", sender: me, at: 100_000), anchoredTo: 0, into: conversationID(1))
        let old = ConversationMessage(id: MessageID(value: 5), senderID: me, content: .text("hi"), date: Date(timeIntervalSince1970: 0), unreadSeq: 0)
        #expect(store.pendingMatch(for: old, in: conversationID(1), excluding: []) == nil)     // far outside the 5-min window
    }

    @Test("two identical-text in-flight sends are not cross-wired by an ambiguous echo")
    func ambiguousSendsNotCrossWired() {
        let me = UUID()
        var store = ConversationStore()
        let clientA = UUID(), clientB = UUID()
        store.insertPending(pending(clientA, "hi", sender: me, at: 0), anchoredTo: 0, into: conversationID(1))
        store.insertPending(pending(clientB, "hi", sender: me, at: 0), anchoredTo: 0, into: conversationID(1))
        let echo = ConversationMessage(id: MessageID(value: 5), senderID: me, content: .text("hi"), date: Date(timeIntervalSince1970: 0), unreadSeq: 0)
        #expect(store.pendingMatch(for: echo, in: conversationID(1), excluding: []) == nil)    // ambiguous → leave both
        #expect(store.pendingMessage(clientMessageID: clientA, in: conversationID(1)) != nil)
        #expect(store.pendingMessage(clientMessageID: clientB, in: conversationID(1)) != nil)
    }

    private func echo(_ id: UInt64, _ content: ConversationMessage.Content, sender: UserID?, sentWith clientID: UUID?, at: TimeInterval = 0) -> ConversationMessage {
        ConversationMessage(id: MessageID(value: id), senderID: sender, content: content, date: Date(timeIntervalSince1970: at), unreadSeq: 0, senderClientMessageID: clientID)
    }

    @Test("an echo carrying a client id picks its own send out of two identical-text sends")
    func clientIDEchoPicksItsSendAmongIdenticalTexts() {
        let me = UUID()
        var store = ConversationStore()
        let clientA = UUID(), clientB = UUID()
        store.insertPending(pending(clientA, "hi", sender: me, at: 0), anchoredTo: 0, into: conversationID(1))
        store.insertPending(pending(clientB, "hi", sender: me, at: 0), anchoredTo: 0, into: conversationID(1))
        let echoOfB = echo(5, .text("hi"), sender: me, sentWith: clientB)
        #expect(store.pendingMatch(for: echoOfB, in: conversationID(1), excluding: []) == clientB)
    }

    @Test("an echo carrying a client id matches a photo send whose upload left no blob id")
    func clientIDEchoMatchesPhotoWithoutBlobID() {
        let me = UUID()
        var store = ConversationStore()
        let clientID = UUID()
        let optimistic = MediaAttachment(blobID: nil, width: 4, height: 3, blurhash: nil)
        let row = ConversationMessage(id: MessageID(value: .max), senderID: me, content: .media([optimistic], caption: nil), date: Date(timeIntervalSince1970: 0), unreadSeq: 0, status: .sending, clientMessageID: clientID)
        store.insertPending(row, anchoredTo: 0, into: conversationID(1))
        let uploaded = MediaAttachment(blobID: BlobID(data: Data([1])), width: 4, height: 3, blurhash: "L00000")
        let echoOfPhoto = echo(5, .media([uploaded], caption: nil), sender: me, sentWith: clientID)
        #expect(store.pendingMatch(for: echoOfPhoto, in: conversationID(1), excluding: []) == clientID)
    }

    @Test("an echo carrying a client id matches its send outside the content window")
    func clientIDEchoIgnoresSendTimeWindow() {
        let me = UUID()
        var store = ConversationStore()
        let clientID = UUID()
        store.insertPending(pending(clientID, "hi", sender: me, at: 0), anchoredTo: 0, into: conversationID(1))
        let lateEcho = echo(5, .text("hi"), sender: me, sentWith: clientID, at: 100_000)
        #expect(store.pendingMatch(for: lateEcho, in: conversationID(1), excluding: []) == clientID)
    }

    @Test("an echo carrying an unknown client id matches nothing, even a send with the same text")
    func unknownClientIDEchoDoesNotFallBackToContent() {
        let me = UUID()
        var store = ConversationStore()
        let clientID = UUID()
        store.insertPending(pending(clientID, "hi", sender: me, at: 0), anchoredTo: 0, into: conversationID(1))
        let otherSend = echo(5, .text("hi"), sender: me, sentWith: UUID())
        #expect(store.pendingMatch(for: otherSend, in: conversationID(1), excluding: []) == nil)
        #expect(store.pendingMessage(clientMessageID: clientID, in: conversationID(1)) != nil)
    }

    @Test("an echo carrying a client id matches a send that failed")
    func clientIDEchoMatchesFailedSend() {
        let me = UUID()
        var store = ConversationStore()
        let clientID = UUID()
        store.insertPending(pending(clientID, "hi", sender: me, at: 0), anchoredTo: 0, into: conversationID(1))
        store.markPending(clientMessageID: clientID, status: .failed, in: conversationID(1))
        let landed = echo(5, .text("hi"), sender: me, sentWith: clientID)
        #expect(store.pendingMatch(for: landed, in: conversationID(1), excluding: []) == clientID)
    }

    @Test("an echo carrying a client id leaves a denied send alone")
    func clientIDEchoLeavesDeniedSendAlone() {
        let me = UUID()
        var store = ConversationStore()
        let clientID = UUID()
        store.insertPending(pending(clientID, "hi", sender: me, at: 0), anchoredTo: 0, into: conversationID(1))
        store.markPending(clientMessageID: clientID, status: .failed, refused: true, in: conversationID(1))
        let copy = echo(5, .text("hi"), sender: me, sentWith: clientID)
        #expect(store.pendingMatch(for: copy, in: conversationID(1), excluding: []) == nil)
        #expect(store.pendingMessage(clientMessageID: clientID, in: conversationID(1))?.status == .failed)
    }

    @Test("a denied send sent again matches its echo")
    func resentDeniedSendMatchesItsEcho() {
        let me = UUID()
        var store = ConversationStore()
        let clientID = UUID()
        store.insertPending(pending(clientID, "hi", sender: me, at: 0), anchoredTo: 0, into: conversationID(1))
        store.markPending(clientMessageID: clientID, status: .failed, refused: true, in: conversationID(1))
        store.markPending(clientMessageID: clientID, status: .sending, in: conversationID(1))
        let landed = echo(5, .text("hi"), sender: me, sentWith: clientID)
        #expect(store.pendingMatch(for: landed, in: conversationID(1), excluding: []) == clientID)
    }

    @Test("an echo carrying a client id matches only its sender's send")
    func clientIDEchoFromAnotherSenderDoesNotMatch() {
        let me = UUID(), them = UUID()
        var store = ConversationStore()
        let clientID = UUID()
        store.insertPending(pending(clientID, "hi", sender: me, at: 0), anchoredTo: 0, into: conversationID(1))
        let theirs = echo(5, .text("hi"), sender: them, sentWith: clientID)
        #expect(store.pendingMatch(for: theirs, in: conversationID(1), excluding: []) == nil)
    }

    @Test("an echo carrying a client id matches only a send in its own conversation")
    func clientIDEchoInAnotherConversationDoesNotMatch() {
        let me = UUID()
        var store = ConversationStore()
        let clientID = UUID()
        store.insertPending(pending(clientID, "hi", sender: me, at: 0), anchoredTo: 0, into: conversationID(1))
        let elsewhere = echo(5, .text("hi"), sender: me, sentWith: clientID)
        #expect(store.pendingMatch(for: elsewhere, in: conversationID(2), excluding: []) == nil)
    }

    @Test("an echo carrying a client id already claimed in the batch matches nothing")
    func claimedClientIDEchoDoesNotMatch() {
        let me = UUID()
        var store = ConversationStore()
        let clientID = UUID()
        store.insertPending(pending(clientID, "hi", sender: me, at: 0), anchoredTo: 0, into: conversationID(1))
        let repeated = echo(5, .text("hi"), sender: me, sentWith: clientID)
        #expect(store.pendingMatch(for: repeated, in: conversationID(1), excluding: [clientID]) == nil)
    }

    @Test("a send anchored at 0 (no history at send time) stays at the tail once history lands")
    func unanchoredSendStaysAtTail() {
        let me = UUID()
        var store = ConversationStore()
        let clientID = UUID()
        // Sent while the conversation had no persisted rows (a fresh DB after the schema wipe).
        store.insertPending(pending(clientID, "hi", sender: me), anchoredTo: 0, into: conversationID(1))
        // The history page then lands and the window renders it.
        let window = (100...110).map { message(UInt64($0)) }
        let displayed = store.displayedMessages(for: conversationID(1), over: window)
        #expect(displayed.last?.stableID == clientID.uuidString)    // the send trails — newest thing the user did
        #expect(displayed.first?.id.value == 100)                    // history is not pushed below it
    }

    @Test("setFeedPreview(force:) allows the tombstoned-newest regression the guard otherwise blocks")
    func forcedPreviewRegression() {
        var store = ConversationStore()
        store.setFeed([Conversation(id: conversationID(1), members: [], lastMessage: message(10), lastActivity: Date(timeIntervalSince1970: 0))])
        let previous = message(9)
        store.setFeedPreview(previous, in: conversationID(1))                 // guard blocks the regression
        #expect(store.conversations.first?.lastMessage?.id.value == 10)
        store.setFeedPreview(previous, in: conversationID(1), force: true)    // newest was tombstoned → forced
        #expect(store.conversations.first?.lastMessage?.id.value == 9)
    }

    @Test("dropPending removes a send and keeps a later still-pending send in send order")
    func dropPendingKeepsSendOrder() {
        let me = UUID()
        var store = ConversationStore()
        let clientA = UUID(), clientB = UUID()
        store.insertPending(pending(clientA, "A", sender: me), anchoredTo: 3, into: conversationID(1))
        store.insertPending(pending(clientB, "B", sender: me), anchoredTo: 3, into: conversationID(1))
        // B (sent second) confirms first at id 4; A (sent first, still pending) must stay above it.
        store.dropPending(clientMessageID: clientB, confirmedAt: MessageID(value: 4), in: conversationID(1))
        let confirmed = [message(3, "x"), message(4, "B")]
        #expect(displayedTexts(store, conversationID(1), over: confirmed) == ["x", "A", "B"])
    }

    // MARK: - Cursor + gap detection

    private func sentEvent(sequence: UInt64, count: UInt64 = 1, _ messages: ConversationMessage...) -> DecodedChatEvent {
        DecodedChatEvent(sequence: sequence, count: count, mutations: messages.map { .sent($0) })
    }

    @Test("gap detection advances the frontier only on a contiguous event", arguments: [
        (start: UInt64(5), sequence: UInt64(6), count: UInt64(1), expected: UInt64(6), gapped: false),
        (start: 6, sequence: 9, count: 1, expected: 6, gapped: true),
        (start: 10, sequence: 13, count: 3, expected: 13, gapped: false),
        (start: 10, sequence: 8, count: 1, expected: 10, gapped: false),
    ])
    func gapDetection(start: UInt64, sequence: UInt64, count: UInt64, expected: UInt64, gapped: Bool) {
        var store = ConversationStore()
        store.setAppliedCursor(start, for: conversationID(1))
        let signal = store.apply(.chatEvents(conversationID: conversationID(1), events: [sentEvent(sequence: sequence, count: count, message(sequence, eventSequence: sequence))]))
        #expect(store.appliedCursor(for: conversationID(1)) == expected)
        let expectedSignal: ConversationStore.GapSignal = gapped ? .needsCatchUp(conversationID(1), after: expected) : .none
        #expect(signal == expectedSignal)
    }

    @Test("an unestablished frontier neither advances nor flags a gap")
    func unestablishedFrontier() {
        var store = ConversationStore()
        let signal = store.apply(.chatEvents(conversationID: conversationID(1), events: [sentEvent(sequence: 42, message(42, eventSequence: 42))]))
        #expect(signal == .none)
        #expect(store.appliedCursor(for: conversationID(1)) == 0)   // catch-up owns the cursor until seeded
    }

    @Test("chatEvents bumps the feed activity to the newest sent mutation")
    func chatEventsBumpsActivity() {
        var store = ConversationStore()
        store.setFeed([conversation(1, lastActivity: 0), conversation(2, lastActivity: 500)])
        store.apply(.chatEvents(conversationID: conversationID(1), events: [sentEvent(sequence: 1, message(9, at: 999))]))
        #expect(store.conversations.first?.id == conversationID(1))   // moved to the front by activity
    }

    @Test("setAppliedCursor never regresses; reset clears; seed restores non-zero cursors")
    func cursorLifecycle() {
        var store = ConversationStore()
        store.setAppliedCursor(7, for: conversationID(1))
        store.setAppliedCursor(3, for: conversationID(1))   // lower → ignored
        #expect(store.appliedCursor(for: conversationID(1)) == 7)
        store.setAppliedCursor(9, for: conversationID(1))   // higher → advances
        #expect(store.appliedCursor(for: conversationID(1)) == 9)
        store.resetCursor(for: conversationID(1))
        #expect(store.appliedCursor(for: conversationID(1)) == 0)
        store.seedAppliedCursors([conversationID(1): 12, conversationID(2): 0])
        #expect(store.appliedCursor(for: conversationID(1)) == 12)
        #expect(store.appliedCursor(for: conversationID(2)) == 0)   // zero ignored
    }

    @Test("seeding from a cache read earlier never lowers a cursor a sync already advanced")
    func seedNeverRegresses() {
        var store = ConversationStore()
        store.setAppliedCursor(20, for: conversationID(1))
        store.seedAppliedCursors([conversationID(1): 12, conversationID(2): 5])
        #expect(store.appliedCursor(for: conversationID(1)) == 20)
        #expect(store.appliedCursor(for: conversationID(2)) == 5)
    }

    @Test("reseatCursor forces the cursor regardless of monotonicity (failed-persist recovery)")
    func reseatCursorForces() {
        var store = ConversationStore()
        store.setAppliedCursor(9, for: conversationID(1))
        store.reseatCursor(3, for: conversationID(1))   // lowers it, unlike setAppliedCursor
        #expect(store.appliedCursor(for: conversationID(1)) == 3)
    }

    @Test("readPointersChanged advances a member's READ watermark monotonically")
    func readPointers() {
        let me = UUID()
        var store = ConversationStore()
        store.setFeed([Conversation(
            id: conversationID(1),
            members: [ConversationMember(userID: me, displayName: "", readPointer: MessageID(value: 2))],
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 0)
        )])
        store.apply(.readPointersChanged(conversationID: conversationID(1), pointers: [MemberReadPointer(userID: me, value: MessageID(value: 5))]))
        #expect(store.selfReadPointer(for: conversationID(1), selfUserID: me) == MessageID(value: 5))
        store.apply(.readPointersChanged(conversationID: conversationID(1), pointers: [MemberReadPointer(userID: me, value: MessageID(value: 3))]))
        #expect(store.selfReadPointer(for: conversationID(1), selfUserID: me) == MessageID(value: 5))   // never backward
    }



    // MARK: - Roster updates

    @Test("a roster update for an already-known member patches it in place and advances the summary")
    func rosterUpdatePatchesExistingMember() {
        let other = UUID()
        var store = ConversationStore()
        store.setFeed([Conversation(
            id: conversationID(1),
            members: [ConversationMember(userID: other, displayName: "Old Name")],
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 0),
            rosterSummary: ConversationRosterSummary(memberCount: 1, version: 1)
        )])

        store.apply(.rosterChanged(conversationID: conversationID(1), updates: [
            DecodedRosterUpdate(
                rosterSummary: ConversationRosterSummary(memberCount: 1, version: 2),
                change: .joined(member: ConversationMember(userID: other, displayName: "New Name"), chat: nil)
            )
        ]))

        let conversation = store.conversations.first { $0.id == conversationID(1) }
        #expect(conversation?.members.first { $0.userID == other }?.displayName == "New Name")
        #expect(conversation?.rosterSummary.version == 2)
    }

    @Test("a roster update whose version doesn't advance past the held one is dropped")
    func rosterUpdateDropsStaleVersion() {
        let other = UUID()
        var store = ConversationStore()
        store.setFeed([Conversation(
            id: conversationID(1),
            members: [ConversationMember(userID: other, displayName: "Current")],
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 0),
            rosterSummary: ConversationRosterSummary(memberCount: 1, version: 5)
        )])

        store.apply(.rosterChanged(conversationID: conversationID(1), updates: [
            DecodedRosterUpdate(
                rosterSummary: ConversationRosterSummary(memberCount: 1, version: 5), // not greater — dropped
                change: .joined(member: ConversationMember(userID: other, displayName: "Stale"), chat: nil)
            )
        ]))

        let conversation = store.conversations.first { $0.id == conversationID(1) }
        #expect(conversation?.members.first?.displayName == "Current")
        #expect(conversation?.rosterSummary.version == 5)
    }

    @Test("a join for a brand-new member inserts them into the roster")
    func rosterUpdateInsertsNewMember() {
        let existing = UUID()
        let joiner = UUID()
        var store = ConversationStore()
        store.setFeed([Conversation(
            id: conversationID(1),
            members: [ConversationMember(userID: existing, displayName: "Existing")],
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 0),
            rosterSummary: ConversationRosterSummary(memberCount: 1, version: 1)
        )])

        store.apply(.rosterChanged(conversationID: conversationID(1), updates: [
            DecodedRosterUpdate(
                rosterSummary: ConversationRosterSummary(memberCount: 2, version: 2),
                change: .joined(member: ConversationMember(userID: joiner, displayName: "Joiner"), chat: nil)
            )
        ]))

        let members = store.conversations.first { $0.id == conversationID(1) }?.members ?? []
        #expect(members.map(\.userID).contains(joiner))
        #expect(members.count == 2)
    }

    @Test("a leave removes the named member from the roster")
    func rosterUpdateRemovesMember() {
        let leaving = UUID()
        var store = ConversationStore()
        store.setFeed([Conversation(
            id: conversationID(1),
            members: [ConversationMember(userID: leaving, displayName: "Leaving")],
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 0),
            rosterSummary: ConversationRosterSummary(memberCount: 1, version: 1)
        )])

        store.apply(.rosterChanged(conversationID: conversationID(1), updates: [
            DecodedRosterUpdate(rosterSummary: ConversationRosterSummary(memberCount: 0, version: 2), change: .left(userID: leaving))
        ]))

        let members = store.conversations.first { $0.id == conversationID(1) }?.members ?? []
        #expect(members.isEmpty)
    }

    @Test("An older group feed keeps the stream's joins and leaves but can advance the viewer's read pointer")
    func staleGroupFeedKeepsRoster() throws {
        let me = UUID(), leaving = UUID(), joining = UUID()
        var store = ConversationStore(selfUserID: me)
        var group = Conversation(
            id: conversationID(1),
            members: [
                ConversationMember(userID: me, displayName: "Me"),
                ConversationMember(userID: leaving, displayName: "Leaving"),
            ],
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 0),
            type: .group,
            rosterSummary: ConversationRosterSummary(memberCount: 2, version: 1)
        )
        store.setGroupFeed([group])
        let joined = ConversationMember(userID: joining, displayName: "Joined", version: 3)
        let summary = ConversationRosterSummary(memberCount: 2, version: 3)
        store.applyRosterUpdates([
            .init(rosterSummary: .init(memberCount: 1, version: 2), change: .left(userID: leaving)),
            .init(rosterSummary: summary, change: .joined(member: joined, chat: nil)),
        ], in: group.id)

        group.members[0].readPointer = MessageID(value: 7)
        store.mergeGroupFeed([group])

        let held = try #require(store.conversation(withID: group.id))
        #expect(held.rosterSummary == summary)
        #expect(held.members == [group.members[0], joined])

        // An equal-version snapshot can fill in a partial roster, and a later rejoin is valid.
        group.rosterSummary = summary
        group.members = [ConversationMember(userID: joining, displayName: "Updated")]
        store.setGroupFeed([group])
        #expect(store.conversation(withID: group.id)?.members.first?.displayName == "Updated")
        group.rosterSummary = .init(memberCount: 3, version: 4)
        group.members = [ConversationMember(userID: leaving, displayName: "Back", version: 4)]
        store.setGroupFeed([group])
        #expect(store.conversation(withID: group.id)?.members.count == 3)
    }

    @Test("a roster update for a conversation the store doesn't hold is a no-op")
    func rosterUpdateUnknownConversationNoOp() {
        var store = ConversationStore()
        store.apply(.rosterChanged(conversationID: conversationID(9), updates: [
            DecodedRosterUpdate(rosterSummary: ConversationRosterSummary(memberCount: 1, version: 1), change: .left(userID: UUID()))
        ]))
        #expect(store.conversations.isEmpty)
    }

    @Test("remove(_:) drops a conversation from the feed")
    func removeConversationDropsFromFeed() {
        var store = ConversationStore()
        store.setFeed([conversation(1, lastActivity: 0), conversation(2, lastActivity: 1)])
        store.remove(conversationID(1))
        #expect(store.conversations.map(\.id) == [conversationID(2)])
    }
}
