//
//  GroupListSearchVectorTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
@testable import Flipcash
import FlipcashCore
import FlipcashStore

/// The shared Groups list search vectors (`test-vectors/group_list_search.json` in the
/// orchestrator repo, copied byte for byte), run against the functions the Groups list uses.
@Suite("Groups list search vectors")
struct GroupListSearchVectorTests {

    private final class BundleToken {}

    // MARK: - Fixture

    struct Member: Decodable {
        let id: String
        let name: String
        let handle: String?
    }

    struct Chat: Decodable {
        let id: String
        let name: String
        let type: String
        let listed: Bool
        let members: [Member]
    }

    struct Message: Decodable {
        let id: UInt64
        let chat: String
        let sender: String
        let sentAt: Double
        let kind: String
        let text: String?
    }

    struct Scene: Decodable {
        let viewer: String
        let knownNames: [String: String]
        let chats: [Chat]
        let messages: [Message]
    }

    struct NormalizeCase: Decodable {
        struct Expect: Decodable { let query: String? }
        let name: String
        let raw: String
        let expect: Expect
    }

    struct MatchCase: Decodable {
        struct Expect: Decodable {
            let matches: Bool
            let range: [Int]?
        }
        let name: String
        let text: String?
        let query: String
        let expect: Expect
    }

    struct ChatsCase: Decodable {
        struct Row: Decodable, Equatable, CustomStringConvertible {
            let chat: String
            let person: String?
            var description: String { "\(chat)/\(person ?? "-")" }
        }
        let name: String
        let scene: String
        let query: String
        let expect: [Row]
    }

    struct MessagesCase: Decodable {
        struct Row: Decodable, Equatable, CustomStringConvertible {
            let chat: String
            let message: UInt64
            let text: String
            var description: String { "\(chat)/\(message): \(text)" }
        }
        let name: String
        let scene: String
        let query: String
        let expect: [Row]
    }

    struct ExcerptCase: Decodable {
        struct Expect: Decodable {
            let excerpt: String
            let range: [Int]
        }
        let name: String
        let text: String
        let query: String
        let expect: Expect
    }

    struct AuthorCase: Decodable {
        struct Expect: Decodable {
            let author: String
            let name: String?
        }
        let name: String
        let scene: String
        let message: UInt64
        let expect: Expect
    }

    struct Fixture: Decodable {
        let inviteLinkLabel: String
        let excerptLead: Int
        let scenes: [String: Scene]
        let normalize: [NormalizeCase]
        let match: [MatchCase]
        let chats: [ChatsCase]
        let messages: [MessagesCase]
        let excerpts: [ExcerptCase]
        let authors: [AuthorCase]
    }

    private let fixture: Fixture

