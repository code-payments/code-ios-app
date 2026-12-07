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

/// Which listed rows a Groups list query keeps, and the message line a row shows when only a message matched.
nonisolated enum GroupListSearch {

    /// A listed row the query kept, with the message that matched when nothing else did.
    struct Match: Equatable {
        let conversation: Conversation
        let messageHit: ChatSearchMessageHit?
    }

    /// The rows of `listed` that `query` matches by name or by a message in `messageHits`, in the order given.
    static func filter(
        _ listed: [Conversation],
        query: String,
        names: (Conversation) -> [String],
        messageHits: [ConversationID: ChatSearchMessageHit]
    ) -> [Match] {
        listed.compactMap { conversation in
            if names(conversation).contains(where: { ChatSearchQuery.matches($0, query) }) {
                return Match(conversation: conversation, messageHit: nil)
            }
            return messageHits[conversation.id].map { Match(conversation: conversation, messageHit: $0) }
        }
    }

    /// Each chat's newest message containing `query`, from `messages` sorted newest first.
    static func newestHits(in messages: [SearchableMessage], query: String) -> [ConversationID: ChatSearchMessageHit] {
        var hits: [ConversationID: ChatSearchMessageHit] = [:]
        for hit in ChatSearchMessages.hits(in: messages, query: query) where hits[hit.conversationID] == nil {
            hits[hit.conversationID] = hit
        }
        return hits
    }

    /// The names and handles of a chat's members and of its `senders`, the viewer left out.
    static func people(
        in conversation: Conversation,
        selfUserID: UserID?,
        senders: Set<UserID>,
        knownName: (UserID) -> String?
    ) -> [String] {
        let others = conversation.members.filter { $0.userID == nil || $0.userID != selfUserID }
        let memberNames = others.flatMap { [$0.displayName, $0.username?.value].compactMap { $0 } }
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
        let author: String?
        let text: String
        let query: String

        /// Where `query` first matches in `text`, for the row to set apart.
        var match: Range<String.Index>? {
            text.range(of: query, options: [.caseInsensitive, .diacriticInsensitive])
        }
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
            author = "You"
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

    /// The newest matching message per chat for the current query, or the earlier query's hits that still match until its scan lands.
    var messageHits: [ConversationID: ChatSearchMessageHit] {
        guard let query = normalizedQuery else { return [:] }
        return hitsQuery == query ? hits : hits.filter { ChatSearchQuery.matches($0.value.text, query) }
    }

    /// Whether the message hits are in for the current query, so "No Results" never shows early.
    var isSettled: Bool {
        hasLoaded && hitsQuery == normalizedQuery
    }

    /// The senders of each chat's stored messages, read with them.
    private(set) var senders: [ConversationID: Set<UserID>] = [:]

    private var hasLoaded = false

    private var hits: [ConversationID: ChatSearchMessageHit] = [:]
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
            if let messages {
                self.messages = messages
                self.senders = GroupListSearch.senders(in: messages)
            }
            self.hasLoaded = true
            // Found here rather than in a task, so the read never shows as settled with no hits yet.
            self.hitsTask?.cancel()
            if let query = self.normalizedQuery {
                self.hits = GroupListSearch.newestHits(in: self.messages, query: query)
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
        hits = [:]
        hitsQuery = nil
    }

    private func scheduleHits(debounce: Bool = true) {
        hitsTask?.cancel()
        guard let query = normalizedQuery else {
            hits = [:]
            hitsQuery = nil
            return
        }
        hitsTask = Task { [weak self] in
            if debounce {
                try? await Task.sleep(for: .milliseconds(150))
            }
            guard !Task.isCancelled, let self else { return }
            self.hits = GroupListSearch.newestHits(in: self.messages, query: query)
            self.hitsQuery = query
        }
    }
}
