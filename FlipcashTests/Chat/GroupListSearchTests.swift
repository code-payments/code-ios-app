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

    /// The projection the screen reads, with `archivedIDs` archived and `hiddenIDs` hidden.
    private func projection(
        _ conversations: [Conversation],
        archiving archivedIDs: Set<ConversationID>,
        hiding hiddenIDs: Set<ConversationID> = []
    ) -> ChatListProjection<ConversationID> {
        ChatListProjection.project(conversations.map { conversation in
            ChatListEntry(
                id: conversation.id,
                type: conversation.type,
                lastActivity: conversation.lastActivity,
                isArchived: archivedIDs.contains(conversation.id),
                isMuted: false,
                isHidden: hiddenIDs.contains(conversation.id),
                unread: .count(0)
            )
        })
    }

    /// What the screen searches: the projection's searchable chats, in its order.
    private func searchable(_ projection: ChatListProjection<ConversationID>, from conversations: [Conversation]) -> [Conversation] {
        projection.searchable.compactMap { id in conversations.first { $0.id == id } }
    }

    @Test("Archived chats are searched with the listed ones, newest first across both")
    func archivedSearchedInRecencyOrder() {
        let conversations = [hiking, bookClub, archived]
        let projection = projection(conversations, archiving: [hikingID, archivedID])

        #expect(projection.main == [bookClubID])
        #expect(projection.searchable == [hikingID, bookClubID, archivedID])
    }

    @Test("An archived chat is found by its name")
    func archivedFoundByName() {
        let conversations = [hiking, bookClub, archived]
        let pool = searchable(projection(conversations, archiving: [archivedID]), from: conversations)

        #expect(chats(pool, "Old Trip") == [archivedID])
        #expect(chatMatches(pool, "Old Trip").map(\.person) == [nil])
    }

    @Test("An archived chat is found by a member, after a newer listed chat with the same member")
    func archivedFoundByMember() {
        let conversations = [hiking, bookClub, archived]
        let pool = searchable(projection(conversations, archiving: [archivedID]), from: conversations)

        #expect(chats(pool, "bob") == [bookClubID, archivedID])
        #expect(chatMatches(pool, "bob").map(\.person) == ["Bob", "Bob"])
    }

    @Test("A message in an archived chat is found, newest first among the listed chats' messages")
    func archivedMessageFound() {
        let conversations = [hiking, bookClub, archived]
        let pool = searchable(projection(conversations, archiving: [archivedID]), from: conversations)

        #expect(messageIDs(pool, "photos") == [MessageID(value: 3)])
        #expect(messageIDs(pool, "trailhead") == [MessageID(value: 6), MessageID(value: 4), MessageID(value: 3)])
    }

    @Test("With every chat archived the list still offers search; with no chat, or only hidden ones, it does not")
    func archivedOnlyOffersSearch() {
        let conversations = [hiking, bookClub, archived]
        let allArchived = projection(conversations, archiving: [hikingID, bookClubID, archivedID])
        #expect(allArchived.main.isEmpty)
        #expect(GroupListSearch.offersSearch(in: allArchived))
        #expect(chats(searchable(allArchived, from: conversations), "hiking") == [hikingID])

        #expect(!GroupListSearch.offersSearch(in: projection([], archiving: [])))
        #expect(!GroupListSearch.offersSearch(in: projection([archived], archiving: [archivedID], hiding: [archivedID])))
    }

    @Test("A hidden chat is not searched, archived or not")
    func hiddenNotSearched() {
        let conversations = [hiking, bookClub, archived]
        let pool = searchable(projection(conversations, archiving: [archivedID], hiding: [archivedID, bookClubID]), from: conversations)

        #expect(pool.map(\.id) == [hikingID])
        #expect(messageIDs(pool, "photos").isEmpty)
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

    @Test("A failed first read still finds chats by name and stored member, but not by a sender only the messages name")
    func failedFirstReadKeepsMemberMatches() async throws {
        let model = GroupListSearchModel()
        model.begin(loading: { throw CancellationError() })
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.senders.isEmpty)

        func found(_ query: String) -> [GroupListSearch.ChatMatch] {
            GroupListSearch.chats([hiking, bookClub], query: query, name: { $0.title ?? "" }) { conversation in
                GroupListSearch.people(
                    in: conversation,
                    selfUserID: me,
                    senders: model.senders[conversation.id] ?? [],
                    knownName: knownName
                )
            }
        }
        #expect(found("alice").map(\.person) == ["Alice"])
        #expect(found("@ali").map(\.person) == ["@alicew"])
        #expect(found("book").map(\.id) == [bookClubID])
        #expect(found("carol").isEmpty)
        model.query = "alice"
        #expect(model.messageHits.isEmpty)
        #expect(!model.isSettled)
    }

    // MARK: - Off-main scans

    @Test("The off-main scans find what the scans on the caller find")
    func offMainScansMatch() async throws {
        let stored = messages + messages.reversed()
        #expect(try await GroupListSearch.scanHits(in: stored, query: "trail")
            == GroupListSearch.hits(in: stored, query: "trail"))

        let index = try await GroupListSearch.index(stored, query: "dune")
        #expect(index.senders == GroupListSearch.senders(in: stored))
        #expect(index.hits == GroupListSearch.hits(in: stored, query: "dune"))
        #expect(try await GroupListSearch.index(stored, query: nil).hits.isEmpty)
    }

    @Test("A cancelled scan stops with CancellationError instead of finishing")
    func cancelledScansStop() async {
        let stored = Array(repeating: messages, count: 500).flatMap { $0 }
        let hits = Task { try await GroupListSearch.scanHits(in: stored, query: "trail") }
        let index = Task { try await GroupListSearch.index(stored, query: "trail") }
        hits.cancel()
        index.cancel()
        await #expect(throws: CancellationError.self) { try await hits.value }
        await #expect(throws: CancellationError.self) { try await index.value }
    }

    @Test("A hit scan under way when the search ends publishes nothing")
    func scanAfterEndIsDropped() async throws {
        let model = GroupListSearchModel()
        let stored = Array(repeating: messages, count: 2_000).flatMap { $0 }
        model.begin(loading: { stored })
        model.query = "trail"
        try await waitUntil { model.isSettled }

        model.query = "dune"
        try await Task.sleep(for: .milliseconds(160))
        model.end()
        try await Task.sleep(for: .milliseconds(300))
        #expect(model.messageHits.isEmpty)
        #expect(!model.isSettled)
    }

    @Test("A query typed while the read is under way settles on that query, not the one the read began with")
    func queryTypedDuringReadSettlesOnLatest() async throws {
        let model = GroupListSearchModel()
        let stored = messages
        let gate = AsyncStream<Void>.makeStream()
        model.query = "trail"
        model.begin(loading: {
            for await _ in gate.stream { break }
            return stored
        })
        model.query = "dune"
        gate.continuation.yield()
        try await waitUntil { model.isSettled }
        #expect(model.normalizedQuery == "dune")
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

    @Test("The field rests in its slot row, leaves it for a search, and returns once the close finishes")
    func fieldReturnsToSlotAfterClose() {
        let chrome = GroupListSearchChrome()
        #expect(chrome.fieldIsOnSlot)

        _ = chrome.beginMove(opening: true)
        chrome.liftFieldOffSlot()
        chrome.setHidesBar(true)
        #expect(chrome.fieldIsOnSlot == false)

        let close = chrome.beginMove(opening: false)
        chrome.setHidesBar(false)
        #expect(chrome.fieldIsOnSlot == false)
        chrome.closeFinished(close)
        #expect(chrome.fieldIsOnSlot)
    }

    @Test("A close that finishes after a new search opened leaves the field off its slot")
    func reopenedSearchKeepsFieldOffSlot() {
        let chrome = GroupListSearchChrome()
        _ = chrome.beginMove(opening: true)
        chrome.liftFieldOffSlot()
        chrome.setHidesBar(true)
        let close = chrome.beginMove(opening: false)
        chrome.setHidesBar(false)

        _ = chrome.beginMove(opening: true)
        chrome.liftFieldOffSlot()
        chrome.setHidesBar(true)
        chrome.closeFinished(close)

        #expect(chrome.fieldIsOnSlot == false)
    }

    @Test("Only the latest close puts the field back, not one a later close replaced")
    func replacedCloseLeavesFieldOffSlot() {
        let chrome = GroupListSearchChrome()
        _ = chrome.beginMove(opening: true)
        chrome.liftFieldOffSlot()
        chrome.setHidesBar(true)
        let first = chrome.beginMove(opening: false)
        chrome.setHidesBar(false)
        _ = chrome.beginMove(opening: true)
        chrome.liftFieldOffSlot()
        chrome.setHidesBar(true)
        let second = chrome.beginMove(opening: false)
        chrome.setHidesBar(false)

        chrome.closeFinished(first)
        #expect(chrome.fieldIsOnSlot == false)
        chrome.closeFinished(second)
        #expect(chrome.fieldIsOnSlot)
    }

    @Test(
        "Leaving Groups for Scan or You ends the search, so coming back finds the plain list",
        arguments: [nil, .you] as [AppRouter.Stack?]
    )
    func offBarTabEndsSearch(offBar: AppRouter.Stack?) {
        let chrome = GroupListSearchChrome()
        let model = GroupListSearchModel()
        _ = chrome.beginMove(opening: true)
        chrome.liftFieldOffSlot()
        chrome.setHidesBar(true)
        model.query = "trail"

        // Groups, then the off-bar tab drawn over it, then Groups again, as the tab view sets the stack.
        for stack in [offBar, .tips] {
            guard !GroupListSearchChrome.keepsSearch(activeTabStack: stack) else { continue }
            // The screen's endSearch.
            chrome.cancelPendingMoves()
            model.end()
            let close = chrome.beginMove(opening: false)
            chrome.setHidesBar(false)
            chrome.closeFinished(close)
        }

        #expect(chrome.hidesBar == false)
        #expect(chrome.hidesHeaderItems == false)
        #expect(chrome.fieldIsOnSlot)
        #expect(model.query.isEmpty)
    }

    @Test("Only the Groups tab's own stack keeps its search open")
    func onlyGroupsKeepsSearch() {
        #expect(GroupListSearchChrome.keepsSearch(activeTabStack: .tips))
        #expect(!GroupListSearchChrome.keepsSearch(activeTabStack: nil))
        #expect(!GroupListSearchChrome.keepsSearch(activeTabStack: .you))
        #expect(!GroupListSearchChrome.keepsSearch(activeTabStack: .balance))
    }
}

