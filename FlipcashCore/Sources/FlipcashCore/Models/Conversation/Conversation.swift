//
//  Conversation.swift
//  FlipcashCore
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashAPI

/// A direct-message conversation between two members. The server orders the feed
/// by `lastActivity` (most recent first); the client maintains that sort locally
/// from the event stream.
public struct Conversation: Identifiable, Hashable, Sendable {

    public let id: ConversationID
    public var members: [ConversationMember]
    public var lastMessage: ConversationMessage?
    public var lastActivity: Date
    public let type: ConversationType
    /// Whether the server has hidden this conversation from the feed because the counterpart is on the owner's blocklist.
    public var isHidden: Bool
    /// The server-set title. Only populated for group chats; `nil` for DMs,
    /// where the counterpart's name is used instead.
    public var title: String?
    /// The server-set description (at most 160 characters). Only populated for group chats; `nil`
    /// when none is set. Not persisted: a conversation restored from the local database reports
    /// `nil` until the server's copy refreshes it.
    public var description: String?

    /// The newest event-log sequence the server holds for this chat, as reported
    /// by the feed. Compared against the locally-applied catch-up cursor to tell
    /// a transcript that lags the server from one that is current.
    ///
    /// Server truth valid only at fetch time, so it is deliberately not cached:
    /// a conversation restored from the local database reports `0`, meaning
    /// "unknown", not "empty".
    public var latestEventSequence: UInt64

    /// The chat's picture. Only ever set for group chats.
    public var picture: ProfilePicture?

    /// The group's cover picture. Only ever set for group chats. The feed RPCs may leave it unset
    /// even when the group has one, so the store, and the database's upsert, keep a held cover
    /// when a copy carries none — `GetChat` is what fetches it. Persisted, so a cold start shows it
    /// before any `GetChat`.
    public var coverPicture: ProfilePicture?

    /// Summary of the chat's roster. Tells whether ``members`` — a subset for
    /// a large group chat — is stale without needing to hold the full list.
    /// See ``ConversationRosterSummary``.
    public var rosterSummary: ConversationRosterSummary

    /// Requirements a user must satisfy to participate. Only ever set for
    /// group chats; `nil` means the chat has no participation requirements.
    public var rules: ConversationRules?

    /// The signed-in user's per-viewer state for this chat (currently just mute status), when the
    /// server has reported one. See ``ConversationViewerState``.
    public var viewerState: ConversationViewerState?

    /// The chat's creator. Only ever set for group chats; `nil` for DMs.
    public var creator: UserID?

    /// Whether messages in this chat are end-to-end encrypted. DMs only, always `false` for group
    /// chats. A transitional migration flag — see `Flipcash_Chat_V1_Metadata.useE2Ee` — that this
    /// client does not yet act on: E2EE send/receive is a cross-platform parity hotspot with its
    /// own implementation decision still pending.
    public var useE2Ee: Bool

    /// Whether the chat is a private group, whose members are admitted from a lobby and whose
    /// messages are end-to-end encrypted. Fixed at creation.
    public var isPrivate: Bool

    /// Whether the signed-in user is waiting in this chat's lobby rather than a member of it. Not
    /// persisted: a conversation restored from the local database reports `false` until the
    /// server's copy refreshes it.
    public var inLobby: Bool

    /// What the group's members hold of the currency it is gated on. Only set for a public group
    /// gated on a single Flipcash-launched currency, and only above the server's minimum holder
    /// count. A periodic snapshot with no change events, so it refreshes by refetching the chat.
    /// Not persisted: a conversation restored from the local database reports `nil` until the
    /// server's copy refreshes it.
    public var holdingsSummary: HoldingsSummary?

    /// Summary of the chat's pins. `nil` until the server reports one: the feed RPCs may leave it
    /// unset, so the store keeps a held summary when a copy carries none (see
    /// ``ConversationPinSummary/version``) and `GetChat` is what fetches it. Not persisted: a
    /// conversation restored from the local database reports `nil` until the server's copy refreshes it.
    public var pinSummary: ConversationPinSummary?

