//
//  MentionInvite.swift
//  FlipcashCore
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation

/// The platform-free rules for offering an @-mentioned non-member a group's invite link over DM
/// (`docs/specs/groups/mention-invite-dm.md`).
public enum MentionInvite {

    /// The most of the sender's private groups the shared-group search reads.
    public static let candidateLimit = 20

    /// The shared-group search's whole time budget; running out counts as a failed lookup.
    public static let searchBudget: Duration = .seconds(5)

    // MARK: - Mentions -

    /// A handle a sent message mentions: as the sender typed it, and as the lookup takes it.
    public struct Mention: Hashable, Sendable {
        /// The handle without its `@`, in the case the sender typed.
        public let typed: String
        public let username: Username

        public init(typed: String, username: Username) {
            self.typed = typed
            self.username = username
        }
    }

    /// Each distinct handle `text` mentions, in order of first appearance, skipping any inside
    /// `links`. Two spellings of one handle are one mention, typed as it first appears.
    public static func mentions(in text: String, excluding links: [DetectedLink]) -> [Mention] {
        let nsText = text as NSString
        var seen: Set<Username> = []
        var result: [Mention] = []
        for detected in MentionDetector.mentions(in: text, excluding: links) where seen.insert(detected.username).inserted {
            let typed = String(nsText.substring(with: detected.range).dropFirst())
            result.append(Mention(typed: typed, username: detected.username))
        }
        return result
    }

    // MARK: - Shared private group -

    /// One of the sender's chats, as the shared-group search weighs it.
    public struct Chat: Sendable, Equatable {
        public let id: ConversationID
        public let isGroup: Bool
        public let isPrivate: Bool
        public let lastActivity: Date

        public init(id: ConversationID, isGroup: Bool, isPrivate: Bool, lastActivity: Date) {
            self.id = id
            self.isGroup = isGroup
            self.isPrivate = isPrivate
            self.lastActivity = lastActivity
        }
    }

    /// The groups the search reads, in order: the private groups other than `current`, most
    /// recently active first, at most ``candidateLimit``. Equal activity orders by id bytes,
    /// ascending, so both apps read the same groups in the same order.
    public static func candidates(from chats: [Chat], excluding current: ConversationID) -> [ConversationID] {
        chats
            .filter { $0.isGroup && $0.isPrivate && $0.id != current }
            .sorted { lhs, rhs in
                if lhs.lastActivity != rhs.lastActivity { return lhs.lastActivity > rhs.lastActivity }
                return lhs.id.data.lexicographicallyPrecedes(rhs.id.data)
            }
            .prefix(candidateLimit)
            .map(\.id)
    }

    /// A group's roster as `GetRoster` returned it.
    public struct RosterRead: Sendable, Equatable {
        /// Everyone the read listed.
        public let members: Set<UserID>
        /// How many rows the read listed, members without an id included.
        public let listed: Int
        /// How many members the roster summary says the group holds.
        public let memberCount: Int

        public init(members: Set<UserID>, listed: Int, memberCount: Int) {
            self.members = members
            self.listed = listed
            self.memberCount = memberCount
        }

        /// Whether the read listed everyone the summary counts; a partial roster proves nothing.
        public var isWhole: Bool { listed == memberCount }
    }

    /// The search ran past ``searchBudget``.
    public struct SearchTimedOut: Error, Equatable {
        public init() {}
    }

    /// The first of `candidates` whose whole roster lists `userID`, read one at a time in order,
    /// or nil when none does. A partial roster is skipped. A read that throws, or a search that
    /// runs past `budget`, throws: a failed lookup never decides the route.
    public static func sharedGroup(
        with userID: UserID,
        in candidates: [ConversationID],
        budget: Duration = searchBudget,
        read: @escaping @Sendable (ConversationID) async throws -> RosterRead
    ) async throws -> ConversationID? {
        guard !candidates.isEmpty else { return nil }
        // Two unstructured tasks rather than a task group: a group waits for every child, and a
        // read that ignores cancellation would hold the caller past the budget.
        let gate = OnceGate()
        return try await withCheckedThrowingContinuation { continuation in
            let search = Task {
                do {
                    var match: ConversationID?
                    for candidate in candidates {
                        try Task.checkCancellation()
                        let roster = try await read(candidate)
                        if roster.isWhole, roster.members.contains(userID) {
                            match = candidate
                            break
                        }
                    }
                    if gate.claim() { continuation.resume(returning: match) }
                } catch {
                    if gate.claim() { continuation.resume(throwing: error) }
                }
            }
            Task {
                try? await Task.sleep(for: budget)
                if gate.claim() {
                    search.cancel()
                    continuation.resume(throwing: SearchTimedOut())
                }
            }
        }
    }

    // MARK: - Route -

    /// How the sender reaches the mentioned person's DM.
    public enum Route: Hashable, Sendable {
        /// A DM with them is already open.
        case existing(ConversationID)
        /// No DM, but a private group both belong to lets `StartChat` open one free.
        case freeStart(rosterProof: ConversationID)
        /// No DM and no shared private group: the start-chat fee opens one.
        case paidStart
    }

    /// The route to offer, or nil when there is none to offer: Paid start is withheld from a
    /// person whose paid tray already ended unknown or paid. `sharedGroup` runs only without an
    /// existing DM; its error propagates, so a failed lookup never falls through to Paid start.
    public static func route(
        existingDM: ConversationID?,
        isPaidBlocked: Bool,
        sharedGroup: () async throws -> ConversationID?
    ) async throws -> Route? {
        if let existingDM { return .existing(existingDM) }
        if let rosterProof = try await sharedGroup() { return .freeStart(rosterProof: rosterProof) }
        return isPaidBlocked ? nil : .paidStart
    }

    // MARK: - Payment outcome -

    /// What a paid tray's failed payment means for the sender's money.
    public enum PaymentFailure: Equatable, Sendable {
        /// Nothing left the wallet: the payment was never submitted, or the server refused it in a
        /// response. The swipe can be tried again.
        case notCharged
        /// The submission got no answer the app can read, so the payment may have settled. Never
        /// retried.
        case unknown
    }

    /// Classifies a payment that threw `error` after it was handed to the network layer. Only an
    /// explicit refusal in the server's response is ``PaymentFailure/notCharged``; anything else,
    /// including a closed stream or an unrecognized result, is ``PaymentFailure/unknown``.
    public static func classify(submitError error: any Error) -> PaymentFailure {
        guard let error = error as? ErrorSubmitIntent else { return .unknown }
        switch error {
        case .denied, .invalidIntent, .signatureError, .staleState:
            return .notCharged
        case .unknown, .deviceTokenUnavailable, .grpcStatus, .grpcError:
            return .unknown
        }
    }
}

/// Lets exactly one of two racing tasks resume a continuation.
private final class OnceGate: @unchecked Sendable {
    private let lock = NSLock()
    private var claimed = false

    /// True for the first caller only.
    func claim() -> Bool {
        lock.lock()
        defer { lock.unlock() }
        if claimed { return false }
        claimed = true
        return true
    }
}
