//
//  GroupListSearch.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Observation
import FlipcashCore
import FlipcashStore

nonisolated private let logger = Logger(label: "flipcash.group-list-search")

/// What a Groups list query finds among the listed chats: the chats it names, and the messages it matches.
nonisolated enum GroupListSearch {

    /// A chat a query found, and what it matched: the chat's name, or else one of its people.
    struct ChatMatch: Identifiable, Equatable {
        /// The chat found.
        let conversation: Conversation
        /// What was searched for.
        let query: String
        /// The person whose name or handle matched, or nil when the chat's name did.
        let person: String?

        var id: ConversationID { conversation.id }
    }

    /// The chats of `listed` whose `name` or `people` match `query`, in the order given. A name
    /// match wins; otherwise the first matching person is the one the row shows.
    static func chats(
        _ listed: [Conversation],
        query: String,
        name: (Conversation) -> String,
        people: (Conversation) -> [String]
    ) -> [ChatMatch] {
        listed.compactMap { conversation in
            if ChatSearchQuery.matches(name(conversation), query) {
                return ChatMatch(conversation: conversation, query: query, person: nil)
            }
            guard let person = people(conversation).first(where: { ChatSearchQuery.matches($0, query) }) else {
                return nil
            }
            return ChatMatch(conversation: conversation, query: query, person: person)
        }
    }

    /// Where `query` first matches in `text`, the same way ``ChatSearchQuery/matches(_:_:)`` decides it does.
    static func match(of query: String, in text: String) -> Range<String.Index>? {
        text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive])
    }

    /// The hits that sit in one of the `listed` chats, in the order given.
    static func messageHits(_ hits: [ChatSearchMessageHit], in listed: [Conversation]) -> [ChatSearchMessageHit] {
        let ids = Set(listed.map(\.id))
        return hits.filter { ids.contains($0.conversationID) }
    }

    /// Every message in `messages` containing `query`, newest first.
    static func hits(in messages: [SearchableMessage], query: String) -> [ChatSearchMessageHit] {
        ChatSearchMessages.hits(in: messages, query: query).sorted { $0.date > $1.date }
    }

    /// The names and @handles of a chat's members and of its `senders`, the viewer left out.
    static func people(
        in conversation: Conversation,
        selfUserID: UserID?,
        senders: Set<UserID>,
        knownName: (UserID) -> String?
    ) -> [String] {
        let others = conversation.members.filter { $0.userID == nil || $0.userID != selfUserID }
        let memberNames = others.flatMap { [$0.displayName, $0.username?.handle].compactMap { $0 } }
        let senderNames = senders.subtracting([selfUserID].compactMap { $0 }).compactMap(knownName)
        return (memberNames + senderNames).filter { !$0.isEmpty }
    }

    /// The senders of `messages`, by chat.
    static func senders(in messages: [SearchableMessage]) -> [ConversationID: Set<UserID>] {
        var senders: [ConversationID: Set<UserID>] = [:]
        for item in messages {
            guard let senderID = item.message.senderID else { continue }
            senders[item.conversationID, default: []].insert(senderID)
        }
        return senders
    }

    /// A message hit's line on its row: its author, where the preview would name one, and the text around the match.
    struct Snippet: Equatable {
        /// Who wrote the message, or nil where the preview names no one.
        let author: String?
        /// The message text, trimmed to sit around the match.
        let text: String
        /// What was searched for.
        let query: String

        /// Where `query` first matches in `text`, for the row to set apart.
        var match: Range<String.Index>? { GroupListSearch.match(of: query, in: text) }
    }

    /// The line a row matched by `hit` shows, naming the author as the chat preview would.
    static func snippet(
        for hit: ChatSearchMessageHit,
        in conversation: Conversation,
        query: String,
        selfUserID: UserID?,
        knownName: (UserID) -> String?
    ) -> Snippet {
        let author: String?
        if let senderID = hit.senderID, senderID == selfUserID {
            author = String(localized: "You", comment: "Author of the viewer's own message in a Groups search result")
        } else if conversation.type == .group, let senderID = hit.senderID {
            author = [conversation.members.first { $0.userID == senderID }?.displayName, knownName(senderID)]
                .compactMap { $0 }
                .first { !$0.isEmpty }
        } else {
            author = nil
        }
        return Snippet(author: author, text: excerpt(of: hit.text, query: query), query: query)
    }

    /// How many characters of a hit's text show before the match, at most, once it is cut.
    static let excerptLead = 24

    /// `text` on one line, cut at a word shortly before `query`'s first match and marked with "…".
    static func excerpt(of text: String, query: String) -> String {
        let line = text.split(whereSeparator: \.isNewline).joined(separator: " ")
        guard let match = line.range(of: query, options: [.caseInsensitive, .diacriticInsensitive]),
              line.distance(from: line.startIndex, to: match.lowerBound) > excerptLead
        else { return line }
        var start = line.index(match.lowerBound, offsetBy: -excerptLead)
        // Forward to the next word, so the cut never splits one.
        if let space = line[start..<match.lowerBound].firstIndex(of: " ") {
            start = line.index(after: space)
        }
        return "…" + line[start...]
    }
}

/// The query and message hits of the Groups list's search, over messages read afresh each time it begins.
@MainActor
@Observable
final class GroupListSearchModel {

    /// The field's text.
    var query = "" {
        didSet {
            guard query != oldValue else { return }
            scheduleHits()
        }
    }

    /// The query to filter by, or nil when the field is blank and the full list shows.
    var normalizedQuery: String? { ChatSearchQuery.normalized(query) }