    public init(id: ConversationID, members: [ConversationMember], lastMessage: ConversationMessage?, lastActivity: Date, type: ConversationType = .contactDm, isHidden: Bool = false, title: String? = nil, latestEventSequence: UInt64 = 0, picture: ProfilePicture? = nil, rosterSummary: ConversationRosterSummary = ConversationRosterSummary(memberCount: 0, version: 0), rules: ConversationRules? = nil, viewerState: ConversationViewerState? = nil, creator: UserID? = nil, useE2Ee: Bool = false, isPrivate: Bool = false, inLobby: Bool = false, description: String? = nil, coverPicture: ProfilePicture? = nil, holdingsSummary: HoldingsSummary? = nil, pinSummary: ConversationPinSummary? = nil) {
        self.id = id
        self.members = members
        self.lastMessage = lastMessage
        self.lastActivity = lastActivity
        self.type = type
        self.isHidden = isHidden
        self.title = title
        self.description = description
        self.latestEventSequence = latestEventSequence
        self.picture = picture
        self.coverPicture = coverPicture
        self.rosterSummary = rosterSummary
        self.rules = rules
        self.viewerState = viewerState
        self.creator = creator
        self.useE2Ee = useE2Ee
        self.isPrivate = isPrivate
        self.inLobby = inLobby
        self.holdingsSummary = holdingsSummary
        self.pinSummary = pinSummary
    }
}

/// The kind of conversation, used to scope the feed. Raw values match the
/// proto's `ChatType` and are what the local cache stores.
public enum ConversationType: Int, Sendable {
    case contactDm = 1
    case tipDm = 2
    case group = 3
}

extension ConversationType {
    var proto: Flipcash_Chat_V1_ChatType {
        switch self {
        case .contactDm: .contactDm
        case .tipDm:     .dm
        case .group:     .group
        }
    }

    /// Unknown chat types map to `.contactDm`, mirroring the server's
    /// legacy-client contract for the DM feed.
    init(_ proto: Flipcash_Chat_V1_ChatType) {
        switch proto {
        case .dm:
            self = .tipDm
        case .group:
            self = .group
        case .contactDm, .unknown, .UNRECOGNIZED:
            self = .contactDm
        }
    }
}

/// How much of a message's content a read should return. See `messaging.v1.ViewMode`.
public enum ConversationViewMode: Sendable {
    /// Full content or nothing: never returns a redacted message.
    case full
    /// The most the viewer's standing allows — a mix of full and redacted messages within the same
    /// page/stream, `redacted` set on each message that came back that way.
    case fullOrRedacted
    /// Redacted content, always — the mode to use whenever the client intends to render the chat
    /// blurred regardless of whether the viewer could read it in full.
    case redacted
}

extension ConversationViewMode {
    var proto: Flipcash_Messaging_V1_ViewMode {
        switch self {
        case .full:           .full
        case .fullOrRedacted: .fullOrRedacted
        case .redacted:       .redacted
        }
    }

    init(_ proto: Flipcash_Messaging_V1_ViewMode) {
        switch proto {
        case .fullOrRedacted:
            self = .fullOrRedacted
        case .redacted:
            self = .redacted
        case .full, .UNRECOGNIZED:
            self = .full
        }
    }
}

