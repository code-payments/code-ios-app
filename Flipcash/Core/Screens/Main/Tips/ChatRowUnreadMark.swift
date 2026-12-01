//
//  ChatRowUnreadMark.swift
//  Flipcash
//

import FlipcashCore

/// What a Chats row draws after its time: the unread count, a bare dot, or nothing.
enum ChatRowUnreadMark: Equatable {

    /// Read: no mark, and the time stays grey.
    case none
    /// Unread with no number to show: marked unread with nothing counted, or a count not known yet.
    case dot
    /// Unread messages plus join requests, drawn through ``UnreadCountLabel``.
    case count(Int)

    /// The mark Android draws for the same chat: unread messages plus join requests when that total
    /// is known and above zero, a dot when the chat is marked unread or its count is unknown, and
    /// nothing when it's read.
    init(
        hasUnreadMessages: Bool,
        unreadMessageCount: Int?,
        joinRequests: ChatRowJoinRequests,
        isMarkedUnread: Bool
    ) {
        // Unread messages that count to zero still leave the chat unread, so they draw the dot.
        let counted = unreadMessageCount.flatMap { $0 > 0 ? $0 : nil }
        if let total = joinRequests.pillCount(hasUnreadMessages: hasUnreadMessages, unreadMessageCount: counted),
           total > 0 {
            self = .count(total)
        } else if hasUnreadMessages || isMarkedUnread {
            self = .dot
        } else {
            self = .none
        }
    }

    /// Whether the row reads as unread, which turns its time blue.
    var isUnread: Bool {
        switch self {
        case .none:          false
        case .dot, .count:   true
        }
    }
}
