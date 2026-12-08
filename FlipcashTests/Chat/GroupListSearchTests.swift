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

    /// What the screen does: match chats on their name and their people.
    private func chatMatches(_ listed: [Conversation], _ query: String) -> [GroupListSearch.ChatMatch] {
        let senders = GroupListSearch.senders(in: messages)
        return GroupListSearch.chats(
            listed,
            query: query,
            name: { $0.title ?? "" },
            people: { conversation in
                GroupListSearch.people(
                    in: conversation,
                    selfUserID: me,
                    senders: senders[conversation.id] ?? [],
                    knownName: knownName
                )
            }
        )
    }

    private func chats(_ listed: [Conversation], _ query: String) -> [ConversationID] {
        chatMatches(listed, query).map(\.id)
    }

    /// What the screen does: the matching messages in listed chats.
    private func messageIDs(_ listed: [Conversation], _ query: String, in stored: [SearchableMessage]? = nil) -> [MessageID] {
        let hits = GroupListSearch.hits(in: stored ?? messages, query: query)
        return GroupListSearch.messageHits(hits, in: listed).map(\.messageID)
    }

    // MARK: - Chats

    @Test("A query matching a chat's name finds that chat")
    func matchesGroupName() {
        #expect(chats([hiking, bookClub], "book") == [bookClubID])
    }

    @Test("A query matching a member's name or handle finds the chat")
    func matchesMember() {
        #expect(chats([hiking, bookClub], "ALICE") == [hikingID])
        #expect(chats([hiking, bookClub], "alicew") == [hikingID])
    }

    @Test("A sender outside the roster subset is found by the name the directory gives them")
    func matchesSenderOutsideRoster() {
        #expect(chats([hiking, bookClub], "carol") == [bookClubID])
    }

    @Test("The viewer's own name matches nothing, or every group would")
    func viewerNameMatchesNothing() {
        #expect(chats([hiking, bookClub], "Brandon").isEmpty)
    }

    @Test("A chat found by its name names no person, so its title shows the match")
    func nameMatchNamesNoPerson() {
        #expect(chatMatches([hiking, bookClub], "book").map(\.person) == [nil])
    }

    @Test("A chat found by a person names the name, handle or sender that matched")
    func personMatchNamesThePerson() {
        #expect(chatMatches([hiking], "ali").map(\.person) == ["Alice"])
        #expect(chatMatches([hiking], "alicew").map(\.person) == ["@alicew"])
        #expect(chatMatches([bookClub], "carol").map(\.person) == ["Carol"])
    }

    @Test("A query matching both a chat's name and a person shows the name match")
    func nameMatchWins() {
        let crew = group(hikingID, title: "Alice's Crew", members: [
            ConversationMember(userID: me, displayName: "Brandon"),
            ConversationMember(userID: alice, displayName: "Alice"),
        ], activity: 30)
        #expect(chatMatches([crew], "alice").map(\.person) == [nil])
    }

    @Test("The match range finds the query in a name whatever its case and accents")
    func matchRangeIgnoresCaseAndAccents() {
        let name = "Café Crew"
        #expect(GroupListSearch.match(of: "cafe", in: name).map { String(name[$0]) } == "Café")
    }

    @Test("Chats keep the list's order")
    func keepsListOrder() {
        #expect(chats([bookClub, hiking], "c") == [bookClubID, hikingID])
    }

    // MARK: - Messages

    @Test("Every matching message is found, one each, newest first, and a message alone does not make a chat match")
    func matchesEveryMessage() {
        #expect(messageIDs([hiking, bookClub], "trailhead") == [MessageID(value: 6), MessageID(value: 4)])
        #expect(chats([hiking, bookClub], "trailhead").isEmpty)
    }

    @Test("Messages come newest first whatever order they are read in")
    func messagesNewestFirst() {
        #expect(messageIDs([hiking, bookClub], "trailhead", in: messages.reversed()) == [MessageID(value: 6), MessageID(value: 4)])
    }

    @Test("A query matching nothing finds nothing")
    func noMatch() {
        #expect(chats([hiking, bookClub], "zzzq").isEmpty)
        #expect(messageIDs([hiking, bookClub], "zzzq").isEmpty)
    }

    @Test("Archived chats are not searched, by name or by message")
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

        #expect(messageIDs(listed, "photos").isEmpty)
        #expect(chats(listed, "Old Trip").isEmpty)
        #expect(chats(listed, "bob") == [bookClubID])
    }

    // MARK: - Snippet

    @Test("A message line names its group sender, or You for the viewer")
    func snippetAuthor() throws {
        let mine = try #require(GroupListSearch.hits(in: messages, query: "snacks").first)
        #expect(GroupListSearch.snippet(for: mine, in: hiking, query: "snacks", selfUserID: me, knownName: knownName).author == "You")

        let carols = try #require(GroupListSearch.hits(in: messages, query: "dune").first)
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
        #expect(model.messageHits.contains { $0.conversationID == hikingID })

        // Typing on: a message that still matches stays put instead of blinking out.
        model.query = "trailhead"
        #expect(!model.isSettled)
        #expect(Set(model.messageHits.map(\.conversationID)) == [hikingID, archivedID])

        model.query = "dune"
        #expect(model.messageHits.isEmpty)
        #expect(!model.isSettled)
        try await waitUntil { model.isSettled }
        #expect(Set(model.messageHits.map(\.conversationID)) == [bookClubID])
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
        try await waitUntil { !model.messageHits.isEmpty }
        #expect(model.messageHits.map(\.messageID) == [MessageID(value: 900)])
    }

    @Test("A failed read keeps the earlier messages")
    func failedRereadKeepsMessages() async throws {
        let model = GroupListSearchModel()
        let stored = messages
        model.begin(loading: { stored })
        model.query = "dune"
        try await waitUntil { model.isSettled }
        #expect(Set(model.messageHits.map(\.conversationID)) == [bookClubID])

        model.begin(loading: { throw CancellationError() })
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.isSettled)
        #expect(Set(model.messageHits.map(\.conversationID)) == [bookClubID])
    }

    @Test("A failed first read never settles, so the search shows no false No Results, and the next read does")
    func failedFirstReadStaysUnsettled() async throws {
        let model = GroupListSearchModel()
        model.begin(loading: { throw CancellationError() })
        model.query = "dune"
        try await Task.sleep(for: .milliseconds(300))
        #expect(!model.isSettled)

        let stored = messages
        model.begin(loading: { stored })
        try await waitUntil { model.isSettled }
        #expect(Set(model.messageHits.map(\.conversationID)) == [bookClubID])
    }

    private func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<100 where !condition() {
            try await Task.sleep(for: .milliseconds(20))
        }
        #expect(condition())
    }
}

