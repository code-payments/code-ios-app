//
//  ProfileMenuItems.swift
//  Flipcash
//

import FlipcashCore

/// An entry in another user's overflow menu.
nonisolated enum ProfileMenuItem: Equatable {
    case encryption
    case report
    case block
    case unblock
    /// Host-only, in the group the profile was opened from.
    case silence
    case removeFromGroup

    /// The entry's label.
    var title: String {
        switch self {
        case .encryption:      return "Encryption"
        case .report:          return "Report"
        case .block:           return "Block"
        case .unblock:         return "Unblock"
        case .silence:         return "Restrict"
        case .removeFromGroup: return "Remove from Group"
        }
    }

    /// The SF Symbol drawn beside the label.
    var systemImage: String {
        switch self {
        case .encryption:      return "lock"
        case .report:          return "exclamationmark.bubble"
        case .block:           return "nosign"
        case .unblock:         return "checkmark.circle"
        case .silence:         return "mic.slash"
        case .removeFromGroup: return "person.badge.minus"
        }
    }

    /// Whether the entry is drawn as a destructive action. Unblock restores something, so it isn't.
    var isDestructive: Bool {
        switch self {
        case .report, .block, .removeFromGroup: return true
        case .encryption, .unblock, .silence:   return false
        }
    }
}

/// The entries of another user's overflow menu.
nonisolated enum ProfileMenuItems {

    /// Offers Encryption only for an unblocked DM whose messages are encrypted.
    static func resolve(isBlocked: Bool, dm: Conversation?) -> [ProfileMenuItem] {
        if isBlocked { return [.report, .unblock] }
        if let dm, E2eePolicy.shouldEncrypt(dm) { return [.encryption, .report, .block] }
        return [.report, .block]
    }

    /// The host's section for a profile opened from a group: Silence when the viewer can silence,
    /// Remove when they can ban. Empty for the group's creator, who can't be restricted, and for
    /// the viewer's own profile. Block stays in the main section and stays global.
    static func moderation(canSilence: Bool, canBan: Bool, isCreator: Bool, isSelf: Bool) -> [ProfileMenuItem] {
        guard !isCreator, !isSelf else { return [] }
        var items: [ProfileMenuItem] = []
        if canSilence { items.append(.silence) }
        if canBan { items.append(.removeFromGroup) }
        return items
    }
}

extension ProfileMenuItem {
    /// The shared catalogue's action for this entry, or nil for entries outside the catalogue.
    var analyticsAction: SharedCoreKit.ProfileMenuAction? {
        switch self {
        case .encryption:      nil
        case .report:          .report
        case .block:           .block
        case .unblock:         .unblock
        case .silence:         nil
        case .removeFromGroup: nil
        }
    }
}