@Suite("Groups list header layout")
struct GroupListHeaderLayoutTests {

    // A card 96 pt tall and a field 52 pt tall, their margins included.
    private let card: CGFloat = 96
    private let field: CGFloat = 52

    @Test("At rest the field is the list's first row, above the card, and scrolls off the top with the rows")
    func fieldScrollsAwayWithTheRows() {
        #expect(GroupListHeaderLayout.fieldOffset(scrolled: 0, lift: 0, rise: 0) == 0)
        #expect(GroupListHeaderLayout.fieldOffset(scrolled: 30, lift: 0, rise: 0) == -30)
        #expect(GroupListHeaderLayout.fieldOffset(scrolled: 120, lift: 0, rise: 0) == -120)
        let capped = GroupListHeaderLayout.headerScroll(500, cardHeight: card, fieldHeight: field)
        #expect(GroupListHeaderLayout.fieldOffset(scrolled: capped, lift: 0, rise: 0) < -field)
    }

    @Test("A pull past the top carries the field down with the rows")
    func pullPastTheTopLowersTheField() {
        #expect(GroupListHeaderLayout.fieldOffset(scrolled: -60, lift: 0, rise: 0) == 60)
    }

    @Test("A search lifts the list by the card's height less the scroll, down to the field's height")
    func liftIsTheCardLessTheScroll() {
        #expect(GroupListHeaderLayout.lift(scrolled: 0, cardHeight: card, fieldHeight: field) == 96)
        #expect(GroupListHeaderLayout.lift(scrolled: 40, cardHeight: card, fieldHeight: field) == 56)
        #expect(GroupListHeaderLayout.lift(scrolled: 96, cardHeight: card, fieldHeight: field) == 0)
        #expect(GroupListHeaderLayout.lift(scrolled: 120, cardHeight: card, fieldHeight: field) == -24)
        #expect(GroupListHeaderLayout.lift(scrolled: 500, cardHeight: card, fieldHeight: field) == -field)
        #expect(GroupListHeaderLayout.lift(scrolled: -60, cardHeight: card, fieldHeight: field) == 96)
        #expect(GroupListHeaderLayout.lift(scrolled: 0, cardHeight: 0, fieldHeight: field) == 0)
        #expect(GroupListHeaderLayout.lift(scrolled: 20, cardHeight: 0, fieldHeight: field) == -20)
    }

