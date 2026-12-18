//
//  PayAnotherWay.swift
//  Flipcash
//

import Foundation
import Observation
import os
import FlipcashCore

private let logger = Logger(label: "flipcash.pay-another-way")

/// Pay Another Way (3.3): the DM with a request's creator, opened with a draft that asks to pay
/// outside the app. No chat is created until the payer sends.
enum PayAnotherWay {

    /// The composer's draft: "Hey, can I send you the $10.00 another way?".
    static func draft(amount: FiatAmount) -> String {
        "Hey, can I send you the \(amount.formatted()) another way?"
    }

    /// What Pay Another Way opens for `request`, or `nil` when the request lacks a creator, a chat
    /// or a fixed collection amount. The draft states the request's full amount in its own currency.
    static func dm(for request: GroupPaymentRequest, recipientName: String) -> PendingDM? {
        guard let recipient = request.creator,
              let rosterProof = request.chatID,
              let collection = request.collection,
              case .fixed(let fixed)? = collection.paymentAmount,
              let currency = try? CurrencyCode(currencyCode: collection.currency) else { return nil }
        let amount = FiatAmount(value: Decimal(fixed.nativeAmount), currency: currency)
        return PendingDM(recipient: recipient, recipientName: recipientName, rosterProof: rosterProof, draft: draft(amount: amount), source: .paymentRequest)
    }

    /// The chat Pay Another Way drafts into for `request` without opening another: the request's own
    /// chat when it is a DM, which is already the DM with the requester. `nil` for a group request,
    /// whose draft goes to a DM with the requester through ``destination(for:existingDM:drafts:)``.
    static func draftChat(for request: GroupPaymentRequest) -> ConversationID? {
        switch request.kind {
        case .dm:        request.chatID
        case .groupChat: nil
        }
    }

    /// The name Pay Another Way uses for the requester: as the chat names `member`, or the app's
    /// generic fallback while the roster hasn't loaded them. The DM needs the creator's ID and the
    /// request's chat, not a name, so a missing name doesn't take the option away.
    static func recipientName(of member: ConversationMember?) -> String {
        member.map(ConversationLoadCoordinator.attributionName(for:)) ?? ConversationController.fallbackCounterpartName
    }

    /// Where `dm` opens: the DM that already exists with its recipient, with the draft put in a
    /// composer that holds nothing yet, or else a DM that starts on the first send.
    @MainActor
    static func destination(for dm: PendingDM, existingDM: ConversationID?, drafts: ChatDraftStore) -> AppRouter.Destination {
        guard let existingDM else { return .pendingDM(dm) }
        if drafts.draft(for: existingDM) == nil {
            drafts.save(ChatDraft(text: dm.draft), for: existingDM)
        }
        return .tipConversationWithKeyboard(existingDM)
    }
}

/// A DM that doesn't exist yet: who it is with, the private group that lets it start free, and the
/// draft its composer opens with.
nonisolated struct PendingDM: Hashable {
    let recipient: UserID
    /// The recipient's name, as the request's chat shows it.
    let recipientName: String
    /// The private group both belong to, which `StartChat` takes as proof.
    let rosterProof: ConversationID
    let draft: String
    /// The entry that opened it. Only the member tray's lets cash or photos be the first content.
    var source: Source = .paymentRequest

    /// The entry a pending DM was opened from.
    enum Source: Hashable {
        /// A member's tray in a private group.
        case memberTray
        /// Pay Another Way on a payment request.
        case paymentRequest
    }
}

/// Starts a DM on behalf of the signed-in owner; the seam ``PendingDMStart`` is tested through.
protocol DMStarting {

    /// Starts the DM with `recipient`, proved by `rosterProof`; an existing DM comes back as is.
    /// `idempotencyKey` identifies the attempt, so a retry returns the chat the first try made.
    func startDM(recipient: UserID, rosterProof: ConversationID, idempotencyKey: UUID) async throws -> Conversation
}

/// Starts DMs as the signed-in owner.
struct SessionDMStarter: DMStarting {

    let session: Session
    let flipClient: FlipClient

    func startDM(recipient: UserID, rosterProof: ConversationID, idempotencyKey: UUID) async throws -> Conversation {
        try await flipClient.startDmChat(
            owner: session.ownerKeyPair,
            recipient: recipient,
            rosterProof: rosterProof,
            idempotencyKey: idempotencyKey
        )
    }
}

/// The first send from a ``PendingDM``: `StartChat` under one idempotency key for every try, and
/// whether the last try failed.
@MainActor
@Observable
final class PendingDMStart {

    /// Where the start stands.
    enum State: Equatable {
        case idle
        case starting
        /// The last try failed; the text stays for a retry.
        case failed
    }

    let dm: PendingDM

    private(set) var state: State = .idle

    /// Minted once, so a retry after a lost response returns the DM the first try created.
    @ObservationIgnored let idempotencyKey = UUID()

    /// What this entry's first sends have done so far, shared with every Send Cash it opens.
    @ObservationIgnored let attempt = PendingDMAttempt()

    nonisolated init(dm: PendingDM) {
        self.dm = dm
    }

    /// Starts the DM and returns it, or `nil` when it fails or a try is already running.
    func start(using starter: some DMStarting) async -> Conversation? {
        guard state != .starting else { return nil }
        state = .starting
        attempt.markStartRequested()
        do {
            let conversation = try await starter.startDM(
                recipient: dm.recipient,
                rosterProof: dm.rosterProof,
                idempotencyKey: idempotencyKey
            )
            state = .idle
            return conversation
        } catch {
            logger.warning("Failed to start a DM from a request", metadata: [
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Failed to start a DM from a request")
            state = .failed
            return nil
        }
    }

    /// Runs a first send other than text, such as photos, under this start's state: `body` opens the
    /// DM and posts, and returns the DM it posted into, or nil when it didn't. Returns nil without
    /// running when a try is already running.
    func run(_ body: @MainActor () async -> ConversationID?) async -> ConversationID? {
        guard state != .starting else { return nil }
        state = .starting
        let posted = await body()
        state = posted == nil ? .failed : .idle
        return posted
    }
}

/// What one pending DM's first sends have done: whether any of them sent `StartChat`, and how a Send
/// Cash from it ended. Shared by the composer's sends and every send amount sheet the entry opens,
/// so a DM that turns up after a start of its own is never taken for one that was already there.
nonisolated final class PendingDMAttempt: Hashable, Sendable {

    /// How a Send Cash from the pending DM ended, once its final swipe ran.
    enum CashOutcome: Equatable, Sendable {
        /// The transfer went.
        case sent
        /// The send failed after the transfer may have gone; only the DM's transcript can tell.
        case unconfirmed
    }

    private struct State {
        var startRequested = false
        var cashOutcome: CashOutcome?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())

    init() {}

    /// Whether a `StartChat` was sent for this entry, whether or not its response arrived.
    var startRequested: Bool {
        state.withLock { $0.startRequested }
    }

    /// How the entry's Send Cash ended; nil while none reached its transfer.
    var cashOutcome: CashOutcome? {
        state.withLock { $0.cashOutcome }
    }

    /// Records that a `StartChat` is about to go out; called before the request is sent.
    func markStartRequested() {
        state.withLock { $0.startRequested = true }
    }

    /// Records how the entry's Send Cash ended.
    func recordCash(_ outcome: CashOutcome) {
        state.withLock { $0.cashOutcome = outcome }
    }

    static func == (lhs: PendingDMAttempt, rhs: PendingDMAttempt) -> Bool { lhs === rhs }

    func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }
}