extension Conversation {
    public init(_ proto: Flipcash_Chat_V1_Metadata) {
        self.id = ConversationID(proto.chatID)
        self.members = proto.members.map(ConversationMember.init)
        self.lastMessage = proto.hasLastMessage ? ConversationMessage(proto.lastMessage) : nil
        self.lastActivity = proto.hasLastActivity ? proto.lastActivity.date : .distantPast
        self.type = ConversationType(proto.type)
        self.isHidden = proto.isHidden
        // Proto represents an unset title as an empty string; normalize to nil so
        // DMs (which never carry a title) and untitled groups behave the same.
        self.title = proto.title.isEmpty ? nil : proto.title
        self.description = proto.description_p.isEmpty ? nil : proto.description_p
        self.latestEventSequence = proto.latestEventSequence
        self.picture = proto.hasProfilePicture ? ProfilePicture(proto.profilePicture) : nil
        self.coverPicture = proto.hasCoverPicture ? ProfilePicture(proto.coverPicture) : nil
        self.rosterSummary = ConversationRosterSummary(proto.rosterSummary)
        self.rules = proto.hasRules ? ConversationRules(proto.rules) : nil
        self.viewerState = proto.hasViewerState ? ConversationViewerState(proto.viewerState) : nil
        self.creator = proto.hasCreator ? (try? UUID(data: proto.creator.value)) : nil
        self.useE2Ee = proto.useE2Ee
        self.isPrivate = proto.isPrivate
        self.inLobby = proto.inLobby
        self.holdingsSummary = proto.hasHoldingsSummary ? HoldingsSummary(proto.holdingsSummary) : nil
        self.pinSummary = proto.hasPinSummary ? ConversationPinSummary(proto.pinSummary) : nil
    }

    /// The member that isn't the signed-in user, used to title the conversation.
    public func counterpart(excluding selfUserID: UserID?) -> ConversationMember? {
        members.first { $0.userID != selfUserID } ?? members.first
    }

    /// The signed-in user's READ watermark in this conversation, if reported.
    public func selfReadPointer(for selfUserID: UserID?) -> MessageID? {
        members.first { $0.userID == selfUserID }?.readPointer
    }

    /// The counterpart's READ watermark and the time they last advanced it,
    /// for the "Read" receipt under the user's latest sent message. Resolves
    /// the other member directly (no fallback to `members.first`) so a
    /// malformed single-member conversation yields `nil` rather than a false
    /// self-receipt. `nil` until the counterpart has read anything.
    public func counterpartReadReceipt(excluding selfUserID: UserID?) -> ReadReceiptState? {
        guard let member = members.first(where: { $0.userID != selfUserID }),
              let pointer = member.readPointer else {
            return nil
        }
        return ReadReceiptState(pointer: pointer, date: member.readPointerTimestamp)
    }

    /// Whether someone else sent the latest message after the signed-in user's READ watermark.
    ///
    /// The viewer's own message is never unread, so a send needs no pointer advance to clear the
    /// row. A DM with no watermark counts from zero. A group whose paged roster omits the viewer's
    /// row reads as read: its pointer is unknown, not zero. Android's `FeedProjection.unreadCount`
    /// applies the same rule.
    ///
    /// `newest` is the newest message that can be unread for the viewer. It defaults to
    /// ``lastMessage``, which is right unless that is a share payment to someone else (see
    /// ``ConversationMessage/countsAsUnread(for:)``): then the caller passes the newest message
    /// under it that counts, and without one the chat reads as read.
    public func hasUnread(for selfUserID: UserID?, countedThrough newest: ConversationMessage? = nil) -> Bool {
        let latest = newest ?? lastMessage.flatMap { $0.countsAsUnread(for: selfUserID) ? $0 : nil }
        guard let latest, latest.senderID != selfUserID else { return false }
        let member = members.first { $0.userID == selfUserID }
        switch type {
        case .group:
            guard let member else { return false }
            return (member.readPointer?.value ?? 0) < latest.id.value
        case .contactDm, .tipDm:
            return (member?.readPointer?.value ?? 0) < latest.id.value
        }
    }

