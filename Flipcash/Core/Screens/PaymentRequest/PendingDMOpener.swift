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

    /// Requests the server's blocklist if the recipient's status is still unknown this launch.
    func refreshBlocklistIfNeeded(for recipient: UserID) async {
        if MemberTrayBlockState.of(recipient, in: blocklist) == .unknown {
            await blocklist.refresh()
        }
    }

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
    ///
    /// `stillWanted` runs right before the start, after every wait, so content the user changed while
    /// the roster was read (the cash amount's token or currency, say) starts no DM it won't fill.
    func open(
        recipient: UserID,
        rosterProof: ConversationID,
        owner: UserID,
        idempotencyKey: UUID,
        attempt: PendingDMAttempt,
        stillWanted: () -> Bool = { true }
    ) async -> Opened? {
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

        guard stillWanted() else {
            logger.info("Pending DM stopped before start: its content changed during the checks")
            return nil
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

        // The content names the derived DM ID, so any other chat, another type, or a member list
        // naming anyone else stops it.
        let chatID = ConversationID.tipDm(between: owner, and: recipient)
        guard isCanonicalDM(conversation, recipient: recipient, owner: owner) else {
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

    /// The last check before one of the DM's first photos posts, run again for every retry and for
    /// one restored after a relaunch: the DM is still ready and its record still names exactly the
    /// viewer and `recipient`, with a policy that encrypts.
    func photoMayGo(into chatID: ConversationID, recipient: UserID, startedWith: ConversationID?, owner: UserID) -> Bool {
        isReady(Opened(id: chatID, startedWith: startedWith), recipient: recipient, owner: owner)
            && holdsEncryptedDM(chatID, recipient: recipient, owner: owner)
    }

    /// Reads what ``photoMayGo(into:recipient:startedWith:owner:)`` needs and may not hold after a
    /// cold launch: the blocklist, once, when it hasn't been read, and the roster of the private group
    /// that proved the DM. Decides nothing: the check still runs after it.
    func loadPhotoProof(recipient: UserID, startedWith: ConversationID?) async {
        await refreshBlocklistIfNeeded(for: recipient)
        guard let startedWith else { return }
        _ = await membershipIsReadConfirmed(recipient: recipient, rosterProof: startedWith)
    }

    /// A first photo stopped because its DM no longer passes the checks or has no seal. Either can
    /// change back, so this classifies as transient: the upload error stays retryable, and the row
    /// and its JPEG stay for a retry, which checks again before anything uploads.
    struct PhotoStopped: ServerError {
        let reason: PhotoSealUnavailable
        var reportingLevel: ErrorReportingLevel { .suppressed }
    }

    /// The uploader `dm`'s first photos go through, which a failed photo's retry reuses. Each upload
    /// requires ``requiredPhotoSeal(for:recipient:owner:)``, and each store attempt, including an
    /// automatic retry after a backoff, first requires ``photoMayGo(into:recipient:startedWith:owner:)``,
    /// since the upload policy read and every backoff come after the seal. A refusal throws
    /// ``PhotoStopped`` before any bytes leave. The failed row keeps the uploader, so it holds the
    /// session, controller, blocklist and rosters weakly and refuses once any of them is gone.
    func photoUploader(blob: any ChatMediaBlobStoring, for dm: Opened, recipient: UserID, owner: UserID) -> ChatMediaUploader {
        let current = { [weak session, weak conversationController, weak blocklist, weak rosters] () -> PendingDMOpener? in
            guard let session, let conversationController, let blocklist, let rosters else { return nil }
            return PendingDMOpener(
                session: session,
                conversationController: conversationController,
                blocklist: blocklist,
                rosters: rosters,
                starter: NoDMStarter()
            )
        }
        var uploader = ChatMediaUploader(blob: blob)
        uploader.seal = {
            guard let opener = current() else { throw PhotoStopped(reason: .notReady) }
            do {
                return try await opener.requiredPhotoSeal(for: dm, recipient: recipient, owner: owner)
            } catch let reason as PhotoSealUnavailable {
                throw PhotoStopped(reason: reason)
            }
        }
        uploader.storeMayGo = {
            guard let opener = current(),
                  opener.photoMayGo(into: dm.id, recipient: recipient, startedWith: dm.startedWith, owner: owner) else {
                throw PhotoStopped(reason: .notReady)
            }
        }
        return uploader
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

    // MARK: - Text -

    /// Starts `start`'s DM for its first text. Before the start, the account and block state are
    /// clear and the viewer is still in the proof group, with both people confirmed from a fresh
    /// roster read when that group is private. After it, the same holds again and what came back
    /// is the tip DM between exactly the viewer and the recipient. Any check that fails stops the
    /// try as failed, logged, and nothing is seated.
    func startForText(_ start: PendingDMStart, owner: UserID) async -> Conversation? {
        let recipient = start.dm.recipient
        let rosterProof = start.dm.rosterProof
        return await start.start(
            using: starter,
            before: {
                guard isClear(recipient: recipient, owner: owner),
                      await textProofIsReadConfirmed(recipient: recipient, rosterProof: rosterProof),
                      textProofIsConfirmed(recipient: recipient, rosterProof: rosterProof),
                      isClear(recipient: recipient, owner: owner) else {
                    logger.info("Pending DM text stopped before start: membership or account not confirmed")
                    return false
                }
                return true
            },
            accepting: { conversation in
                guard isCanonicalDM(conversation, recipient: recipient, owner: owner),
                      isClear(recipient: recipient, owner: owner),
                      textProofIsConfirmed(recipient: recipient, rosterProof: rosterProof) else {
                    logger.info("Pending DM text stopped after start: wrong chat, or membership or account changed", metadata: [
                        "startedID": "\(conversation.id)",
                    ])
                    return false
                }
                return true
            }
        )
    }

    /// The last check before the first text goes into `chatID`: still clear, still in the proof
    /// group, with both confirmed when it is private, and the DM is the visible tip DM with the
    /// recipient once hidden chats are reconciled.
    func textMayGo(into chatID: ConversationID, recipient: UserID, rosterProof: ConversationID, owner: UserID) -> Bool {
        guard isClear(recipient: recipient, owner: owner),
              textProofIsConfirmed(recipient: recipient, rosterProof: rosterProof) else { return false }
        conversationController.reconcileHidden()
        return chatID == ConversationID.tipDm(between: owner, and: recipient)
            && visibleDMID(with: recipient) == chatID
    }

    /// ``textMayGo(into:recipient:rosterProof:owner:)`` as a check the controller can keep on a
    /// failed row. It holds the session, controller, blocklist and rosters weakly, since the
    /// controller stores it, and refuses once any of them is gone.
    func textSendGate(into chatID: ConversationID, recipient: UserID, rosterProof: ConversationID, owner: UserID) -> SendMayGo {
        { [weak session, weak conversationController, weak blocklist, weak rosters] in
            guard let session, let conversationController, let blocklist, let rosters else { return false }
            return PendingDMOpener(
                session: session,
                conversationController: conversationController,
                blocklist: blocklist,
                rosters: rosters,
                starter: NoDMStarter()
            ).textMayGo(into: chatID, recipient: recipient, rosterProof: rosterProof, owner: owner)
        }
    }

    /// Whether `conversation` is the tip DM between `owner` and `recipient`. A member list that came
    /// back must name exactly those two.
    private func isCanonicalDM(_ conversation: Conversation, recipient: UserID, owner: UserID) -> Bool {
        guard conversation.id == ConversationID.tipDm(between: owner, and: recipient),
              conversation.type == .tipDm else { return false }
        guard !conversation.members.isEmpty else { return true }
        let memberIDs = conversation.members.compactMap(\.userID)
        return conversation.members.count == 2
            && memberIDs.count == 2
            && Set(memberIDs) == [owner, recipient]
    }

    /// Whether the viewer is still in the proof group and, when it is private, the held roster
    /// confirms both people. Pay Another Way's proof can be a community, whose roster isn't read.
    private func textProofIsConfirmed(recipient: UserID, rosterProof: ConversationID) -> Bool {
        guard let group = conversationController.conversation(withID: rosterProof),
              conversationController.isMember(of: group) else { return false }
        guard group.isPrivate else { return true }
        return membershipIsConfirmed(recipient: recipient, rosterProof: rosterProof)
    }

    /// ``textProofIsConfirmed(recipient:rosterProof:)``, reading a private group's roster when it
    /// isn't held.
    private func textProofIsReadConfirmed(recipient: UserID, rosterProof: ConversationID) async -> Bool {
        guard let group = conversationController.conversation(withID: rosterProof),
              conversationController.isMember(of: group) else { return false }
        guard group.isPrivate else { return true }
        return await membershipIsReadConfirmed(recipient: recipient, rosterProof: rosterProof)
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

/// The starter behind a text check rebuilt from weak references. A check never starts a DM, so this
/// one refuses.
private struct NoDMStarter: DMStarting {
    struct Refused: Error {}

    func startDM(recipient: UserID, rosterProof: ConversationID, idempotencyKey: UUID) async throws -> Conversation {
        throw Refused()
    }
}
