//
//  ChatListProjection.swift
//  FlipcashCore
//

import Foundation

/// A chat's unread state as the list rules see it. `unknown` is a chat the viewer's read watermark
/// cannot yet size; it counts as unread, matching `Conversation.hasUnread`.
public enum ChatListUnread: Equatable, Sendable {
    case count(Int)
    case unknown

    public var isUnread: Bool {
        if case .count(0) = self { return false }
        return true
    }
}

/// The join requests waiting on a group the viewer hosts, as the list rules see them.
public struct ChatListJoinRequests: Equatable, Sendable {
    /// No one is waiting, which is every chat the viewer doesn't host.
    public static let none = ChatListJoinRequests(count: 0, newestEnteredAt: nil)

    public let count: Int
    /// When the newest request arrived; nil when no request carries a time.
    public let newestEnteredAt: Date?

    public init(count: Int, newestEnteredAt: Date?) {
        self.count = count
        self.newestEnteredAt = newestEnteredAt
    }

    /// The time a chat sorts by and shows: its last activity, or the newest request when that is later.
    public func sortTime(after lastActivity: Date) -> Date {
        guard count > 0, let newestEnteredAt else { return lastActivity }
        return max(lastActivity, newestEnteredAt)
    }
}

/// The few facts of a chat the list rules need, decoupled from `Conversation` so the cross-platform
/// fixture can drive them directly. The controller maps a `Conversation` onto this.
public struct ChatListEntry<ID: Hashable & Sendable>: Sendable {
    public let id: ID
    public let type: ConversationType
    public let lastActivity: Date
    public let isArchived: Bool
    public let isMuted: Bool
    public let isHidden: Bool
    public let unread: ChatListUnread
    public let joinRequests: ChatListJoinRequests

    /// The time the list orders this chat by.
    public var sortTime: Date { joinRequests.sortTime(after: lastActivity) }

    /// Unread messages or a pending join request; either puts the chat under Unread and on the badge.
    public var isUnread: Bool { unread.isUnread || joinRequests.count > 0 }

    public init(
        id: ID,
        type: ConversationType,
        lastActivity: Date,
        isArchived: Bool,
        isMuted: Bool,
        isHidden: Bool,
        unread: ChatListUnread,
        joinRequests: ChatListJoinRequests = .none
    ) {
        self.id = id
        self.type = type
        self.lastActivity = lastActivity
        self.isArchived = isArchived
        self.isMuted = isMuted
        self.isHidden = isHidden
        self.unread = unread
        self.joinRequests = joinRequests
    }
}

/// Rule 1 and the list section of the spec: what the main list, each chip, the Archived row and the
/// tab badge hold. One function feeds all of them so they cannot disagree.
public struct ChatListProjection<ID: Hashable & Sendable>: Sendable {

    /// Not archived, not hidden, newest ``ChatListEntry/sortTime`` first. The Chats tab's rows.
    public let main: [ID]
    /// `main` filtered to unread.
    public let unreadChip: [ID]
    /// `main` filtered to groups, the third chip outside the group-money UI. Counts toward the chip
    /// only when unread; see `groupsChipCount`.
    public let groupsChip: [ID]
    /// `main` filtered to every chat that is not a group, the third chip under the group-money UI.
    /// Counts toward the chip only when unread; see `dmsChipCount`.
    public let dmsChip: [ID]
    /// Archived and not hidden, newest ``ChatListEntry/sortTime`` first.
    public let archived: [ID]
    /// Every chat not hidden, archived or not, newest ``ChatListEntry/sortTime`` first. What the
    /// Groups list search looks through.
    public let searchable: [ID]
    /// Unread chats inside `unreadChip`.
    public let unreadChipCount: Int
    /// Unread groups inside `groupsChip`.
    public let groupsChipCount: Int
    /// Unread chats inside `dmsChip`.
    public let dmsChipCount: Int
    /// An archived chat exists to show.
    public let archivedRowVisible: Bool
    /// Unread archived chats, muted included, drawn in the secondary colour.
    public let archivedRowCount: Int
    /// Unread chats in `main`, muted included, as the tab badge has always counted.
    public let tabBadge: Int

    public static func project(_ entries: [ChatListEntry<ID>]) -> ChatListProjection {
        // Index breaks ties so equal timestamps keep input order on every run.
        func ordered(_ chats: [ChatListEntry<ID>]) -> [ChatListEntry<ID>] {
            chats.enumerated()
                .sorted { l, r in
                    l.element.sortTime != r.element.sortTime
                        ? l.element.sortTime > r.element.sortTime
                        : l.offset < r.offset
                }
                .map(\.element)
        }

        let visible = entries.filter { !$0.isHidden }
        let main = ordered(visible.filter { !$0.isArchived })
        let archived = ordered(visible.filter(\.isArchived))
        let searchable = ordered(visible)
        let unread = main.filter(\.isUnread)
        let groups = main.filter { $0.type == .group }
        let dms = main.filter { $0.type != .group }

        return ChatListProjection(
            main: main.map(\.id),
            unreadChip: unread.map(\.id),
            groupsChip: groups.map(\.id),
            dmsChip: dms.map(\.id),
            archived: archived.map(\.id),
            searchable: searchable.map(\.id),
            unreadChipCount: unread.count,
            groupsChipCount: groups.count(where: \.isUnread),
            dmsChipCount: dms.count(where: \.isUnread),
            archivedRowVisible: !archived.isEmpty,
            archivedRowCount: archived.count { $0.isUnread },
            tabBadge: unread.count
        )
    }
}