    /// How many unread-eligible messages follow the signed-in user's READ watermark: 0 when
    /// ``hasUnread(for:countedThrough:)`` is false, nil when the chat is unread but the count can't be known.
    ///
    /// The server stamps every message with a running `unreadSeq`, so the count is the newest
    /// message's stamp minus the watermark's, by ``UnreadCountRule``. The watermark's stamp comes
    /// with the pointer when the server recorded one; otherwise `unreadSeqAt` supplies it from the
    /// watermark's message, and a message the device doesn't have yields nil. A DM with no
    /// watermark counts from zero, as ``hasUnread(for:countedThrough:)`` does.
    ///
    /// The stamp is one value for every member, so it counts a share payment for all of them.
    /// `uncounted` is how many share payments to someone else sit between the watermark and
    /// `newest`; they come off the count, which never drops below one for an unread chat.
    public func unreadCount(
        for selfUserID: UserID?,
        countedThrough newest: ConversationMessage? = nil,
        uncounted: Int = 0,
        unreadSeqAt: (MessageID) -> UInt64?
    ) -> Int? {
        let latest = newest ?? lastMessage.flatMap { $0.countsAsUnread(for: selfUserID) ? $0 : nil }
        guard let latest, hasUnread(for: selfUserID, countedThrough: latest) else { return 0 }
        let count = UnreadCountRule.count(
            latestID: latest.id,
            latestUnreadSeq: latest.unreadSeq,
            pointer: countedReadPointer(for: selfUserID),
            stampAt: unreadSeqAt
        )
        // Unread by id but not by stamp: the newest message doesn't count toward unread.
        guard let count, count > 0 else { return nil }
        return max(1, Int(count) - uncounted)
    }

    /// The READ watermark whose message's `unreadSeq` ``unreadCount(for:countedThrough:uncounted:unreadSeqAt:)``
    /// has to look up: set only for an unread chat whose pointer carries no `unreadSeq`.
    public func watermarkNeedingStamp(for selfUserID: UserID?, countedThrough newest: ConversationMessage? = nil) -> MessageID? {
        let latest = newest ?? lastMessage.flatMap { $0.countsAsUnread(for: selfUserID) ? $0 : nil }
        guard let latest, hasUnread(for: selfUserID, countedThrough: latest),
              let pointer = countedReadPointer(for: selfUserID),
              UnreadCountRule(latestID: latest.id, pointer: pointer) == .messageStamp
        else { return nil }
        return pointer.value
    }

    /// The signed-in user's READ pointer as the count reads it: a pointer at message zero is no pointer.
    private func countedReadPointer(for selfUserID: UserID?) -> ReadPointerState? {
        guard let pointer = members.first(where: { $0.userID == selfUserID })?.readPointerState,
              pointer.value.value > 0 else { return nil }
        return pointer
    }

    /// Whether the signed-in user has this chat muted as of `date`.
    ///
    /// Unread state is deliberately independent of this: a muted chat still accrues unread
    /// messages and still counts toward the Chats badge. Muting silences the notification, not the
    /// message.
    public func isMuted(at date: Date = .now) -> Bool {
        viewerState?.isMuted(at: date) ?? false
    }
}

/// A member's READ watermark paired with the time they last advanced it. Drives
/// the "Read 3:42 PM" receipt. `date` is `nil` only when the server omits the
/// pointer timestamp.
public struct ReadReceiptState: Equatable, Sendable {
    public let pointer: MessageID
    public let date: Date?

    public init(pointer: MessageID, date: Date?) {
        self.pointer = pointer
        self.date = date
    }
}

/// A participant in a conversation. `displayName` is the member's profile name
/// from the feed payload; it may be empty when the user hasn't set one.
public struct ConversationMember: Hashable, Sendable, Identifiable {

    public let userID: UserID?
    public var displayName: String
    /// The member's E.164 phone number, when the server shared it. For DM chats
    /// the server populates this per member so each party can resolve the other
    /// to a contact; `nil` for group chats and when no number is on file.
    public var phoneE164: String?
    /// This member's READ watermark: every message at or before it is read.
    /// `nil` until the server reports one in the feed/stream.
    public var readPointer: MessageID?
    /// When this member last advanced their READ watermark, for the read
    /// receipt. `nil` until the server reports a pointer with a timestamp.
    public var readPointerTimestamp: Date?
    /// The `unreadSeq` of the message at ``readPointer``, from the same pointer. `nil` when the
    /// server didn't record one, which is not the same as zero.
    public var readPointerUnreadSeq: UInt64?
    /// The blobs backing this member's profile picture, when they have one.
    /// The renditions authorize through the member's profile access context.
    public var profilePicture: ProfilePicture?
    /// The member's Flipcash handle, when they have claimed one. Carried on the
    /// same `profile.v1.UserProfile` the member embeds, so it arrives with the
    /// conversation and needs no separate profile fetch.
    public var username: Username?

