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

    /// What first sends to this recipient have done so far, shared with every Send Cash this entry
    /// opens and, through ``FirstSendAttempts``, with any later entry for the same recipient.
    @ObservationIgnored let attempt: PendingDMAttempt

    /// Minted once, so a retry after a lost response returns the DM the first try created.
    @ObservationIgnored let idempotencyKey = UUID()

    nonisolated init(dm: PendingDM, attempt: PendingDMAttempt = PendingDMAttempt()) {
        self.dm = dm
        self.attempt = attempt
    }

    /// Starts the DM and returns it, or `nil` when it fails or a try is already running. `before`
    /// runs first and `accepting` checks what came back, both under this try: either saying no
    /// stops it as failed, keeping the text for a retry.
    func start(
        using starter: some DMStarting,
        before: @MainActor () async -> Bool = { true },
        accepting: @MainActor (Conversation) -> Bool = { _ in true }
    ) async -> Conversation? {
        guard state != .starting else { return nil }
        state = .starting
        guard await before() else {
            state = .failed
            return nil
        }
        attempt.markStartRequested()
        do {
            let conversation = try await starter.startDM(
                recipient: dm.recipient,
                rosterProof: dm.rosterProof,
                idempotencyKey: idempotencyKey
            )
            guard accepting(conversation) else {
                state = .failed
                return nil
            }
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

/// What first sends to one recipient have done: whether any of them sent `StartChat`, whether a
/// payment that opens the DM is running, and how it ended. Shared by the composer's sends and every
/// send amount sheet that could open the DM, so a DM that turns up after a start of its own is never
/// taken for one that was already there, and a second payment can't go while the first is unsettled.
nonisolated final class PendingDMAttempt: Hashable, Sendable, Observable {

    /// How a payment that opens the DM ended, once its final swipe ran.
    enum CashOutcome: Equatable, Sendable {
        /// The transfer went.
        case sent
        /// The send failed after the transfer may have gone; only the DM's transcript can tell.
        case unconfirmed
    }

    private struct State {
        var startRequested = false
        var cashInFlight = false
        var cashOutcome: CashOutcome?
    }

    private let state = OSAllocatedUnfairLock(initialState: State())
    private let registrar = ObservationRegistrar()

    init() {}

    /// Whether a `StartChat` was sent for this entry, whether or not its response arrived.
    var startRequested: Bool {
        state.withLock { $0.startRequested }
    }

    /// Whether a payment that opens the DM has claimed this attempt and not yet settled.
    var isCashInFlight: Bool {
        registrar.access(self, keyPath: \.isCashInFlight)
        return state.withLock { $0.cashInFlight }
    }

    /// How the payment that opens the DM ended; nil while none reached its transfer.
    var cashOutcome: CashOutcome? {
        registrar.access(self, keyPath: \.cashOutcome)
        return state.withLock { $0.cashOutcome }
    }

    /// Whether a payment holds this attempt: running, or ended in a way that may have moved money.
    var holdsCash: Bool {
        isCashInFlight || cashOutcome != nil
    }

    /// Records that a `StartChat` is about to go out; called before the request is sent.
    func markStartRequested() {
        state.withLock { $0.startRequested = true }
    }

    /// Claims the attempt for one payment. False, changing nothing, while another payment is running
    /// or after one ended in a way that may have moved money.
    func beginCash() -> Bool {
        let claimed = state.withLock { state in
            guard !state.cashInFlight, state.cashOutcome == nil else { return false }
            state.cashInFlight = true
            return true
        }
        if claimed {
            registrar.withMutation(of: self, keyPath: \.isCashInFlight) {}
        }
        return claimed
    }

    /// Settles the payment `beginCash` claimed: `outcome` when it may have moved money, nil when it
    /// stopped before anything could move, which frees the attempt for another try.
    func finishCash(_ outcome: CashOutcome?) {
        registrar.withMutation(of: self, keyPath: \.cashOutcome) {
            registrar.withMutation(of: self, keyPath: \.isCashInFlight) {
                state.withLock { state in
                    state.cashInFlight = false
                    if let outcome { state.cashOutcome = outcome }
                }
            }
        }
    }

    static func == (lhs: PendingDMAttempt, rhs: PendingDMAttempt) -> Bool { lhs === rhs }

    func hash(into hasher: inout Hasher) {
        hasher.combine(ObjectIdentifier(self))
    }
}

/// The session's first-send attempts, one per recipient. A member tray's pending DM, the same entry
/// opened again, and the profile's Start Chatting all read the one attempt for a recipient, so
/// leaving a screen and coming back can't start a second payment before the first one's DM arrives.
@MainActor
final class FirstSendAttempts {

    private var attempts: [UserID: PendingDMAttempt] = [:]

    nonisolated init() {}

    /// The attempt for `recipient`, made on first use and kept for the session.
    func attempt(for recipient: UserID) -> PendingDMAttempt {
        if let attempt = attempts[recipient] { return attempt }
        let attempt = PendingDMAttempt()
        attempts[recipient] = attempt
        return attempt
    }
}