    @Test(
        "An open search docks the field at the top and brings the rows under the card up to meet it",
        arguments: [0, 30, 52, 96, 120, 148] as [CGFloat]
    )
    func rowsMeetTheDockedField(scrolled: CGFloat) {
        // Past the field and the card the rows are already in place, and the lift only brings the field back.
        for cardHeight in [card, 0] where scrolled <= field + cardHeight {
            let lift = GroupListHeaderLayout.lift(scrolled: scrolled, cardHeight: cardHeight, fieldHeight: field)
            // On screen, from the dock: the lifted list starts `lift` above it, and the rows start under
            // the field's slot and the card.
            let rowsTop = -lift + field + cardHeight - scrolled
            #expect(rowsTop == field)
            #expect(GroupListHeaderLayout.fieldOffset(scrolled: scrolled, lift: lift, rise: 1) == lift)
        }
    }

    @Test("A search opened at the top keeps the field still while the card leaves and the rows rise")
    func fieldHoldsStillWhenOpenedAtTheTop() {
        let lift = GroupListHeaderLayout.lift(scrolled: 0, cardHeight: card, fieldHeight: field)
        for rise in stride(from: 0 as CGFloat, through: 1, by: 0.125) {
            let onScreen = -lift * rise + GroupListHeaderLayout.fieldOffset(scrolled: 0, lift: lift, rise: rise)
            #expect(abs(onScreen) < 0.001)
        }
    }

