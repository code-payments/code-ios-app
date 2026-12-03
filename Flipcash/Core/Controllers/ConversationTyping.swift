//
//  ConversationTyping.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashCore

nonisolated private let logger = Logger(label: "flipcash.conversation-controller")

/// The time source incoming typists are stamped and expired against.
nonisolated struct TypingExpiryClock: Sendable {
    /// Returns the current instant.
    let now: @Sendable () -> ContinuousClock.Instant
    /// Suspends until `deadline`, throwing if the task is cancelled first.
    let sleep: @Sendable (_ deadline: ContinuousClock.Instant) async throws -> Void

    /// Wall time, via `ContinuousClock`.
    static let continuous = TypingExpiryClock(
        now: { ContinuousClock.now },
        sleep: { try await Task.sleep(until: $0, clock: .continuous) }
    )
}

/// Typing indicators for conversations: broadcasts the signed-in user's typing state
/// and tracks which counterparts are typing. The server relays typing best-effort with
/// no timeout of its own, so stale typists are expired locally.
@MainActor
@Observable
final class ConversationTyping {

    @ObservationIgnored private let messaging: any ConversationMessaging
    @ObservationIgnored private let owner: KeyPair
    @ObservationIgnored private let selfUserID: UserID
    // 3s/5s cadence matches the Android client; injectable so tests can shorten them.
    private let heartbeatInterval: Duration
    private let timeout: Duration
    private let incomingExpiry: Duration
    /// How long a typist who sent STOPPED stays on screen.
    private let stoppedLinger: Duration
    @ObservationIgnored private let expiryClock: TypingExpiryClock

    /// OTHER members typing per conversation, each with when they started and their staleness deadline.
    /// Unobserved: a STILL heartbeat only moves a deadline, which no view reads.
    @ObservationIgnored private var typists: [ConversationID: [UserID: Typist]] = [:]
    /// The typists views read, oldest to newest; written only when someone starts or stops typing.
    private var order: [ConversationID: [UserID]] = [:]
    @ObservationIgnored private var expiryTask: Task<Void, Never>?

    /// The conversation the user is broadcasting typing in, or nil when not typing.
    @ObservationIgnored private var selfTypingConversationID: ConversationID?
    @ObservationIgnored private var selfTypingTask: Task<Void, Never>?
    @ObservationIgnored private var lastSentAt: ContinuousClock.Instant?
    /// At most one pending state per conversation; later states supersede in place.
    @ObservationIgnored private var pendingSends: [(conversationID: ConversationID, state: TypingState)] = []
    @ObservationIgnored private var sendTask: Task<Void, Never>?

    init(
        messaging: any ConversationMessaging,
        owner: KeyPair,
        selfUserID: UserID,
        heartbeatInterval: Duration = .seconds(3),
        timeout: Duration = .seconds(5),
        incomingExpiry: Duration = .seconds(10),
        stoppedLinger: Duration = ConversationTyping.defaultStoppedLinger,
        expiryClock: TypingExpiryClock = .continuous
    ) {
        self.messaging = messaging
        self.owner = owner
        self.selfUserID = selfUserID
        self.heartbeatInterval = heartbeatInterval
        self.timeout = timeout
        self.incomingExpiry = incomingExpiry
        self.stoppedLinger = stoppedLinger
        self.expiryClock = expiryClock
    }

    /// How long a typist lingers after their STOPPED arrives.
    ///
    /// The sender's composer empties on submit, which sends STOPPED before the message itself
    /// goes out, so STOPPED routinely lands first. Holding the dots through that gap lets the
    /// message arrive in the same update that takes them away, so it can grow out of their bubble;
    /// a STOPPED with no message behind it (the draft was deleted) just leaves this much later.
    static let defaultStoppedLinger: Duration = .milliseconds(800)

    // MARK: - Incoming

    /// Returns whether another member is currently typing in the conversation.
    func isCounterpartTyping(in conversationID: ConversationID) -> Bool {
        !(order[conversationID]?.isEmpty ?? true)
    }

    /// Returns the other members typing in the conversation, oldest to newest by when they started.
    func typists(in conversationID: ConversationID) -> [UserID] {
        order[conversationID] ?? []
    }

