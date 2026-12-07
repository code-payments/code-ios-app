//
//  GroupListSearchTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
@testable import Flipcash
import FlipcashCore
import FlipcashStore

@MainActor
@Suite("Groups list search")
struct GroupListSearchTests {

    private let me = UUID()
    private let alice = UUID()
    private let bob = UUID()
    /// A sender outside the group's roster subset, named only by the known-author directory.
    private let carol = UUID()

    private let hikingID = ConversationID(data: Data(repeating: 1, count: 32))
    private let bookClubID = ConversationID(data: Data(repeating: 2, count: 32))
    private let archivedID = ConversationID(data: Data(repeating: 3, count: 32))

    private var hiking: Conversation {
        group(hikingID, title: "Hiking Crew", members: [
            ConversationMember(userID: me, displayName: "Brandon"),
            ConversationMember(userID: alice, displayName: "Alice", username: Username("alicew")),
        ], activity: 30)
    }

    private var bookClub: Conversation {
        group(bookClubID, title: "Book Club", members: [
            ConversationMember(userID: me, displayName: "Brandon"),
            ConversationMember(userID: bob, displayName: "Bob"),
        ], activity: 20)
    }

    private var archived: Conversation {
        group(archivedID, title: "Old Trip", members: [
            ConversationMember(userID: me, displayName: "Brandon"),
            ConversationMember(userID: bob, displayName: "Bob"),
        ], activity: 10)
    }

