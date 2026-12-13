//
//  ArchivedRow.swift
//  Flipcash
//

import SwiftUI
import FlipcashCore
import FlipcashUI

/// The first row under the chips, shown whenever a chat is archived. Its trailing count is the
/// unread archived chats (muted included), in the secondary colour so it does not read as a badge.
struct ArchivedRow: View {

    let count: Int
    let onTap: () -> Void

    /// Set by ``View/recipientRowPressHighlight(isEnabled:)`` on the list row around this one.
    @Environment(\.recipientRowPressHandler) private var pressHandler

    var body: some View {
        Button {
            pressHandler?()
            onTap()
        } label: {
            HStack(spacing: RecipientRowMetrics.avatarGap) {
                // Secondary throughout: a way into a folder, quieter than the chats below it.
                // The glyph's slot is a chat avatar's width, so "Archived" starts where chat titles do.
                Image.icon(.archive)
                    .iconSize(24)
                    .frame(width: RecipientRowMetrics.avatarSize)
                Text("Archived")
                    .font(.appTextMedium)
                Spacer()
                if count > 0 {
                    Text("\(count)")
                        .font(.appTextSmall)
                }
                ListRowChevron()
            }
            .foregroundStyle(Color.textSecondary)
            .padding(.vertical, 6)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .listRowInsets(EdgeInsets(top: 14, leading: 20, bottom: 14, trailing: 20))
        .accessibilityLabel(count > 0 ? "Archived, \(count) unread" : "Archived")
        .accessibilityIdentifier("chat-archived-row")
    }
}

extension ToastController.Toast {
    /// "Chat archived", with an Undo that runs `undo`.
    static func archivedChat(undo: @escaping () -> Void) -> Self {
        archivedChats(count: 1, undo: undo)
    }

    /// "Chat archived" for one chat, "%d chats archived" for more, with one Undo that runs `undo`.
    static func archivedChats(count: Int, undo: @escaping () -> Void) -> Self {
        .init(
            archivedChatsTitle(count: count),
            systemImage: "archivebox",
            action: .init("Undo", accessibilityIdentifier: "chat-archive-undo", handler: undo)
        )
    }

    /// The archive toast's text for `count` chats.
    static func archivedChatsTitle(count: Int) -> String {
        count == 1 ? "Chat archived" : "\(count) chats archived"
    }
}
