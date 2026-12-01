//
//  ConversationStoreReadPointerTests.swift
//  FlipcashCoreTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import Foundation
@testable import FlipcashCore

@Suite("ConversationStore self READ pointer")
struct ConversationStoreReadPointerTests {

    private let me = UUID()
    private let them = UUID()

    private func conversationID(_ byte: UInt8) -> ConversationID {
        ConversationID(data: Data(repeating: byte, count: 32))
    }

    private func conversation(_ byte: UInt8, pointer: UInt64?, type: ConversationType = .contactDm) -> Conversation {
        Conversation(
            id: conversationID(byte),
            members: [
                ConversationMember(userID: me, displayName: "", readPointer: pointer.map(MessageID.init(value:))),
                ConversationMember(userID: them, displayName: "Them"),
            ],
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 0),
            type: type
        )
    }

    private func pointer(_ store: ConversationStore, _ byte: UInt8) -> MessageID? {
        store.selfReadPointer(for: conversationID(byte), selfUserID: me)
    }

    @Test("A local advance is recorded as unsynced until the server takes it")
    func localAdvanceIsUnsynced() {
        var store = ConversationStore(selfUserID: me)
        store.setFeed([conversation(1, pointer: 3)])

        store.advanceSelfReadPointer(to: MessageID(value: 5), unreadSeq: nil, in: conversationID(1), selfUserID: me)
        #expect(pointer(store, 1) == MessageID(value: 5))
        #expect(store.unsyncedSelfReadPointers[conversationID(1)] == MessageID(value: 5))

        store.didSyncSelfReadPointer(MessageID(value: 5), in: conversationID(1))
        #expect(store.unsyncedSelfReadPointers.isEmpty)
    }

    @Test("An older sync doesn't clear a later local advance")
    func olderSyncKeepsLaterAdvance() {
        var store = ConversationStore(selfUserID: me)
        store.setFeed([conversation(1, pointer: 3)])
        store.advanceSelfReadPointer(to: MessageID(value: 5), unreadSeq: nil, in: conversationID(1), selfUserID: me)
        store.advanceSelfReadPointer(to: MessageID(value: 7), unreadSeq: nil, in: conversationID(1), selfUserID: me)

        store.didSyncSelfReadPointer(MessageID(value: 5), in: conversationID(1))
        #expect(store.unsyncedSelfReadPointers[conversationID(1)] == MessageID(value: 7))
    }

    @Test("A feed load with an older server pointer keeps the local one, and marks it unsynced")
    func feedLoadNeverLowersSelfPointer() {
        var store = ConversationStore(selfUserID: me)
        store.setFeed([conversation(1, pointer: 3)])
        store.advanceSelfReadPointer(to: MessageID(value: 5), unreadSeq: nil, in: conversationID(1), selfUserID: me)
        store.didSyncSelfReadPointer(MessageID(value: 5), in: conversationID(1))

        store.setFeed([conversation(1, pointer: 3)], type: .contactDm)

        #expect(pointer(store, 1) == MessageID(value: 5))
        #expect(store.unsyncedSelfReadPointers[conversationID(1)] == MessageID(value: 5))
    }

    @Test("A server pointer that catches up clears the unsynced entry")
    func serverCatchingUpClearsUnsynced() {
        var store = ConversationStore(selfUserID: me)
        store.setFeed([conversation(1, pointer: 3)])
        store.advanceSelfReadPointer(to: MessageID(value: 5), unreadSeq: nil, in: conversationID(1), selfUserID: me)

        store.setFeed([conversation(1, pointer: 6)], type: .contactDm)

        #expect(pointer(store, 1) == MessageID(value: 6))
        #expect(store.unsyncedSelfReadPointers.isEmpty)
    }

    @Test("A metadata refresh never lowers the self pointer")
    func metadataRefreshNeverLowersSelfPointer() {
        var store = ConversationStore(selfUserID: me)
        store.setFeed([conversation(1, pointer: 3)])
        store.advanceSelfReadPointer(to: MessageID(value: 5), unreadSeq: nil, in: conversationID(1), selfUserID: me)

        store.apply(.metadataRefresh(conversation(1, pointer: nil)))

        #expect(pointer(store, 1) == MessageID(value: 5))
        #expect(store.unsyncedSelfReadPointers[conversationID(1)] == MessageID(value: 5))
    }

    @Test("A group refresh whose roster subset omits the viewer keeps the local pointer unsynced")
    func groupRefreshWithoutSelfKeepsPointerUnsynced() {
        var store = ConversationStore(selfUserID: me)
        store.setFeed([conversation(1, pointer: 3, type: .group)])
        store.advanceSelfReadPointer(to: MessageID(value: 5), unreadSeq: nil, in: conversationID(1), selfUserID: me)

        store.apply(.metadataRefresh(Conversation(
            id: conversationID(1),
            members: [ConversationMember(userID: them, displayName: "Them")],
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 0),
            type: .group
        )))

        #expect(pointer(store, 1) == MessageID(value: 5))
        #expect(store.unsyncedSelfReadPointers[conversationID(1)] == MessageID(value: 5))
    }

    @Test("A streamed self pointer at or past the local one clears the unsynced entry")
    func streamedSelfPointerClearsUnsynced() {
        var store = ConversationStore(selfUserID: me)
        store.setFeed([conversation(1, pointer: 3)])
        store.advanceSelfReadPointer(to: MessageID(value: 5), unreadSeq: nil, in: conversationID(1), selfUserID: me)

        store.apply(.readPointersChanged(conversationID: conversationID(1), pointers: [MemberReadPointer(userID: them, value: MessageID(value: 9))]))
        #expect(store.unsyncedSelfReadPointers[conversationID(1)] == MessageID(value: 5))

        store.apply(.readPointersChanged(conversationID: conversationID(1), pointers: [MemberReadPointer(userID: me, value: MessageID(value: 5))]))
        #expect(store.unsyncedSelfReadPointers.isEmpty)
    }

    @Test("A streamed pointer's unreadSeq moves with its value: a higher copy replaces both, a lower one is ignored whole")
    func streamedPointerUnreadSeqMovesWithValue() {
        var store = ConversationStore(selfUserID: me)
        store.setFeed([conversation(1, pointer: 3)])
        func counterpart() -> ConversationMember? {
            store.conversation(withID: conversationID(1))?.members.first { $0.userID == them }
        }

        store.apply(.readPointersChanged(conversationID: conversationID(1), pointers: [MemberReadPointer(userID: them, value: MessageID(value: 6), unreadSeq: 0)]))
        #expect(counterpart()?.readPointer == MessageID(value: 6))
        #expect(counterpart()?.readPointerUnreadSeq == 0)

        store.apply(.readPointersChanged(conversationID: conversationID(1), pointers: [MemberReadPointer(userID: them, value: MessageID(value: 4), unreadSeq: 2)]))
        #expect(counterpart()?.readPointer == MessageID(value: 6))
        #expect(counterpart()?.readPointerUnreadSeq == 0)

        store.apply(.readPointersChanged(conversationID: conversationID(1), pointers: [MemberReadPointer(userID: them, value: MessageID(value: 8))]))
        #expect(counterpart()?.readPointer == MessageID(value: 8))
        #expect(counterpart()?.readPointerUnreadSeq == nil)
    }

    @Test("A streamed copy at the held pointer fills a missing unreadSeq and keeps the read time")
    func streamedEqualCopyFillsStampKeepingReadTime() {
        var store = ConversationStore(selfUserID: me)
        store.setFeed([conversation(1, pointer: 3)])
        let readAt = Date(timeIntervalSince1970: 100)
        store.apply(.readPointersChanged(conversationID: conversationID(1), pointers: [MemberReadPointer(userID: them, value: MessageID(value: 6), date: readAt)]))

        store.apply(.readPointersChanged(conversationID: conversationID(1), pointers: [
            MemberReadPointer(userID: them, value: MessageID(value: 6), date: Date(timeIntervalSince1970: 200), unreadSeq: 5),
        ]))

        let counterpart = store.conversation(withID: conversationID(1))?.members.first { $0.userID == them }
        #expect(counterpart?.readPointerState == ReadPointerState(value: MessageID(value: 6), unreadSeq: 5))
        #expect(counterpart?.readPointerTimestamp == readAt)
    }

    private func selfPointerState(_ store: ConversationStore, _ byte: UInt8) -> ReadPointerState? {
        store.conversation(withID: conversationID(byte))?.members.first { $0.userID == me }?.readPointerState
    }

    private func conversation(_ byte: UInt8, pointer: ReadPointerState) -> Conversation {
        var conversation = conversation(byte, pointer: pointer.value.value)
        conversation.members[0].readPointerUnreadSeq = pointer.unreadSeq
        return conversation
    }

    @Test("A local advance keeps the stamp of the message it moved to")
    func localAdvanceKeepsStamp() {
        var store = ConversationStore(selfUserID: me)
        store.setFeed([conversation(1, pointer: ReadPointerState(value: MessageID(value: 3), unreadSeq: 2))])

        store.advanceSelfReadPointer(to: MessageID(value: 5), unreadSeq: 4, in: conversationID(1), selfUserID: me)

        #expect(selfPointerState(store, 1) == ReadPointerState(value: MessageID(value: 5), unreadSeq: 4))
    }

    @Test("A feed load behind the local advance keeps the local pointer's stamp")
    func feedLoadBehindLocalAdvanceKeepsStamp() {
        var store = ConversationStore(selfUserID: me)
        store.setFeed([conversation(1, pointer: 3)])
        store.advanceSelfReadPointer(to: MessageID(value: 5), unreadSeq: 4, in: conversationID(1), selfUserID: me)

        store.setFeed([conversation(1, pointer: ReadPointerState(value: MessageID(value: 3), unreadSeq: 2))], type: .contactDm)

        #expect(selfPointerState(store, 1) == ReadPointerState(value: MessageID(value: 5), unreadSeq: 4))
        #expect(store.unsyncedSelfReadPointers[conversationID(1)] == MessageID(value: 5))
    }

    @Test("A feed copy at the held pointer keeps the held unreadSeq, and still clears the unsynced entry")
    func equalFeedCopyKeepsHeldStamp() {
        var store = ConversationStore(selfUserID: me)
        store.setFeed([conversation(1, pointer: 3)])
        store.advanceSelfReadPointer(to: MessageID(value: 5), unreadSeq: 4, in: conversationID(1), selfUserID: me)

        store.setFeed([conversation(1, pointer: ReadPointerState(value: MessageID(value: 5)))], type: .contactDm)

        #expect(selfPointerState(store, 1) == ReadPointerState(value: MessageID(value: 5), unreadSeq: 4))
        #expect(store.unsyncedSelfReadPointers.isEmpty)
    }

    @Test("A feed copy at a held pointer without unreadSeq fills it")
    func equalFeedCopyFillsMissingStamp() {
        var store = ConversationStore(selfUserID: me)
        store.setFeed([conversation(1, pointer: 5)])

        store.setFeed([conversation(1, pointer: ReadPointerState(value: MessageID(value: 5), unreadSeq: 4))], type: .contactDm)

        #expect(selfPointerState(store, 1) == ReadPointerState(value: MessageID(value: 5), unreadSeq: 4))
    }

    @Test("mergingSelfReadPointer previews the feed copy's merge without changing the store")
    func mergingPreviewLeavesStore() {
        var store = ConversationStore(selfUserID: me)
        store.setFeed([conversation(1, pointer: ReadPointerState(value: MessageID(value: 5), unreadSeq: 4))])

        let merged = store.mergingSelfReadPointer(into: conversation(1, pointer: 5))

        #expect(merged.members.first { $0.userID == me }?.readPointerState == ReadPointerState(value: MessageID(value: 5), unreadSeq: 4))
        #expect(store.unsyncedSelfReadPointers.isEmpty)
    }

    @Test("A roster join naming the viewer merges their READ pointer instead of replacing it")
    func selfRosterJoinMergesPointer() {
        var store = ConversationStore(selfUserID: me)
        store.setFeed([conversation(1, pointer: 3, type: .group)])
        store.advanceSelfReadPointer(to: MessageID(value: 5), unreadSeq: 4, in: conversationID(1), selfUserID: me)
        let rejoined = ConversationMember(userID: me, displayName: "Me", readPointer: MessageID(value: 3))

        store.apply(.rosterChanged(conversationID: conversationID(1), updates: [
            DecodedRosterUpdate(rosterSummary: ConversationRosterSummary(memberCount: 2, version: 1), change: .joined(member: rejoined, chat: nil)),
        ]))

        let viewer = store.conversation(withID: conversationID(1))?.members.first { $0.userID == me }
        #expect(viewer?.readPointerState == ReadPointerState(value: MessageID(value: 5), unreadSeq: 4))
        #expect(viewer?.displayName == "Me")
    }

    @Test("Loading one feed type leaves another type's unsynced pointer alone")
    func typedFeedLoadLeavesOtherTypes() {
        var store = ConversationStore(selfUserID: me)
        store.setFeed([conversation(1, pointer: 3), conversation(2, pointer: 1, type: .tipDm)])
        store.advanceSelfReadPointer(to: MessageID(value: 5), unreadSeq: nil, in: conversationID(1), selfUserID: me)

        store.setFeed([conversation(2, pointer: 1, type: .tipDm)], type: .tipDm)

        #expect(store.unsyncedSelfReadPointers[conversationID(1)] == MessageID(value: 5))
        #expect(pointer(store, 1) == MessageID(value: 5))
    }
}
