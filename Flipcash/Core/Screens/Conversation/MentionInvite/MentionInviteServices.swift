//
//  MentionInviteServices.swift
//  Flipcash
//

import Foundation
import FlipcashCore

nonisolated private let logger = Logger(label: "flipcash.mention-invite")

/// A mentioned person, as the lookup a tapped `@handle` makes resolved them.
struct MentionInvitePerson: Equatable {
    let userID: UserID
    let displayName: String
    let username: Username?
    /// The start-chat fee their profile sets, as `StartChattingFee` reads it.
    let profile: Profile
    let isOwn: Bool
}

/// What the mention-invite offers read and do outside themselves.
protocol MentionInviteServices: AnyObject {
    /// Who `username` names, or nil when nobody, or when the lookup fails.
    func person(_ username: Username) async -> MentionInvitePerson?
    /// Whether `user` is in `group`; unavailable answers ``MembershipCheck/failed``.
    func membership(of user: UserID, in group: ConversationID) async -> MembershipCheck
    /// Whether the sender has blocked `user`.
    func isBlocked(_ user: UserID) -> Bool
    /// The sender's open DM with `user`.
    func existingDM(with user: UserID) -> ConversationID?
    /// The newest of the sender's private groups, other than `group`, that `user` is in.
    func sharedGroup(with user: UserID, excluding group: ConversationID) async throws -> ConversationID?
    /// `group`'s invite link: the current minted link when the sender can invite, else the plain one.
    func inviteLink(for group: ConversationID, canInvite: Bool) async throws -> URL
    /// Opens a DM with `recipient` free on `rosterProof`, and seats it in the chat list.
    func startDM(recipient: UserID, rosterProof: ConversationID, idempotencyKey: UUID) async throws -> ConversationID
    /// Posts `text` into `conversation` once; false when it wasn't delivered.
    func post(_ text: String, to conversation: ConversationID) async -> Bool
    /// The DM with `user` once it appears, or nil after `timeout`.
    func waitForDM(with user: UserID, timeout: Duration) async -> ConversationID?
    /// The start-chat payment to `person`.
    func payment(to person: MentionInvitePerson) -> any MentionInvitePaying
}

/// The services a signed-in session provides.
final class SessionMentionInviteServices: MentionInviteServices {

    private let container: SessionContainer

    init(container: SessionContainer) {
        self.container = container
    }

    func person(_ username: Username) async -> MentionInvitePerson? {
        switch await container.linkCardFeed.person(.username(username)) {
        case .success(let facts):
            return MentionInvitePerson(
                userID: facts.userID,
                displayName: facts.profile.displayName ?? username.value,
                username: facts.profile.username,
                profile: facts.profile,
                isOwn: facts.isOwn
            )
        case .failure:
            return nil
        }
    }

    func membership(of user: UserID, in group: ConversationID) async -> MembershipCheck {
        // A public group's member set can't be read; `GroupRosters` answers `confirmed` for it, and
        // an unreadable set never offers an invite.
        guard let conversation = container.conversationController.conversation(withID: group),
              conversation.isPrivate else { return .failed }
        return await container.groupRosters.checkMembership(of: user, in: conversation)
    }

    func isBlocked(_ user: UserID) -> Bool {
        container.blocklistController.isBlocked(user)
    }

    func existingDM(with user: UserID) -> ConversationID? {
        container.conversationController.tipDMID(withUserID: user)
    }

    func sharedGroup(with user: UserID, excluding group: ConversationID) async throws -> ConversationID? {
        let chats = container.conversationController.conversations.map {
            MentionInvite.Chat(id: $0.id, isGroup: $0.type == .group, isPrivate: $0.isPrivate, lastActivity: $0.lastActivity)
        }
        let candidates = MentionInvite.candidates(from: chats, excluding: group)
        let flipClient = container.flipClient
        let owner = container.session.ownerKeyPair
        do {
            return try await MentionInvite.sharedGroup(with: user, in: candidates) { id in
                let page = try await flipClient.getRoster(owner: owner, conversationID: id)
                return MentionInvite.RosterRead(
                    members: Set(page.members.compactMap(\.userID)),
                    listed: page.members.count,
                    memberCount: Int(clamping: page.rosterSummary.memberCount)
                )
            }
        } catch {
            logger.info("Shared group search failed", metadata: ["error": "\(error)"])
            throw error
        }
    }

    func inviteLink(for group: ConversationID, canInvite: Bool) async throws -> URL {
        guard canInvite else { return URL.groupChatInvite(for: group) }
        return try await container.groupInviteLinks.links(for: group).currentLink()
    }

    func startDM(recipient: UserID, rosterProof: ConversationID, idempotencyKey: UUID) async throws -> ConversationID {
        let starter = SessionDMStarter(session: container.session, flipClient: container.flipClient)
        do {
            let conversation = try await starter.startDM(recipient: recipient, rosterProof: rosterProof, idempotencyKey: idempotencyKey)
            // Seated before the send, so the message has a chat to land in.
            container.conversationController.seatCreatedGroup(conversation)
            return conversation.id
        } catch {
            logger.warning("Failed to start a DM for a mention invite", metadata: ["error": "\(error)"])
            ErrorReporting.captureError(error, reason: "Failed to start a DM for a mention invite")
            throw error
        }
    }

    func post(_ text: String, to conversation: ConversationID) async -> Bool {
        await container.conversationController.postOnce(text, to: conversation)
    }

    func waitForDM(with user: UserID, timeout: Duration) async -> ConversationID? {
        let clock = ContinuousClock()
        let deadline = clock.now.advanced(by: timeout)
        while true {
            if let id = existingDM(with: user) { return id }
            guard clock.now < deadline else { return nil }
            do {
                try await Task.sleep(for: .milliseconds(250))
            } catch {
                return nil
            }
        }
    }

    func payment(to person: MentionInvitePerson) -> any MentionInvitePaying {
        let recipient = TipRecipient(userID: person.userID, displayName: person.displayName, username: person.username, origin: .chat)
        let fee = StartChattingFee.amount(for: person.profile, session: container.session, ratesController: container.ratesController)
        return SendAmountInvitePayment(sessionContainer: container, recipient: recipient, fee: fee)
    }
}