    /// When this member most recently joined the chat (a rejoin carries the rejoin time, not the
    /// original one). Set for a group's members on a `Chat.GetRoster` page and on
    /// `RosterUpdate.MemberJoined` — the two carriers a client builds its member list from. `nil` on
    /// `Metadata.members` (which carries only the viewer's own entry) and for every DM participant,
    /// whose roster is fixed at creation.
    public var joinedAt: Date?

    /// The roster version at which this member most recently joined — equal to
    /// ``ConversationRosterSummary/version`` at the moment of that join. Zero for a member joined at
    /// the chat's creation and for every DM participant.
    ///
    /// This is the merge key a client must use when reconciling a `Chat.GetRoster` page against what
    /// the event stream has already told it: keep the entry with the greater `version` so a page that
    /// trails the stream (see the `GetRoster` staleness contract) cannot resurrect a member the stream
    /// has already removed. Set wherever ``joinedAt`` is.
    public var version: UInt64

    public var id: String { userID?.uuidString ?? displayName }

    public init(userID: UserID?, displayName: String, phoneE164: String? = nil, readPointer: MessageID? = nil, readPointerTimestamp: Date? = nil, readPointerUnreadSeq: UInt64? = nil, profilePicture: ProfilePicture? = nil, username: Username? = nil, joinedAt: Date? = nil, version: UInt64 = 0) {
        self.userID = userID
        self.displayName = displayName
        self.phoneE164 = phoneE164
        self.readPointer = readPointer
        self.readPointerTimestamp = readPointerTimestamp
        self.readPointerUnreadSeq = readPointerUnreadSeq
        self.profilePicture = profilePicture
        self.username = username
        self.joinedAt = joinedAt
        self.version = version
    }

    /// ``readPointer`` with ``readPointerUnreadSeq``, the one state they merge as; nil with no pointer.
    public var readPointerState: ReadPointerState? {
        get { readPointer.map { ReadPointerState(value: $0, unreadSeq: readPointerUnreadSeq) } }
        set {
            readPointer = newValue?.value
            readPointerUnreadSeq = newValue?.unreadSeq
        }
    }

    /// The member's phone number formatted for display, used as a conversation
    /// title fallback before the generic name. National format, falling back to
    /// the raw E.164 when it can't be parsed.
    public var formattedPhoneNumber: String? {
        guard let phoneE164, !phoneE164.isEmpty else { return nil }
        return Phone(phoneE164)?.national ?? phoneE164
    }
}

extension ConversationMember {
    public init(_ proto: Flipcash_Chat_V1_Member) {
        self.userID = try? UUID(data: proto.userID.value)
        self.displayName = proto.userProfile.displayName
        self.phoneE164 = proto.userProfile.phoneNumber.value.isEmpty ? nil : proto.userProfile.phoneNumber.value

        var read: MessageID?
        var readAt: Date?
        var readUnreadSeq: UInt64?
        for pointer in proto.pointers {
            switch pointer.type {
            case .read:
                read = MessageID(pointer.value)
                readAt = pointer.hasTs ? pointer.ts.date : nil
                readUnreadSeq = pointer.hasUnreadSeq ? pointer.unreadSeq.value : nil
            case .delivered, .sent, .unknown, .UNRECOGNIZED:
                break
            }
        }
        self.readPointer = read
        self.readPointerTimestamp = readAt
        self.readPointerUnreadSeq = readUnreadSeq
        self.profilePicture = proto.userProfile.hasProfilePicture
            ? ProfilePicture(proto.userProfile.profilePicture)
            : nil
        self.username = proto.userProfile.hasUsername
            ? Username(proto.userProfile.username)
            : nil
        self.joinedAt = proto.hasJoinedAt ? proto.joinedAt.date : nil
        self.version = proto.version
    }
}