@MainActor
@Suite("Groups list search chrome")
struct GroupListSearchChromeTests {

    @Test("Before any measurement the top is unknown, so the list keeps its own safe area")
    func unmeasured() {
        let chrome = GroupListSearchChrome()
        #expect(chrome.topInset == nil)
        #expect(chrome.hidesBar == false)
    }

    @Test("The first search moves the top only once the hidden bar's inset is measured")
    func firstSearchWaitsForMeasurement() {
        let chrome = GroupListSearchChrome()
        chrome.measure(118)

        chrome.setHidesBar(true)
        #expect(chrome.hidesBar)
        #expect(chrome.topInset == 118)

        chrome.measure(62)
        #expect(chrome.topInset == 62)
    }

    @Test("Once both insets are known, hiding and showing the bar move the top in the same change")
    func learnedInsetsMoveWithTheBar() {
        let chrome = GroupListSearchChrome()
        chrome.measure(118)
        chrome.setHidesBar(true)
        chrome.measure(62)

        chrome.setHidesBar(false)
        #expect(chrome.topInset == 118)

        chrome.setHidesBar(true)
        #expect(chrome.topInset == 62)
    }

    @Test("A changed inset forgets the other state's, so the next search relearns it rather than jumping to a stale top")
    func changedInsetForgetsTheOtherState() {
        let chrome = GroupListSearchChrome()
        chrome.measure(118)
        chrome.setHidesBar(true)
        chrome.measure(62)
        chrome.setHidesBar(false)

        // Rotation, say: the shown bar's inset changes.
        chrome.measure(80)
        chrome.setHidesBar(true)
        #expect(chrome.topInset == 80)

        chrome.measure(40)
        chrome.setHidesBar(false)
        #expect(chrome.topInset == 80)
    }

    @Test("Opening hides the header items, and a close brings them back as it starts")
    func headerItemsReturnWithTheClose() {
        let chrome = GroupListSearchChrome()
        _ = chrome.beginMove(opening: true)
        #expect(chrome.hidesHeaderItems)

        let close = chrome.beginMove(opening: false)
        #expect(chrome.hidesHeaderItems == false)
        #expect(chrome.isLatestMove(close))
    }

    @Test("Ending a search while the open is still moving drops the open's focus on landing")
    func endDuringOpenDropsTheFocus() {
        let chrome = GroupListSearchChrome()
        let open = chrome.beginMove(opening: true)

        // A row tapped mid-open drops the open's pending focus; leaving the screen then ends the search.
        chrome.cancelPendingMoves()
        let close = chrome.beginMove(opening: false)

        #expect(chrome.isLatestMove(open) == false)
        #expect(chrome.isLatestMove(close))
        #expect(chrome.hidesHeaderItems == false)
    }

    @Test("A close replaced by a new open leaves the header items hidden and drops the close's landing")
    func staleCloseKeepsHeaderItemsHidden() {
        let chrome = GroupListSearchChrome()
        _ = chrome.beginMove(opening: true)
        let close = chrome.beginMove(opening: false)
        let reopen = chrome.beginMove(opening: true)

        #expect(chrome.isLatestMove(close) == false)
        #expect(chrome.hidesHeaderItems)
        #expect(chrome.isLatestMove(reopen))
    }
}

@Suite("Groups list header layout")
struct GroupListHeaderLayoutTests {

    @Test("The card and field rise with the rows until the card is out of sight, then the field pins")
    func liftFollowsTheScrollUpToTheCard() {
        #expect(GroupListHeaderLayout.lift(scrolled: 0, cardHeight: 96) == 0)
        #expect(GroupListHeaderLayout.lift(scrolled: 40, cardHeight: 96) == 40)
        #expect(GroupListHeaderLayout.lift(scrolled: 96, cardHeight: 96) == 96)
        #expect(GroupListHeaderLayout.lift(scrolled: 500, cardHeight: 96) == 96)
    }

    @Test("A pull past the top leaves the card and field where they rest")
    func pullPastTheTopDoesNotLower() {
        #expect(GroupListHeaderLayout.lift(scrolled: -60, cardHeight: 96) == 0)
    }

    @Test("With no card, or a collapsed one, the field is pinned from the start")
    func noCardPinsTheField() {
        #expect(GroupListHeaderLayout.lift(scrolled: 200, cardHeight: 0) == 0)
    }

    @Test("The card shows whole at rest and collapses fully, height and opacity, while a search is open")
    func cardCollapsesForASearch() {
        #expect(GroupListHeaderLayout.cardFraction(isSearching: false) == 1)
        #expect(GroupListHeaderLayout.cardFraction(isSearching: true) == 0)
    }
}
