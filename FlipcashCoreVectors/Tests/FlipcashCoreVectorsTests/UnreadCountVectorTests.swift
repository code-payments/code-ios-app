//
//  UnreadCountVectorTests.swift
//  FlipcashCoreVectorsTests
//

import Foundation
import Testing
@testable import FlipcashCore

/// `test-vectors/unread_count.json`. Synced copy: a failure is fixed in the canonical fixture or in
/// `UnreadCountRule` / `ConversationStore`, never by editing the copy here.
struct UnreadCountFixture: Decodable {

    struct Pointer: Decodable {
        let value: UInt64
        let unreadSeq: UInt64?
        let local: Bool?

        var state: ReadPointerState {
            ReadPointerState(value: MessageID(value: value), unreadSeq: unreadSeq)
        }
    }

    struct Latest: Decodable {
        let id: UInt64
        let unreadSeq: UInt64
    }

    struct Count: Decodable {
        struct Expected: Decodable {
            let count: UInt64
            let rule: Int
            let fetch: Bool
        }
        let name: String
        let latest: Latest
        let pointer: Pointer?
        let fetchedUnreadSeq: UInt64?
        let expected: Expected
    }

    struct Merge: Decodable {
        let name: String
        let held: Pointer?
        let copy: Pointer
        let expected: Pointer
    }

    let count: [Count]
    let merge: [Merge]

    static func load() throws -> UnreadCountFixture {
        let url = try #require(
            Bundle.module.url(forResource: "unread_count", withExtension: "json", subdirectory: "Fixtures")
        )
        return try JSONDecoder().decode(UnreadCountFixture.self, from: Data(contentsOf: url))
    }
}

@Suite struct UnreadCountVectorTests {

    private let me = UUID()
    private let them = UUID()
    private let conversationID = ConversationID(data: Data(repeating: 1, count: 32))

    @Test func countMatchesTheCrossPlatformVectors() throws {
        let fixture = try UnreadCountFixture.load()
        #expect(!fixture.count.isEmpty)

        for vector in fixture.count {
            let latestID = MessageID(value: vector.latest.id)
            let pointer = vector.pointer?.state
            var lookups: [MessageID] = []

            let count = UnreadCountRule.count(
                latestID: latestID,
                latestUnreadSeq: vector.latest.unreadSeq,
                pointer: pointer
            ) { messageID in
                lookups.append(messageID)
                return vector.fetchedUnreadSeq
            }

            #expect(count == vector.expected.count, "\(vector.name): count")
            #expect(UnreadCountRule(latestID: latestID, pointer: pointer).rawValue == vector.expected.rule, "\(vector.name): rule")
            #expect(lookups == (vector.expected.fetch ? [pointer?.value].compactMap { $0 } : []), "\(vector.name): fetch")
        }
    }

    @Test func mergeMatchesTheCrossPlatformVectors() throws {
        let fixture = try UnreadCountFixture.load()
        #expect(!fixture.merge.isEmpty)

        for vector in fixture.merge {
            let expected = vector.expected.state
            #expect(ReadPointerState.merged(vector.copy.state, over: vector.held?.state) == expected, "\(vector.name): merged")

            if vector.copy.local == true {
                var store = store(holding: vector.held)
                store.advanceSelfReadPointer(
                    to: MessageID(value: vector.copy.value),
                    unreadSeq: vector.copy.unreadSeq,
                    in: conversationID,
                    selfUserID: me
                )
                #expect(selfPointer(in: store) == expected, "\(vector.name): local advance")
                continue
            }

            var streamed = store(holding: vector.held)
            streamed.apply(.readPointersChanged(conversationID: conversationID, pointers: [
                MemberReadPointer(userID: me, value: MessageID(value: vector.copy.value), unreadSeq: vector.copy.unreadSeq),
            ]))
            #expect(selfPointer(in: streamed) == expected, "\(vector.name): stream")

            var loaded = store(holding: vector.held)
            loaded.setFeed([conversation(selfPointer: vector.copy.state)], type: .contactDm)
            #expect(selfPointer(in: loaded) == expected, "\(vector.name): feed load")
        }
    }

    private func store(holding held: UnreadCountFixture.Pointer?) -> ConversationStore {
        var store = ConversationStore(selfUserID: me)
        store.setFeed([conversation(selfPointer: held?.state)])
        return store
    }

    private func conversation(selfPointer: ReadPointerState?) -> Conversation {
        Conversation(
            id: conversationID,
            members: [
                ConversationMember(
                    userID: me,
                    displayName: "",
                    readPointer: selfPointer?.value,
                    readPointerUnreadSeq: selfPointer?.unreadSeq
                ),
                ConversationMember(userID: them, displayName: "Them"),
            ],
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 0),
            type: .contactDm
        )
    }

    private func selfPointer(in store: ConversationStore) -> ReadPointerState? {
        store.conversation(withID: conversationID)?.members.first { $0.userID == me }?.readPointerState
    }
}