    @Test(
        "A field scrolled away during a search never draws above the dock as Cancel closes it",
        arguments: [(opened: 0, now: 149), (opened: 40, now: 149), (opened: 120, now: 149), (opened: 0, now: 120)] as [(CGFloat, CGFloat)]
    )
    func closingFieldStaysUnderTheDock(opened: CGFloat, now: CGFloat) {
        let lift = GroupListHeaderLayout.lift(scrolled: opened, cardHeight: card, fieldHeight: field)
        for rise in stride(from: 0 as CGFloat, through: 1, by: 0.125) {
            // In the field's frame, which the lift has raised `lift × rise` above the dock.
            let dock = lift * rise
            let fieldTop = GroupListHeaderLayout.fieldOffset(scrolled: now, lift: lift, rise: rise)
            let cutTop = -GroupListHeaderLayout.fieldClipExtent(lift: lift, rise: rise)
            let drawnTop = max(fieldTop, cutTop)
            #expect(drawnTop >= dock - 0.001)
        }
    }

    @Test("Once open the field stays docked while the results scroll under it")
    func openFieldIgnoresTheScroll() {
        #expect(GroupListHeaderLayout.fieldOffset(scrolled: 0, lift: 0, rise: 1) == 0)
        #expect(GroupListHeaderLayout.fieldOffset(scrolled: 96, lift: 0, rise: 1) == 0)
        #expect(GroupListHeaderLayout.fieldOffset(scrolled: 400, lift: 0, rise: 1) == 0)
        #expect(GroupListHeaderLayout.fieldOffset(scrolled: 0, lift: 96, rise: 1) == 96)
    }

    @Test("Scrolling a point past the card and the field stops redrawing the header")
    func headerScrollIsCappedPastTheField() {
        #expect(GroupListHeaderLayout.headerScroll(40, cardHeight: card, fieldHeight: field) == 40)
        #expect(GroupListHeaderLayout.headerScroll(120, cardHeight: card, fieldHeight: field) == 120)
        #expect(GroupListHeaderLayout.headerScroll(500, cardHeight: card, fieldHeight: field) == 149)
        #expect(GroupListHeaderLayout.headerScroll(-60, cardHeight: card, fieldHeight: field) == -60)
        #expect(GroupListHeaderLayout.headerScroll(500, cardHeight: 0, fieldHeight: field) == 53)
    }

    @Test("A list a fraction of a point past its top is still at the top")
    func listAtTop() {
        // Seen at launch: the card's row arrived while the list sat 0.034 pt down, before the
        // card was measured.
        #expect(GroupListHeaderLayout.isAtTop(GroupListHeaderLayout.headerScroll(0.034, cardHeight: 0, fieldHeight: field)))
        #expect(GroupListHeaderLayout.isAtTop(-40))
        #expect(!GroupListHeaderLayout.isAtTop(GroupListHeaderLayout.headerScroll(88, cardHeight: 0, fieldHeight: field)))
        #expect(!GroupListHeaderLayout.isAtTop(40))
    }

    @Test("VoiceOver skips the card, under the field, once both have scrolled out of sight")
    func cardOutOfSight() {
        #expect(!GroupListHeaderLayout.cardIsOutOfSight(scrolled: 96, cardHeight: card, fieldHeight: field))
        #expect(!GroupListHeaderLayout.cardIsOutOfSight(scrolled: 147, cardHeight: card, fieldHeight: field))
        #expect(GroupListHeaderLayout.cardIsOutOfSight(scrolled: 148, cardHeight: card, fieldHeight: field))
        #expect(!GroupListHeaderLayout.cardIsOutOfSight(scrolled: 500, cardHeight: 0, fieldHeight: field))
    }
}