    /// Applies typing notifications from the live stream, ignoring the user's own.
    func apply(_ notifications: [TypingNotification], in conversationID: ConversationID) {
        var joined = false
        for notification in notifications where notification.userID != selfUserID {
            switch notification.isActive {
            case true:
                let now = expiryClock.now()
                // A STILL heartbeat extends the deadline but keeps the typist's place in line.
                if typists[conversationID]?[notification.userID] != nil {
                    typists[conversationID]?[notification.userID]?.deadline = now + incomingExpiry
                } else {
                    typists[conversationID, default: [:]][notification.userID] = Typist(
                        startedAt: now,
                        deadline: now + incomingExpiry
                    )
                    joined = true
                }
            case false:
                // Lingers rather than leaving at once (see `defaultStoppedLinger`); someone who is
                // not typing is never added back by it.
                guard typists[conversationID]?[notification.userID] != nil else { continue }
                typists[conversationID]?[notification.userID]?.deadline = expiryClock.now() + stoppedLinger
            }
        }
        if joined {
            publishOrder(in: conversationID)
        }
        scheduleExpirySweep()
    }

    /// Takes `senderID` out of the conversation's typists as their message arrives, so the dots
    /// and the message change in the same observation cycle. Call in the same main-actor turn
    /// that puts the message in the store.
    func messageArrived(from senderID: UserID, in conversationID: ConversationID) {
        guard senderID != selfUserID, typists[conversationID]?[senderID] != nil else { return }
        removeTypist(senderID, in: conversationID)
        scheduleExpirySweep()
    }

    private func removeTypist(_ userID: UserID, in conversationID: ConversationID) {
        typists[conversationID]?[userID] = nil
        if typists[conversationID]?.isEmpty == true {
            typists[conversationID] = nil
        }
        publishOrder(in: conversationID)
    }

    private func publishOrder(in conversationID: ConversationID) {
        // Ties on the start instant fall back to the id, so the order never flips between reads.
        let sorted = typists[conversationID]?
            .sorted { ($0.value.startedAt, $0.key.uuidString) < ($1.value.startedAt, $1.key.uuidString) }
            .map(\.key)
        // An unchanged assignment would still notify observers.
        if order[conversationID] != sorted {
            order[conversationID] = sorted
        }
    }

    /// One task, re-armed for the next-earliest deadline; ends when no typists remain.
    private func scheduleExpirySweep() {
        expiryTask?.cancel()
        expiryTask = nil
        guard let earliest = typists.values.flatMap(\.values).map(\.deadline).min() else { return }
        let expiryClock = expiryClock
        expiryTask = Task { [weak self] in
            try? await expiryClock.sleep(earliest)
            guard let self, !Task.isCancelled else { return }
            self.sweepExpiredTypists()
        }
    }

    private func sweepExpiredTypists() {
        let now = expiryClock.now()
        for (conversationID, members) in typists {
            for (userID, typist) in members where typist.deadline <= now {
                logger.debug("Expiring stale typist", metadata: [
                    "conversationID": "\(conversationID)",
                    "userID": "\(userID)",
                ])
                removeTypist(userID, in: conversationID)
            }
        }
        scheduleExpirySweep()
    }

    private struct Typist {
        var startedAt: ContinuousClock.Instant
        var deadline: ContinuousClock.Instant
    }

    // MARK: - Outgoing

    /// STARTED on first input, STILL at least every `heartbeatInterval` while typing
    /// continues, STOPPED after `timeout` idle or when the draft empties.
    func draftDidChange(_ text: String, in conversationID: ConversationID) {
        selfTypingTask?.cancel()
        guard !text.isEmpty else {
            stopSelfTyping(in: conversationID)
            return
        }
        selfTypingTask = Task { [weak self] in
            // Cancelled before running (fast type-then-clear): send nothing, or `selfTypingConversationID` wedges.
            guard let self, !Task.isCancelled else { return }
            if self.selfTypingConversationID == nil {
                self.selfTypingConversationID = conversationID
                self.send(.started, in: conversationID)
            } else if let last = self.lastSentAt,
                      last.duration(to: ContinuousClock.now) >= self.heartbeatInterval {
                // The pause loop below restarts on every keystroke; this keeps heartbeats flowing.
                self.send(.still, in: conversationID)
            }
            var elapsed: Duration = .zero
            while elapsed < self.timeout {
                let wait = min(self.heartbeatInterval, self.timeout - elapsed)
                try? await Task.sleep(for: wait)
                if Task.isCancelled { return }
                elapsed += wait
                if elapsed < self.timeout {
                    self.send(.still, in: conversationID)
                }
            }
            self.selfTypingConversationID = nil
            self.send(.stopped, in: conversationID)
        }
    }

