//
//  PendingDMOpener.swift
//  Flipcash
//

import Foundation
import FlipcashCore

private let logger = Logger(label: "flipcash.pending-dm-opener")

/// Opens the DM a pending DM's first cash or photos go into, and says whether that content may still
/// go. Shared by Send Cash and the composer's photos, so both run the same checks.
///
/// `StartChat` doesn't check blocks, and the private group that proves the start can change while
/// it runs, so the account, the block state and both memberships are checked before the start and
/// again after it. Nothing here posts anything.
@MainActor
struct PendingDMOpener {

    /// The DM `open` returned, and the private group that proved its start when this entry started
    /// it. `nil` for a DM that was already there, which keeps its own standing.
    struct Opened: Equatable {
        let id: ConversationID
        let startedWith: ConversationID?
    }

    /// Why a photo for the DM gets no seal. Each one stops the photo instead of sending it plain.
    enum PhotoSealUnavailable: Error {
        /// The account or block state isn't clear, or the DM is no longer ready.
        case notReady
        /// The DM's record isn't held with exactly the viewer and the recipient as members, or its
        /// policy doesn't encrypt.
        case membersOrPolicyUnconfirmed
        /// The seal came back empty, which would send the photo in plaintext.
        case plaintext
    }

    let session: Session
    let conversationController: ConversationController
    let blocklist: BlocklistController
    let rosters: GroupRosters
    let starter: any DMStarting

    /// Whether the account that offered the start still holds the session and the blocklist,
    /// refreshed from the server this launch, doesn't hold `recipient`. An unrefreshed list counts as
    /// not clear, since a rebuilt cache starts empty.
    func isClear(recipient: UserID, owner: UserID) -> Bool {
        !session.isLoggedOut
            && session.userID == owner
            && MemberTrayBlockState.of(recipient, in: blocklist) == .notBlocked
    }

    /// The DM with `recipient` when it is in the store and visible, by its derived ID.
    func visibleDMID(with recipient: UserID) -> ConversationID? {
        let chatID = ConversationID.tipDm(between: session.userID, and: recipient)
        guard let conversation = conversationController.conversation(withID: chatID),
              conversation.type == .tipDm,
              !conversation.isHidden else { return nil }
        return chatID
    }

    /// Whether the viewer is still a member of the private group `rosterProof` names and the roster
    /// held now confirms both the viewer and `recipient` in it. Reads nothing.
    func membershipIsConfirmed(recipient: UserID, rosterProof: ConversationID) -> Bool {
        guard let group = conversationController.conversation(withID: rosterProof),
              group.isPrivate,
              conversationController.isMember(of: group) else { return false }
        return rosters.membership(of: recipient, in: group) == .confirmed
            && rosters.membership(of: session.userID, in: group) == .confirmed
    }

    /// The last check before content goes: still clear, the DM is in the store and visible once
    /// hidden chats are reconciled with the refreshed blocklist, and, for a DM this open started,
    /// both people are still confirmed in the group that proved it.
    func isReady(_ dm: Opened, recipient: UserID, owner: UserID) -> Bool {
        guard isClear(recipient: recipient, owner: owner) else { return false }
        if let proof = dm.startedWith,
           !membershipIsConfirmed(recipient: recipient, rosterProof: proof) {
            return false
        }
        conversationController.reconcileHidden()
        return visibleDMID(with: recipient) == dm.id
    }

