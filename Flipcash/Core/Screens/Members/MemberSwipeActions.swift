//
//  MemberSwipeActions.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// A group member row's trailing swipe: Remove outermost, then Restrict or Lift, matching Android,
/// in the chat list's tonal style. Offers exactly what `options` allows, which is what the member
/// sheet offers the same viewer.
///
/// Attach with `allowsFullSwipe: false`: each action needs a choice or a confirm.
struct MemberSwipeActions: View {

    let portrait: GroupPortrait
    let options: MemberModerationOptions
    let target: ModerationTarget
    let moderator: MemberModerator
    /// Opens the restriction picker for the member.
    let onRestrict: (ModerationTarget) -> Void

    var body: some View {
        if options.canRemove {
            Button {
                moderator.confirmRemove(target)
            } label: {
                SwipeActionLabel(
                    title: "Remove",
                    systemImage: SystemSymbol.personBadgeMinus.rawValue,
                    glyphColor: Color.Sentiment.negative
                )
            }
            .tint(Color.Sentiment.negativeSecondary)
            .accessibilityLabel("Remove from group")
        }
        switch options.silence {
        case .restrict:
            Button {
                onRestrict(target)
            } label: {
                SwipeActionLabel(title: "Restrict", systemImage: "mic.slash", glyphColor: .warning)
            }
            .tint(.warningSecondary)
            .accessibilityLabel("Restrict")
        case .lift:
            Button {
                Task { await moderator.lift(portrait.userID, firstName: target.firstName) }
            } label: {
                SwipeActionLabel(title: "Lift Restriction", systemImage: "lock.open")
            }
            .tint(.backgroundRow)
            .accessibilityLabel("Lift restriction")
        case nil:
            EmptyView()
        }
    }
}