    /// The messages matching the current query, newest first, or the earlier query's hits that still match until its scan lands.
    var messageHits: [ChatSearchMessageHit] {
        guard let query = normalizedQuery else { return [] }
        return hitsQuery == query ? hits : hits.filter { ChatSearchQuery.matches($0.text, query) }
    }

    /// Whether the message hits are in for the current query, so "No Results" never shows early.
    var isSettled: Bool {
        hasLoaded && hitsQuery == normalizedQuery
    }

    /// The senders of each chat's stored messages, read with them.
    private(set) var senders: [ConversationID: Set<UserID>] = [:]

    private var hasLoaded = false

    private var hits: [ChatSearchMessageHit] = []
    /// The query `hits` were found for, so hits from an earlier query never pass for this one.
    private var hitsQuery: String?

    @ObservationIgnored private var messages: [SearchableMessage] = []
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var hitsTask: Task<Void, Never>?

    /// Reads the stored messages afresh unless a read is under way, keeping the earlier ones until it lands.
    func begin(loading load: @escaping @MainActor () async throws -> [SearchableMessage]) {
        guard loadTask == nil else { return }
        loadTask = Task { [weak self] in
            let messages: [SearchableMessage]?
            do {
                messages = try await load()
            } catch {
                logger.error("Failed to load messages for group list search", metadata: ["error": "\(error)"])
                ErrorReporting.captureError(error, reason: "Failed to load messages for group list search")
                messages = nil
            }
            guard !Task.isCancelled, let self else { return }
            self.loadTask = nil
            // A failed first read stays unsettled, so it never shows as "No Results"; the next search reads again.
            if let messages {
                self.messages = messages
                self.senders = GroupListSearch.senders(in: messages)
                self.hasLoaded = true
            }
            // Found here rather than in a task, so the read never shows as settled with no hits yet.
            self.hitsTask?.cancel()
            if let query = self.normalizedQuery {
                self.hits = GroupListSearch.hits(in: self.messages, query: query)
                self.hitsQuery = query
            }
        }
    }

    /// Ends the search: clears the field and drops the messages read for it.
    func end() {
        loadTask?.cancel()
        loadTask = nil
        hitsTask?.cancel()
        query = ""
        messages = []
        senders = [:]
        hasLoaded = false
        hits = []
        hitsQuery = nil
    }

    private func scheduleHits(debounce: Bool = true) {
        hitsTask?.cancel()
        guard let query = normalizedQuery else {
            hits = []
            hitsQuery = nil
            return
        }
        hitsTask = Task { [weak self] in
            if debounce {
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard !Task.isCancelled, let self else { return }
            self.hits = GroupListSearch.hits(in: self.messages, query: query)
            self.hitsQuery = query
        }
    }
}

/// Where the Groups list's top sits while a search hides the bar, so the field moves with the bar
/// rather than when the bar's inset lands one layout pass later.
@MainActor
@Observable
final class GroupListSearchChrome {

    /// Whether the bar is out of the way for a search.
    private(set) var hidesBar = false
    /// The top inset the list lays out from, nil until first measured.
    private(set) var topInset: CGFloat?
    /// Whether the title and New group button are faded out for a search.
    private(set) var hidesHeaderItems = false
    /// Whether the field is drawn in its slot row, scrolling with the list, rather than over the list:
    /// from the end of a close until the next search opens.
    private(set) var fieldIsOnSlot = true
    /// The live top inset last seen with the bar shown (false) and hidden (true).
    private var measured: [Bool: CGFloat] = [:]
    /// Counts moves, so a move's completion acts only while no later move or end has replaced it.
    private var latestMove = 0
    /// The token of the latest close, so only its completion puts the field back in its slot row.
    private var latestClose = 0

    /// Starts a move to or from the docked top, hiding the header items when opening and showing them
    /// when closing. Returns the move's token for its completion.
    func beginMove(opening: Bool) -> Int {
        latestMove += 1
        hidesHeaderItems = opening
        if !opening { latestClose = latestMove }
        return latestMove
    }

    /// Whether the move with `token` is still the latest, so its completion should act.
    func isLatestMove(_ token: Int) -> Bool {
        token == latestMove
    }

    /// Whether a search on the Groups tab stays open once the active tab's stack is `stack`. Scan and You
    /// draw over a still-selected Groups tab, so the list never disappears and only the stack says it was
    /// left.
    static func keepsSearch(activeTabStack stack: AppRouter.Stack?) -> Bool {
        stack == .tips
    }

    /// Drops every pending move step, so an open just started won't focus the field.
    func cancelPendingMoves() {
        latestMove += 1
    }

    /// Lifts the field out of its slot row so it can move to the dock. Called before a search opens,
    /// outside the move's animation, so the swap is a cut at the slot.
    func liftFieldOffSlot() {
        fieldIsOnSlot = false
    }

    /// Puts the field back in its slot row once the latest close has finished, unless a search has
    /// opened since. A close replaced by a later close leaves the field over the list for that one.
    func closeFinished(_ token: Int) {
        if token == latestClose, !hidesBar { fieldIsOnSlot = true }
    }

    /// Shows or hides the bar, moving the top in the same change when the inset there is known.
    func setHidesBar(_ hides: Bool) {
        hidesBar = hides
        if let inset = measured[hides] { topInset = inset }
    }

    /// Records the live top inset for the bar's current state and moves the top to it. A change to a
    /// known inset (a rotation, say) forgets the other state's, which is relearned on its next showing.
    func measure(_ inset: CGFloat) {
        if let known = measured[hidesBar], known != inset {
            measured[!hidesBar] = nil
        }
        measured[hidesBar] = inset
        topInset = inset
    }
}