    /// Returns the DM with `recipient`: the visible one when it exists, otherwise one a free
    /// `StartChat` makes, proved by the private group `rosterProof`, under `idempotencyKey`.
    ///
    /// A new start needs the viewer and `recipient` confirmed in that group from a fresh roster read,
    /// and again once the start returns. Once `attempt` has sent a start, a visible DM counts as one
    /// it started, even when it arrived through the feed, so it needs the same checks. Returns nil,
    /// logged, when any check fails, the start fails or another chat comes back. A DM the server made
    /// before a later check failed stays unseated, and a retry checks again before using it.
    func open(recipient: UserID, rosterProof: ConversationID, owner: UserID, idempotencyKey: UUID, attempt: PendingDMAttempt) async -> Opened? {
        guard isClear(recipient: recipient, owner: owner) else {
            logger.info("Pending DM stopped: account or block state not clear")
            return nil
        }

        // A DM hidden by a block since lifted comes back here rather than through another start.
        conversationController.reconcileHidden()
        if let existing = visibleDMID(with: recipient), !attempt.startRequested {
            return Opened(id: existing, startedWith: nil)
        }

        guard await membershipIsReadConfirmed(recipient: recipient, rosterProof: rosterProof),
              isClear(recipient: recipient, owner: owner),
              membershipIsConfirmed(recipient: recipient, rosterProof: rosterProof) else {
            logger.info("Pending DM stopped before start: membership or account not confirmed", metadata: [
                "rosterProof": "\(rosterProof)",
            ])
            return nil
        }

        // An earlier start of this entry made the DM; the feed delivered it, so it needs no other start.
        conversationController.reconcileHidden()
        if let existing = visibleDMID(with: recipient), attempt.startRequested {
            return Opened(id: existing, startedWith: rosterProof)
        }

        attempt.markStartRequested()
        let conversation: Conversation
        do {
            conversation = try await starter.startDM(
                recipient: recipient,
                rosterProof: rosterProof,
                idempotencyKey: idempotencyKey
            )
        } catch {
            logger.warning("Failed to start a DM for its first content", metadata: [
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Failed to start a DM for its first content")
            return nil
        }

        // The content names the derived DM ID, so any other chat coming back stops it.
        let chatID = ConversationID.tipDm(between: owner, and: recipient)
        guard conversation.id == chatID else {
            logger.error("Started DM doesn't match the pending DM", metadata: [
                "chatID": "\(chatID)",
                "startedID": "\(conversation.id)",
            ])
            return nil
        }

        // The roster may have dropped either of them, or the account changed, while the start ran.
        guard isClear(recipient: recipient, owner: owner),
              membershipIsConfirmed(recipient: recipient, rosterProof: rosterProof) else {
            logger.info("Pending DM stopped after start: membership or account no longer confirmed", metadata: [
                "chatID": "\(chatID)",
            ])
            return nil
        }

        // Seated so the DM's screen reads it from the store, the way a created group is.
        conversationController.seatCreatedGroup(conversation)
        return Opened(id: chatID, startedWith: rosterProof)
    }

    /// The seal the DM's photos go out with, required: the account and block state are clear, the DM
    /// is still ready, its record names exactly the viewer and `recipient`, its policy encrypts, and
    /// the seal builds. Throws otherwise, so no photo goes up in plaintext. Read again for every
    /// upload and retry.
    func requiredPhotoSeal(for dm: Opened, recipient: UserID, owner: UserID) async throws -> ChatSeal {
        guard isReady(dm, recipient: recipient, owner: owner) else {
            throw PhotoSealUnavailable.notReady
        }
        guard holdsEncryptedDM(dm.id, recipient: recipient, owner: owner) else {
            throw PhotoSealUnavailable.membersOrPolicyUnconfirmed
        }
        guard let seal = try await conversationController.photoSeal(for: dm.id) else {
            throw PhotoSealUnavailable.plaintext
        }
        // The seal read awaited, so all of it is read again.
        guard isReady(dm, recipient: recipient, owner: owner) else {
            throw PhotoSealUnavailable.notReady
        }
        guard holdsEncryptedDM(dm.id, recipient: recipient, owner: owner) else {
            throw PhotoSealUnavailable.membersOrPolicyUnconfirmed
        }
        return seal
    }

    /// Whether the store holds `chatID` as the tip DM between `owner` and `recipient`, with those two
    /// as its only members and a policy that encrypts it.
    private func holdsEncryptedDM(_ chatID: ConversationID, recipient: UserID, owner: UserID) -> Bool {
        guard chatID == ConversationID.tipDm(between: owner, and: recipient),
              let dm = conversationController.conversation(withID: chatID),
              dm.type == .tipDm,
              E2eePolicy.shouldEncrypt(dm) else { return false }
        let memberIDs = dm.members.compactMap(\.userID)
        return dm.members.count == 2
            && memberIDs.count == 2
            && Set(memberIDs) == [owner, recipient]
    }

    /// Reads the group's roster when it isn't held, then whether it confirms both people.
    private func membershipIsReadConfirmed(recipient: UserID, rosterProof: ConversationID) async -> Bool {
        guard let group = conversationController.conversation(withID: rosterProof),
              group.isPrivate,
              conversationController.isMember(of: group) else { return false }
        guard await rosters.checkMembership(of: recipient, in: group) == .confirmed else { return false }
        return await rosters.checkMembership(of: session.userID, in: group) == .confirmed
    }
}
