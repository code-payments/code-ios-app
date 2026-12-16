//
//  GroupInfoAudience.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

/// Who is looking at a group's Group Info page, and what the page and its ⋯ menu show them.
///
/// A viewer who has joined a private group gets the cleaned-up page; every other viewer gets the
/// shipped one. The Join Requests card and menu row read the same value, so the one update that
/// resolves membership moves the entry from the page into the menu.
nonisolated struct GroupInfoAudience: Equatable {
    /// Whether the group is private.
    let isPrivate: Bool
    /// Whether the viewer is a member; false while membership is unresolved.
    let isMember: Bool
    /// Pending requests to join, zero for anyone but a private group's host.
    let joinRequestCount: Int
    /// The server's invite permission, false until it resolves.
    let canInvite: Bool
    /// Whether the viewer may silence or ban, which opens Moderation.
    let canModerate: Bool

    /// Whether the viewer has joined this private group, which picks the cleaned-up page.
    var isJoinedPrivate: Bool {
        isPrivate && isMember
    }

    /// Whether the page draws the Join Requests card: the host gate holds for a viewer outside the
    /// joined audience, including a host whose membership has not resolved.
    var showsJoinRequestsCard: Bool {
        joinRequestCount > 0 && !isJoinedPrivate
    }

    /// Whether the page draws the group's description. A joined viewer has read it already; a
    /// non-member or requester still needs it to decide.
    var showsDescription: Bool {
        !isJoinedPrivate
    }

    /// Whether the page draws Balance Requirements, with Your Balance and the Community Currency
    /// row. The rule only matters to someone still deciding whether to join.
    var showsRequirements: Bool {
        !isJoinedPrivate
    }

    /// The ⋯ menu's items, top to bottom. The menu draws its divider above the report item.
    var menuItems: [GroupInfoMenuItem] {
        var items: [GroupInfoMenuItem] = []
        if isJoinedPrivate, joinRequestCount > 0 {
            items.append(.joinRequests(count: joinRequestCount))
        }
        if isJoinedPrivate, canInvite {
            items.append(.inviteLinks)
        }
        items.append(.encryption)
        // Mute is a member's: someone reading a gated preview has no viewer state to mute. The
        // joined private page carries its own Mute button, so its menu leaves the row out.
        if isMember, !isJoinedPrivate {
            items.append(.muteNotifications)
        }
        if canModerate {
            items.append(.moderation)
        }
        items.append(.report(title: PrivateGroupCopy.reportTitle(isJoinedPrivate: isJoinedPrivate)))
        return items
    }
}

/// One item in Group Info's ⋯ menu.
nonisolated enum GroupInfoMenuItem: Hashable {
    /// The host's pending requests, with the waiting count as the row's second line.
    case joinRequests(count: Int)
    /// The group's invite links, the destination the Invite People sheet's Manage row opens.
    case inviteLinks
    case encryption
    case muteNotifications
    /// Restricted and Removed, behind one row.
    case moderation
    /// The destructive report item, below the divider.
    case report(title: String)
}
