//
//  SendTarget.swift
//  Flipcash
//

import Foundation
import FlipcashCore

/// Who a send pays: a synced contact (resolved by phone, posted into the
/// contact DM), a tip recipient (resolved by user id, posted into the tip DM —
/// no contact information involved), a public group, which gets a cash link
/// that its first claimant takes, or a private group, whose sender picks the
/// members the total is split between.
nonisolated enum SendTarget: Hashable, Sendable {
    case contact(ResolvedContact)
    case tip(TipRecipient)
    case group(ConversationID)
    case privateGroup(ConversationID)
}

/// A tip recipient as scanned from a tipcode or opened from a tipcard link.
nonisolated struct TipRecipient: Hashable, Sendable {
    let userID: UserID
    let displayName: String
    /// The recipient's public handle, shown under their name on the card.
    /// Defaulted for the test fixtures only — both production sites pass one.
    let username: Username?
    /// The surface this payment is being sent from — reported to the server,
    /// and the only thing that makes it a tip rather than a send.
    let origin: TipOrigin
    /// Set when no DM exists yet and a shared private group opens it free: the payment starts the
    /// DM at its final confirmation instead of paying the recipient's fee.
    let pendingStart: PendingDMPaymentStart?

    // A hand-written init rather than the synthesized memberwise one: a `let`
    // with an inline default loses its parameter entirely (the default becomes
    // fixed, unoverridable), so the default has to live here instead to stay
    // both immutable and omittable by the fixtures that don't supply one.
    init(
        userID: UserID,
        displayName: String,
        username: Username? = nil,
        origin: TipOrigin,
        pendingStart: PendingDMPaymentStart? = nil
    ) {
        self.userID = userID
        self.displayName = displayName
        self.username = username
        self.origin = origin
        self.pendingStart = pendingStart
    }
}

/// What a payment needs to open a DM with `StartChat` before it sends: the private group proving
/// both are members, the key every attempt reuses, the account the start was offered to, and the
/// pending DM's shared attempt.
nonisolated struct PendingDMPaymentStart: Hashable, Sendable {
    let rosterProof: ConversationID
    let idempotencyKey: UUID
    /// The signed-in user when the start was offered; a different account at confirmation refuses it.
    let ownerUserID: UserID
    /// The pending DM's attempt, which the payment reads before it opens the DM and records its end in.
    let attempt: PendingDMAttempt
}

extension SendTarget {

    /// The send target a conversation resolves to: the tip recipient for a tip
    /// DM, the chat itself for a group (private or public), otherwise the counterpart's shared
    /// phone number. `nil` when none identifies someone payable. The one rule
    /// the thread's `$` button and the Send Cash push action share.
    @MainActor
    init?(conversation: Conversation?, dmChatID: Data, selfUserID: UserID) {
        switch conversation?.type {
        case .tipDm:
            guard let counterpart = conversation?.counterpart(excluding: selfUserID),
                  let userID = counterpart.userID else {
                return nil
            }
            self = .tip(TipRecipient(userID: userID, displayName: counterpart.displayName, username: counterpart.username, origin: .chat))
        case .contactDm, nil:
            guard let target = ResolvedContact.sendTarget(
                in: conversation,
                dmChatID: dmChatID,
                selfUserID: selfUserID
            ) else {
                return nil
            }
            self = .contact(target)
        case .group:
            guard let conversation else { return nil }
            // Only a private group's roster is complete on the client, so only it can pick payees.
            self = conversation.isPrivate ? .privateGroup(conversation.id) : .group(conversation.id)
        }
    }
}
