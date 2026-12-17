//
//  MemberModerator.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashCore
import FlipcashUI

/// Runs the host's group actions on one member for the Members swipe and the member tray, keeping
/// the roster and the restricted state in step with what succeeded.
@MainActor
struct MemberModerator {

    let conversationID: ConversationID
    let sessionContainer: SessionContainer
    let toasts: ToastController
    /// How long a toast waits, so one raised as a sheet closes isn't dropped under it.
    var toastDelay: Duration = .zero

    var moderation: GroupModeration {
        GroupModeration(
            moderation: sessionContainer.flipClient,
            owner: sessionContainer.session.ownerKeyPair,
            conversationID: conversationID,
            announce: { [toasts, toastDelay] message in
                Task {
                    try? await Task.sleep(for: toastDelay)
                    toasts.show(.init(message, systemImage: "speaker.wave.2", duration: .seconds(3)))
                }
            },
            didRemove: { [rosters = sessionContainer.groupRosters, conversationID] in
                rosters.remove($0, from: conversationID)
            },
            didChangeSilence: { [restrictions = sessionContainer.groupRestrictions, conversationID] in
                restrictions.record($1, for: $0, in: conversationID)
            }
        )
    }

    /// Lifts `userID`'s restriction, with the Restricted list's toast on success and its error on failure.
    func lift(_ userID: UserID, firstName: String) async {
        do {
            try await moderation.unsilence(userID, firstName: firstName)
        } catch {
            sessionContainer.session.dialogItem = .error(
                title: "Something Went Wrong",
                subtitle: "We were unable to lift the restriction on \(firstName). Please try again"
            )
            ErrorReporting.captureError(error, reason: "Failed to lift the restriction on user")
        }
    }

    /// Shows the shipped Remove confirm for `target`.
    func confirmRemove(_ target: ModerationTarget) {
        sessionContainer.session.dialogItem = target.removeDialog(moderation: moderation) { [session = sessionContainer.session] error in
            session.dialogItem = .error(
                title: "Something Went Wrong",
                subtitle: "We were unable to remove \(target.firstName). Please try again"
            )
            ErrorReporting.captureError(error, reason: "Failed to remove user")
        }
    }
}