    init() throws {
        let url = try #require(Bundle(for: BundleToken.self).url(forResource: "group_list_search", withExtension: "json"))
        fixture = try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    // MARK: - Scene building

    /// A stable id per scene name, so the same name is the same person or chat in every case.
    private static func userID(_ name: String) -> UserID {
        var bytes = Array(name.utf8.prefix(16))
        bytes += Array(repeating: 0, count: 16 - bytes.count)
        return UUID(uuid: (
            bytes[0], bytes[1], bytes[2], bytes[3], bytes[4], bytes[5], bytes[6], bytes[7],
            bytes[8], bytes[9], bytes[10], bytes[11], bytes[12], bytes[13], bytes[14], bytes[15]
        ))
    }

    private static func conversationID(_ name: String) -> ConversationID {
        var bytes = Array(name.utf8.prefix(32))
        bytes += Array(repeating: 0, count: 32 - bytes.count)
        return ConversationID(data: Data(bytes))
    }

    private struct Built {
        let viewer: UserID
        let listed: [Conversation]
        let all: [ConversationID: Conversation]
        let names: [ConversationID: String]
        let chatNames: [ConversationID: String]
        let messages: [SearchableMessage]
        let knownNames: [UserID: String]

        func knownName(_ id: UserID) -> String? { knownNames[id] }
    }

    private func build(_ sceneName: String) throws -> Built {
        let scene = try #require(fixture.scenes[sceneName], "Unknown scene \(sceneName)")
        var all: [ConversationID: Conversation] = [:]
        var names: [ConversationID: String] = [:]
        var chatNames: [ConversationID: String] = [:]
        var listed: [Conversation] = []
        for chat in scene.chats {
            let id = Self.conversationID(chat.id)
            let conversation = Conversation(
                id: id,
                members: chat.members.map {
                    ConversationMember(
                        userID: Self.userID($0.id),
                        displayName: $0.name,
                        username: $0.handle.flatMap(Username.init)
                    )
                },
                lastMessage: nil,
                lastActivity: Date(timeIntervalSince1970: 0),
                type: chat.type == "dm" ? .contactDm : .group,
                title: chat.name
            )
            all[id] = conversation
            names[id] = chat.name
            chatNames[id] = chat.id
            if chat.listed { listed.append(conversation) }
        }
        let messages = try scene.messages.map { message in
            let content: ConversationMessage.Content
            switch message.kind {
            case "text":
                content = .text(try #require(message.text))
            case "media":
                let attachment = MediaAttachment(blobID: BlobID(data: Data([1])), width: 1, height: 1, blurhash: nil)
                content = .media([attachment], caption: message.text)
            case "shareProfile":
                let handle = try #require(message.text)
                let username = try #require(Username(handle))
                content = .widget(.shareProfile(ShareProfileWidget(username: username)))
            case "deleted":
                content = .deleted(.init(deletedBy: nil, deletedAt: Date(timeIntervalSince1970: message.sentAt)))
            default:
                Issue.record("Unknown message kind \(message.kind)")
                content = .text("")
            }
            return SearchableMessage(
                conversationID: Self.conversationID(message.chat),
                message: ConversationMessage(
                    id: MessageID(value: message.id),
                    senderID: Self.userID(message.sender),
                    content: content,
                    date: Date(timeIntervalSince1970: message.sentAt),
                    unreadSeq: 0
                )
            )
        }
        let knownNames = Dictionary(uniqueKeysWithValues: scene.knownNames.map { (Self.userID($0.key), $0.value) })
        return Built(
            viewer: Self.userID(scene.viewer),
            listed: listed,
            all: all,
            names: names,
            chatNames: chatNames,
            messages: messages,
            knownNames: knownNames
        )
    }

    /// `range` in UTF-16 code units, half-open, as the vectors write it.
    private static func utf16(_ range: Range<String.Index>, in text: String) -> [Int] {
        let utf16 = text.utf16
        return [
            utf16.distance(from: utf16.startIndex, to: range.lowerBound),
            utf16.distance(from: utf16.startIndex, to: range.upperBound),
        ]
    }

    // MARK: - Sections

    @Test("Constants match")
    func constants() {
        #expect(fixture.excerptLead == GroupListSearch.excerptLead)
        #expect(fixture.inviteLinkLabel == InviteLinkText.placeholder)
    }

    @Test("Normalize")
    func normalize() {
        #expect(!fixture.normalize.isEmpty)
        for c in fixture.normalize {
            #expect(GroupListSearch.normalized(c.raw) == c.expect.query, "\(c.name)")
        }
    }

    @Test("Match")
    func match() {
        #expect(!fixture.match.isEmpty)
        for c in fixture.match {
            #expect(GroupListSearch.matches(c.text, c.query) == c.expect.matches, "\(c.name)")
            let range = c.text.flatMap { text in GroupListSearch.match(of: c.query, in: text).map { Self.utf16($0, in: text) } }
            #expect(range == c.expect.range, "\(c.name)")
        }
    }

    @Test("Chats, whatever order the store returns the messages in")
    func chats() throws {
        #expect(!fixture.chats.isEmpty)
        for c in fixture.chats {
            let scene = try build(c.scene)
            for stored in [scene.messages, scene.messages.reversed()] {
                let senders = GroupListSearch.senders(in: stored)
                let found = GroupListSearch.chats(
                    scene.listed,
                    query: c.query,
                    name: { scene.names[$0.id] ?? "" },
                    people: { conversation in
                        GroupListSearch.people(
                            in: conversation,
                            selfUserID: scene.viewer,
                            senders: senders[conversation.id] ?? [],
                            knownName: scene.knownName
                        )
                    }
                )
                let rows = found.map { ChatsCase.Row(chat: scene.chatNames[$0.id] ?? "?", person: $0.person) }
                #expect(rows == c.expect, "\(c.name)")
            }
        }
    }

    @Test("Messages, whatever order the store returns them in")
    func messages() throws {
        #expect(!fixture.messages.isEmpty)
        for c in fixture.messages {
            let scene = try build(c.scene)
            for stored in [scene.messages, scene.messages.reversed()] {
                let hits = GroupListSearch.messageHits(GroupListSearch.hits(in: stored, query: c.query), in: scene.listed)
                let rows = hits.map {
                    MessagesCase.Row(chat: scene.chatNames[$0.conversationID] ?? "?", message: $0.messageID.value, text: $0.text)
                }
                #expect(rows == c.expect, "\(c.name)")
            }
        }
    }

    @Test("Excerpts")
    func excerpts() {
        #expect(!fixture.excerpts.isEmpty)
        for c in fixture.excerpts {
            let excerpt = GroupListSearch.excerpt(of: c.text, query: c.query)
            #expect(excerpt == c.expect.excerpt, "\(c.name)")
            let snippet = GroupListSearch.Snippet(author: nil, text: excerpt, query: c.query)
            #expect(snippet.match.map { Self.utf16($0, in: excerpt) } == c.expect.range, "\(c.name)")
        }
    }

    @Test("Authors")
    func authors() throws {
        #expect(!fixture.authors.isEmpty)
        let you = String(localized: "You", comment: "Author of the viewer's own message in a Groups search result")
        for c in fixture.authors {
            let scene = try build(c.scene)
            let item = try #require(scene.messages.first { $0.message.id.value == c.message }, "\(c.name)")
            let conversation = try #require(scene.all[item.conversationID], "\(c.name)")
            let hit = ChatSearchMessageHit(
                conversationID: item.conversationID,
                messageID: item.message.id,
                senderID: item.message.senderID,
                date: item.message.date,
                text: try #require(ChatSearchMessages.searchableText(of: item.message))
            )
            let author = GroupListSearch.snippet(
                for: hit,
                in: conversation,
                query: "trailhead",
                selfUserID: scene.viewer,
                knownName: scene.knownName
            ).author
            switch c.expect.author {
            case "self": #expect(author == you, "\(c.name)")
            case "name": #expect(author == c.expect.name, "\(c.name)")
            case "none": #expect(author == nil, "\(c.name)")
            default: Issue.record("Unknown author kind \(c.expect.author) in \(c.name)")
            }
        }
    }
}
