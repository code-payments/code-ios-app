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

/// What a Groups list query finds among the listed and archived chats: the chats it names, and the messages it matches.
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

    /// Whether there is any chat to search, listed or archived.
    static func offersSearch<ID>(in projection: ChatListProjection<ID>) -> Bool {
        !projection.searchable.isEmpty
    }

    /// The chats of `searchable` whose `name` or `people` match `query`, in the order given. A name
    /// match wins; otherwise the first matching person is the one the row shows.
    static func chats(
        _ searchable: [Conversation],
        query: String,
        name: (Conversation) -> String,
        people: (Conversation) -> [String]
    ) -> [ChatMatch] {
        searchable.compactMap { conversation in
            if matches(name(conversation), query) {
                return ChatMatch(conversation: conversation, query: query, person: nil)
            }
            guard let person = people(conversation).first(where: { matches($0, query) }) else {
                return nil
            }
            return ChatMatch(conversation: conversation, query: query, person: person)
        }
    }

    /// The query to search for, or nil when there is nothing to search for. Only the ends are
    /// trimmed, of Unicode white space other than U+0085, the set Android's `trim()` shares.
    static func normalized(_ raw: String) -> String? {
        let scalars = raw.unicodeScalars
        guard let first = scalars.firstIndex(where: { !isTrimmed($0) }),
              let last = scalars.lastIndex(where: { !isTrimmed($0) })
        else { return nil }
        return String(scalars[first...last])
    }

    private static func isTrimmed(_ scalar: Unicode.Scalar) -> Bool {
        scalar.properties.isWhitespace && scalar != "\u{85}"
    }

    /// Whether `query` matches anywhere in `text`, as ``match(of:in:)`` decides.
    static func matches(_ text: String?, _ query: String) -> Bool {
        guard let text else { return false }
        return match(of: query, in: text) != nil
    }

    /// Where `query` first matches in `text`, ignoring case and accents, on whole characters.
    ///
    /// The rule the shared `group_list_search` vectors pin: each character is decomposed, its
    /// nonspacing marks dropped and the rest lowercased scalar by scalar. Nothing else folds, so
    /// ß is not ss, ﬁ is not fi and ς is not σ. A match starts and ends on a character boundary,
    /// so it never splits an emoji sequence, a letter from its accent, or a Hangul syllable.
    static func match(of query: String, in text: String) -> Range<String.Index>? {
        var needle: [Unicode.Scalar] = []
        for character in query { fold(character, into: &needle) }
        guard !needle.isEmpty else { return nil }

        // The folded text, and the span each character that folds to something holds in it.
        var folded: [Unicode.Scalar] = []
        folded.reserveCapacity(text.utf8.count)
        var pieces: [(start: Int, end: Int, range: Range<String.Index>)] = []
        var index = text.startIndex
        while index < text.endIndex {
            let next = text.index(after: index)
            let start = folded.count
            fold(text[index], into: &folded)
            if folded.count > start {
                pieces.append((start, folded.count, index..<next))
            }
            index = next
        }

        for (first, piece) in pieces.enumerated() where piece.start + needle.count <= folded.count {
            let end = piece.start + needle.count
            guard folded[piece.start..<end].elementsEqual(needle) else { continue }
            var last = first
            while pieces[last].end < end { last += 1 }
            if pieces[last].end == end {
                return piece.range.lowerBound..<pieces[last].range.upperBound
            }
        }
        return nil
    }

    /// Appends `character` folded for matching: decomposed, nonspacing marks dropped, lowercased.
    private static func fold(_ character: Character, into folded: inout [Unicode.Scalar]) {
        let scalars = character.unicodeScalars
        if scalars.count == 1, let scalar = scalars.first, scalar.isASCII {
            folded.append(("A"..."Z").contains(scalar) ? Unicode.Scalar(scalar.value + 32)! : scalar)
            return
        }
        for scalar in String(character).decomposedStringWithCanonicalMapping.unicodeScalars
        where scalar.properties.generalCategory != .nonspacingMark {
            folded.append(contentsOf: scalar.properties.lowercaseMapping.unicodeScalars)
        }
    }

    /// The hits that sit in one of the `searchable` chats, in the order given.
    static func messageHits(_ hits: [ChatSearchMessageHit], in searchable: [Conversation]) -> [ChatSearchMessageHit] {
        let ids = Set(searchable.map(\.id))
        return hits.filter { ids.contains($0.conversationID) }
    }

    /// Every message in `messages` whose searchable text matches `query`, newest first; of two sent
    /// at the same instant, the higher message id first.
    static func hits(in messages: [SearchableMessage], query: String) -> [ChatSearchMessageHit] {
        hits(in: messages, query: query, check: {})
    }

    /// ``hits(in:query:)`` off the main actor, throwing `CancellationError` once the calling task is cancelled.
    @concurrent
    static func scanHits(in messages: [SearchableMessage], query: String) async throws -> [ChatSearchMessageHit] {
        try hits(in: messages, query: query, check: Task.checkCancellation)
    }

    /// What a read of stored messages gives the search: each chat's senders, and the hits for a query.
    struct Index: Sendable {
        /// As ``senders(in:)`` gives them.
        let senders: [ConversationID: [UserID]]
        /// As ``hits(in:query:)`` gives them, or none without a query.
        let hits: [ChatSearchMessageHit]
    }

    /// The senders of `messages` and the hits for `query` in them, worked out off the main actor;
    /// throws `CancellationError` once the calling task is cancelled.
    @concurrent
    static func index(_ messages: [SearchableMessage], query: String?) async throws -> Index {
        let senders = try Self.senders(in: messages, check: Task.checkCancellation)
        let hits = try query.map { try Self.hits(in: messages, query: $0, check: Task.checkCancellation) } ?? []
        return Index(senders: senders, hits: hits)
    }

    /// How many messages a scan passes between cancellation checks.
    private static let checkStride = 256

    private static func hits(
        in messages: [SearchableMessage],
        query: String,
        check: () throws -> Void
    ) rethrows -> [ChatSearchMessageHit] {
        var hits: [ChatSearchMessageHit] = []
        for (offset, item) in messages.enumerated() {
            if offset % checkStride == 0 { try check() }
            guard let text = ChatSearchMessages.searchableText(of: item.message), matches(text, query) else {
                continue
            }
            hits.append(ChatSearchMessageHit(
                conversationID: item.conversationID,
                messageID: item.message.id,
                senderID: item.message.senderID,
                date: item.message.date,
                text: text
            ))
        }
        return hits.sorted { ($0.date, $0.messageID.value) > ($1.date, $1.messageID.value) }
    }

    /// The names and @handles of a chat's members, in roster order, then the known names of its
    /// `senders`, in the order given; the viewer left out.
    static func people(
        in conversation: Conversation,
        selfUserID: UserID?,
        senders: [UserID],
        knownName: (UserID) -> String?
    ) -> [String] {
        let others = conversation.members.filter { $0.userID == nil || $0.userID != selfUserID }
        let memberNames = others.flatMap { [$0.displayName, $0.username?.handle].compactMap { $0 } }
        let senderNames = senders.filter { $0 != selfUserID }.compactMap(knownName)
        return (memberNames + senderNames).filter { !$0.isEmpty }
    }

    /// The senders of `messages`, by chat, each chat's ordered by their latest message, newest
    /// first; of two latest messages sent at the same instant, the higher message id first.
    static func senders(in messages: [SearchableMessage]) -> [ConversationID: [UserID]] {
        senders(in: messages, check: {})
    }

    private static func senders(
        in messages: [SearchableMessage],
        check: () throws -> Void
    ) rethrows -> [ConversationID: [UserID]] {
        let newestFirst = messages.sorted {
            ($0.message.date, $0.message.id.value) > ($1.message.date, $1.message.id.value)
        }
        try check()
        var senders: [ConversationID: [UserID]] = [:]
        for (offset, item) in newestFirst.enumerated() {
            if offset % checkStride == 0 { try check() }
            guard let senderID = item.message.senderID,
                  senders[item.conversationID]?.contains(senderID) != true
            else { continue }
            senders[item.conversationID, default: []].append(senderID)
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
        guard let match = GroupListSearch.match(of: query, in: line),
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
    var normalizedQuery: String? { GroupListSearch.normalized(query) }

    /// The messages matching the current query, newest first, or the earlier query's hits that still match until its scan lands.
    var messageHits: [ChatSearchMessageHit] {
        guard let query = normalizedQuery else { return [] }
        return hitsQuery == query ? hits : hits.filter { GroupListSearch.matches($0.text, query) }
    }

    /// Whether the message hits are in for the current query, so "No Results" never shows early.
    var isSettled: Bool {
        hasLoaded && hitsQuery == normalizedQuery
    }

    /// The senders of each chat's stored messages, read with them.
    private(set) var senders: [ConversationID: [UserID]] = [:]

    private var hasLoaded = false

    private var hits: [ChatSearchMessageHit] = []
    /// The query `hits` were found for, so hits from an earlier query never pass for this one.
    private var hitsQuery: String?

    @ObservationIgnored private var messages: [SearchableMessage] = []
    @ObservationIgnored private var loadTask: Task<Void, Never>?
    @ObservationIgnored private var hitsTask: Task<Void, Never>?
    /// Counts searches, so a scan that lands after its search ended publishes nothing.
    @ObservationIgnored private var session = 0

    /// Reads the stored messages afresh unless a read is under way, keeping the earlier ones until it lands.
    func begin(loading load: @escaping @MainActor () async throws -> [SearchableMessage]) {
        guard loadTask == nil else { return }
        let session = session
        loadTask = Task { [weak self] in
            let messages: [SearchableMessage]
            do {
                messages = try await load()
            } catch {
                logger.error("Failed to load messages for group list search", metadata: ["error": "\(error)"])
                ErrorReporting.captureError(error, reason: "Failed to load messages for group list search")
                // A failed first read stays unsettled, so it never shows as "No Results"; the next search reads again.
                if let self, self.session == session { self.loadTask = nil }
                return
            }
            guard let query = self.map({ $0.normalizedQuery }) else { return }
            guard let index = try? await GroupListSearch.index(messages, query: query),
                  !Task.isCancelled, let self, self.session == session
            else { return }
            self.loadTask = nil
            self.hitsTask?.cancel()
            self.messages = messages
            self.senders = index.senders
            self.hasLoaded = true
            // Published with the messages, so the read never shows as settled with no hits yet.
            self.hits = index.hits
            self.hitsQuery = query
            if query != self.normalizedQuery { self.scheduleHits(debounce: false) }
        }
    }

    /// Ends the search: clears the field and drops the messages read for it.
    func end() {
        session += 1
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
            guard !Task.isCancelled, let messages = self?.messages, let session = self?.session else { return }
            guard let hits = try? await GroupListSearch.scanHits(in: messages, query: query),
                  !Task.isCancelled, let self, self.session == session, self.normalizedQuery == query
            else { return }
            self.hits = hits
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