    /// Stops broadcasting the user's typing state in the conversation.
    func stopSelfTyping(in conversationID: ConversationID) {
        selfTypingTask?.cancel()
        selfTypingTask = nil
        guard selfTypingConversationID != nil else { return }
        selfTypingConversationID = nil
        send(.stopped, in: conversationID)
    }

    /// Stops broadcasting the user's typing state and returns once every queued
    /// notification has been attempted.
    func stopSelfTypingAndDrain() async {
        if let selfTypingConversationID {
            stopSelfTyping(in: selfTypingConversationID)
        }
        // A send queued while awaiting joins the running drainer, so this re-checks until none is left.
        while let task = sendTask {
            await task.value
            if sendTask == task { break }
        }
    }

    /// Serialized so a STOPPED can never be overtaken by an in-flight STILL. Failures are
    /// best-effort chatter: logged (once per drain) and never reported to Bugsnag.
    private func send(_ state: TypingState, in conversationID: ConversationID) {
        logger.debug("Queued typing notification", metadata: [
            "state": "\(state)",
            "conversationID": "\(conversationID)",
        ])
        lastSentAt = ContinuousClock.now
        if let index = pendingSends.firstIndex(where: { $0.conversationID == conversationID }) {
            pendingSends[index].state = state
        } else {
            pendingSends.append((conversationID: conversationID, state: state))
        }
        guard sendTask == nil else { return }
        sendTask = Task { [weak self] in
            var loggedFailure = false
            while let self, !Task.isCancelled, !self.pendingSends.isEmpty {
                let next = self.pendingSends.removeFirst()
                do {
                    try await self.messaging.notifyIsTyping(owner: self.owner, conversationID: next.conversationID, state: next.state)
                } catch {
                    if !loggedFailure {
                        loggedFailure = true
                        logger.warning("Typing notification failed", metadata: [
                            "state": "\(next.state)",
                            "error": "\(error)",
                        ])
                    }
                }
            }
            // A cancelled drainer resuming late must not clear a successor's slot.
            if let self, !Task.isCancelled {
                self.sendTask = nil
            }
        }
    }

    // MARK: - Teardown

    /// Clears all typing state and cancels any in-flight work, sending a last
    /// best-effort STOPPED wherever counterparts may still see the user typing.
    func stop() {
        typists.removeAll()
        if !order.isEmpty {
            order.removeAll()
        }
        expiryTask?.cancel()
        expiryTask = nil
        selfTypingTask?.cancel()
        selfTypingTask = nil
        // Any conversation with a send still queued, or an open typing session, may be showing
        // the user as typing, and counterparts have no expiry of their own to clear it.
        var stoppedConversationIDs = pendingSends.map(\.conversationID)
        if let selfTypingConversationID, !stoppedConversationIDs.contains(selfTypingConversationID) {
            stoppedConversationIDs.append(selfTypingConversationID)
        }
        selfTypingConversationID = nil
        pendingSends.removeAll()
        sendTask?.cancel()
        sendTask = nil
        sendFinalStops(in: stoppedConversationIDs)
    }

    /// Detached from teardown so sign-out never waits on the network. The owner's keys still
    /// sign at this point; a deleted account's rejection is only logged.
    private func sendFinalStops(in conversationIDs: [ConversationID]) {
        guard !conversationIDs.isEmpty else { return }
        let messaging = messaging
        let owner = owner
        Task {
            for conversationID in conversationIDs {
                do {
                    try await messaging.notifyIsTyping(owner: owner, conversationID: conversationID, state: .stopped)
                } catch {
                    logger.warning("Final typing stop failed", metadata: [
                        "conversationID": "\(conversationID)",
                        "error": "\(error)",
                    ])
                }
            }
        }
    }
}
