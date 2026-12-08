//
//  NotificationPresentation.swift
//  FlipcashCore
//

import Foundation
import UserNotifications

/// Whether a push that arrived while the app is in the foreground should be shown, and if not, why.
///
/// Suppression is about presentation only. The push is still delivered and still stored — the
/// server sends a muted chat's message deliberately so the client can keep the transcript and the
/// unread count complete; it just must not interrupt.
public enum NotificationPresentationDecision: Equatable, Sendable {
    case present
    /// The chat is muted for this viewer, per the flag the server set on the payload.
    case suppressedMuted
    /// The user is already reading this chat.
    case suppressedOpenConversation
    /// The chat is archived and the extension judged the message not addressed to the viewer
    /// (rule 3), which it records by delivering it `.passive`.
    case suppressedArchived

    /// What to hand back from `userNotificationCenter(_:willPresent:)`.
    public var options: UNNotificationPresentationOptions {
        switch self {
        case .present:
            // No `.badge`: it would apply the payload's `aps.badge` while the app is open, and the
            // app clears the badge whenever it is active.
            return [.list, .sound, .banner]
        case .suppressedMuted, .suppressedOpenConversation, .suppressedArchived:
            return []
        }
    }
}

extension NotificationPayload {

    /// Decides how a foreground push should present.
    ///
    /// Mute is read from the payload rather than from local state: the flag is the server's answer
    /// at send time, it is the only thing the notification service extension can see, and reading
    /// the same source in both paths keeps them from disagreeing.
    ///
    /// `isViewingConversation` is asked only for a chat push that isn't already suppressed.
    /// `deliveredPassive` is the extension's verdict on an archived chat: it quiets every archived
    /// push and promotes the ones addressed to the viewer, so a passive delivery for an archived
    /// chat means "not addressed" and presenting it would undo that.
    public static func presentationDecision(
        _ userInfo: [AnyHashable: Any],
        isViewingConversation: (ConversationID) -> Bool,
        isArchived: (ConversationID) -> Bool = { _ in false },
        deliveredPassive: Bool = false
    ) -> NotificationPresentationDecision {
        if isMuted(userInfo) {
            return .suppressedMuted
        }
        if let conversationID = chatID(userInfo) {
            if isViewingConversation(conversationID) {
                return .suppressedOpenConversation
            }
            if deliveredPassive, isArchived(conversationID) {
                return .suppressedArchived
            }
        }
        return .present
    }
}
