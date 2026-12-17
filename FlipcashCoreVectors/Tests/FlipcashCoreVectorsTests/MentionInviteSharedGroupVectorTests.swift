//
//  MentionInviteSharedGroupVectorTests.swift
//  FlipcashCoreVectorsTests
//

import Foundation
import Testing
@testable import FlipcashCore

/// `test-vectors/mention_invite_shared_group.json`. Synced copy: a failure is fixed in the
/// canonical fixture or in `MentionInvite`, never by editing the copy here.
struct MentionInviteSharedGroupFixture: Decodable {

    struct Chat: Decodable {
        let id: String
        let isGroup: Bool
        let isPrivate: Bool
        let lastActivity: Double
    }

    struct Roster: Decodable {
        let members: [String]
        let listed: Int
        let memberCount: Int
    }

    struct Expected: Decodable {
        let candidates: [String]
        let reads: [String]
        let sharedGroup: String?
    }

    struct Case: Decodable {
        let name: String
        let person: String
        let current: String
        let chats: [Chat]
        let rosters: [String: Roster]
        let expected: Expected
    }

    let candidateLimit: Int
    let cases: [Case]

    static func load() throws -> MentionInviteSharedGroupFixture {
        let url = try #require(
            Bundle.module.url(forResource: "mention_invite_shared_group", withExtension: "json", subdirectory: "Fixtures")
        )
        return try JSONDecoder().decode(MentionInviteSharedGroupFixture.self, from: Data(contentsOf: url))
    }
}

@Suite struct MentionInviteSharedGroupVectorTests {

    private actor ReadLog {
        var ids: [ConversationID] = []
        func append(_ id: ConversationID) { ids.append(id) }
    }

    @Test func candidateLimitMatches() throws {
        #expect(try MentionInviteSharedGroupFixture.load().candidateLimit == MentionInvite.candidateLimit)
    }

    @Test func searchMatchesTheCrossPlatformVectors() async throws {
        let fixture = try MentionInviteSharedGroupFixture.load()
        #expect(!fixture.cases.isEmpty)

        for vector in fixture.cases {
            var users: [String: UUID] = [:]
            func user(_ name: String) -> UUID {
                if let id = users[name] { return id }
                let id = UUID()
                users[name] = id
                return id
            }

            let chats = vector.chats.map {
                MentionInvite.Chat(
                    id: Self.id($0.id),
                    isGroup: $0.isGroup,
                    isPrivate: $0.isPrivate,
                    lastActivity: Date(timeIntervalSince1970: $0.lastActivity)
                )
            }
            var rosters: [ConversationID: MentionInvite.RosterRead] = [:]
            for (id, roster) in vector.rosters {
                rosters[Self.id(id)] = MentionInvite.RosterRead(
                    members: Set(roster.members.map(user)),
                    listed: roster.listed,
                    memberCount: roster.memberCount
                )
            }
            let person = user(vector.person)

            let candidates = MentionInvite.candidates(from: chats, excluding: Self.id(vector.current))
            #expect(candidates == vector.expected.candidates.map(Self.id), "\(vector.name)")

            let log = ReadLog()
            let snapshot = rosters
            let found = try await MentionInvite.sharedGroup(with: person, in: candidates) { id in
                await log.append(id)
                return try #require(snapshot[id])
            }
            #expect(found == vector.expected.sharedGroup.map(Self.id), "\(vector.name)")
            #expect(await log.ids == vector.expected.reads.map(Self.id), "\(vector.name)")
        }
    }

    private static func id(_ hex: String) -> ConversationID {
        var bytes = [UInt8]()
        var index = hex.startIndex
        while let next = hex.index(index, offsetBy: 2, limitedBy: hex.endIndex), index < hex.endIndex {
            bytes.append(UInt8(hex[index..<next], radix: 16) ?? 0)
            index = next
        }
        return ConversationID(data: Data(bytes))
    }
}