    private func group(_ id: ConversationID, title: String, members: [ConversationMember], activity: Double) -> Conversation {
        Conversation(
            id: id,
            members: members,
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: activity),
            type: .group,
            title: title
        )
    }

    private func text(_ id: UInt64, _ body: String, in conversationID: ConversationID, from senderID: UUID) -> SearchableMessage {
        SearchableMessage(
            conversationID: conversationID,
            message: ConversationMessage(
                id: MessageID(value: id),
                senderID: senderID,
                content: .text(body),
                date: Date(timeIntervalSince1970: Double(id)),
                unreadSeq: 0
            )
        )
    }

    /// Newest first, as the store reads them.
    private var messages: [SearchableMessage] {
        [
            text(6, "Trailhead parking is full, meet at the lodge", in: hikingID, from: alice),
            text(5, "Next pick is Dune", in: bookClubID, from: carol),
            text(4, "Bring snacks for the trailhead", in: hikingID, from: me),
            text(3, "The trailhead photos from last year", in: archivedID, from: bob),
        ]
    }

    private func knownName(_ id: UserID) -> String? {
        id == carol ? "Carol" : nil
    }

    /// What the screen does: match on the chat's name and its people.
    private func search(_ listed: [Conversation], _ query: String) -> [GroupListSearch.Match] {
        let senders = GroupListSearch.senders(in: messages)
        return GroupListSearch.filter(
            listed,
            query: query,
            names: { conversation in
                [conversation.title ?? ""] + GroupListSearch.people(
                    in: conversation,
                    selfUserID: me,
                    senders: senders[conversation.id] ?? [],
                    knownName: knownName
                )
            },
            messageHits: GroupListSearch.newestHits(in: messages, query: query)
        )
    }

    // MARK: - Filtering

    @Test("A query matching a chat's name keeps that row, with no message line")
    func matchesGroupName() {
        let matches = search([hiking, bookClub], "book")
        #expect(matches.map(\.conversation.id) == [bookClubID])
        #expect(matches.first?.messageHit == nil)
    }

    @Test("A query matching a member's name or handle keeps the row")
    func matchesMember() {
        #expect(search([hiking, bookClub], "ALICE").map(\.conversation.id) == [hikingID])
        #expect(search([hiking, bookClub], "alicew").map(\.conversation.id) == [hikingID])
    }

    @Test("A sender outside the roster subset is found by the name the directory gives them")
    func matchesSenderOutsideRoster() {
        #expect(search([hiking, bookClub], "carol").map(\.conversation.id) == [bookClubID])
    }

    @Test("The viewer's own name matches nothing, or every group would")
    func viewerNameMatchesNothing() {
        #expect(search([hiking, bookClub], "Brandon").isEmpty)
    }

    @Test("A query matching only a message keeps the row with that chat's newest matching message")
    func matchesMessage() {
        let matches = search([hiking, bookClub], "trailhead")
        #expect(matches.map(\.conversation.id) == [hikingID])
        #expect(matches.first?.messageHit?.messageID == MessageID(value: 6))
    }

    @Test("A query matching nothing keeps no rows")
    func noMatch() {
        #expect(search([hiking, bookClub], "zzzq").isEmpty)
    }

    @Test("Archived chats are not searched, even when their messages match")
    func archivedExcluded() {
        let conversations = [hiking, bookClub, archived]
        let projection = ChatListProjection.project(conversations.map { conversation in
            ChatListEntry(
                id: conversation.id,
                type: conversation.type,
                lastActivity: conversation.lastActivity,
                isArchived: conversation.id == archivedID,
                isMuted: false,
                isHidden: false,
                unread: .count(0)
            )
        })
        let listed = projection.main.compactMap { id in conversations.first { $0.id == id } }

        #expect(search(listed, "photos").isEmpty)
        #expect(search(listed, "Old Trip").isEmpty)
        #expect(search(listed, "bob").map(\.conversation.id) == [bookClubID])
    }

    @Test("Rows keep the list's order")
    func keepsListOrder() {
        let matches = search([bookClub, hiking], "c")
        #expect(matches.map(\.conversation.id) == [bookClubID, hikingID])
    }

    // MARK: - Snippet

    @Test("A message line names its group sender, or You for the viewer")
    func snippetAuthor() throws {
        let hits = GroupListSearch.newestHits(in: messages, query: "snacks")
        let mine = try #require(hits[hikingID])
        #expect(GroupListSearch.snippet(for: mine, in: hiking, query: "snacks", selfUserID: me, knownName: knownName).author == "You")

        let carols = try #require(GroupListSearch.newestHits(in: messages, query: "dune")[bookClubID])
        #expect(GroupListSearch.snippet(for: carols, in: bookClub, query: "dune", selfUserID: me, knownName: knownName).author == "Carol")
    }

    @Test("A message line marks the matched words in the text it shows, whatever their case")
    func snippetMatch() {
        let snippet = GroupListSearch.Snippet(author: nil, text: "…bring Snacks for the trail", query: "snacks")
        let match = snippet.match.map { String(snippet.text[$0]) }
        #expect(match == "Snacks")
    }

    @Test("A long message is cut to start a word or so before the match, on one line")
    func excerpt() {
        let text = "We talked about a lot of things at dinner,\nand then someone mentioned the trailhead closure"
        let excerpt = GroupListSearch.excerpt(of: text, query: "TRAILHEAD")
        #expect(excerpt.hasPrefix("…"))
        #expect(!excerpt.contains("\n"))
        #expect(excerpt.contains("trailhead closure"))
        #expect(excerpt.count < text.count)
        #expect(GroupListSearch.excerpt(of: "the trailhead", query: "trailhead") == "the trailhead")
    }

    // MARK: - Model

    @Test("While a new query is scanned, earlier hits stand in only where they still match")
    func earlierHitsStandInWhileTyping() async throws {
        let model = GroupListSearchModel()
        let stored = messages
        model.begin(loading: { stored })
        model.query = "trail"
        try await waitUntil { model.isSettled }
        #expect(model.messageHits[hikingID] != nil)

        // Typing on: the row matched by a message stays put instead of blinking out.
        model.query = "trailhead"
        #expect(!model.isSettled)
        #expect(Set(model.messageHits.keys) == [hikingID, archivedID])

        model.query = "dune"
        #expect(model.messageHits.isEmpty)
        #expect(!model.isSettled)
        try await waitUntil { model.isSettled }
        #expect(Set(model.messageHits.keys) == [bookClubID])
    }

    @Test("Ending a search clears the query and the messages read for it")
    func endClears() async throws {
        let model = GroupListSearchModel()
        let stored = messages
        model.begin(loading: { stored })
        model.query = "trailhead"
        try await waitUntil { model.isSettled }

        model.end()
        #expect(model.query.isEmpty)
        #expect(model.senders.isEmpty)
        #expect(!model.isSettled)

        // The messages went with the search: the same query, typed again, finds nothing until a new read.
        model.query = "trailhead"
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.messageHits.isEmpty)
        #expect(!model.isSettled)
    }

    @Test("A read that lands after the search ended is dropped")
    func lateReadAfterEndIsDropped() async throws {
        let model = GroupListSearchModel()
        let stored = messages
        let gate = AsyncStream<Void>.makeStream()
        model.begin(loading: {
            for await _ in gate.stream { break }
            return stored
        })
        model.query = "trailhead"
        model.end()
        gate.continuation.yield()
        try await Task.sleep(for: .milliseconds(300))

        #expect(model.senders.isEmpty)
        #expect(model.messageHits.isEmpty)
        #expect(!model.isSettled)
    }

    @Test("Beginning again reads afresh, so a message sent since shows")
    func beginAgainRereads() async throws {
        let model = GroupListSearchModel()
        let stored = messages
        model.begin(loading: { stored })
        model.query = "lantern"
        try await waitUntil { model.isSettled }
        #expect(model.messageHits.isEmpty)

        let newer = stored + [text(900, "bring the lantern", in: bookClubID, from: bob)]
        model.begin(loading: { newer })
        try await waitUntil { model.messageHits[bookClubID] != nil }
        #expect(model.messageHits[bookClubID]?.messageID == MessageID(value: 900))
    }

    @Test("A failed read keeps the earlier messages")
    func failedRereadKeepsMessages() async throws {
        let model = GroupListSearchModel()
        let stored = messages
        model.begin(loading: { stored })
        model.query = "dune"
        try await waitUntil { model.isSettled }
        #expect(Set(model.messageHits.keys) == [bookClubID])

        model.begin(loading: { throw CancellationError() })
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.isSettled)
        #expect(Set(model.messageHits.keys) == [bookClubID])
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(condition())
    }
}
