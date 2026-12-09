//
//  GroupListMessageRow.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashCore
import FlipcashUI

/// One message a Groups list search found, on the chat row's scaffold: the chat's avatar and name,
/// the message's time, and its author and text with the match set apart.
struct GroupListMessageRow: View {

    /// The message found.
    let hit: ChatSearchMessageHit
    /// The chat the message is in, which names the row.
    let conversation: Conversation
    /// The author and text line, with the match to set apart.
    let snippet: GroupListSearch.Snippet
    /// Opens the chat at the message.
    let onTap: () -> Void

    @Environment(ConversationController.self) private var conversationController
    @Environment(SessionContainer.self) private var sessionContainer
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let title = conversationController.displayName(for: conversation)
        let avatar = conversation.avatar(excluding: conversationController.selfUserID)
        let line = snippet.author.map { "\($0): \(snippet.text)" } ?? snippet.text

        RecipientRowScaffold(
            avatarID: avatarID,
            title: title,
            subtitle: subtitle,
            imageData: sessionContainer.profileAvatars.data(for: avatar.subject),
            blurhash: avatar.picture?.thumbnailBlurhash,
            accessoryPlacement: .titleLine,
            // The bold range moves with each keystroke; a cross-fade there reads as lag.
            animatesSubtitle: false,
            // One line, as the excerpt is cut for: its start leads to the match, its end trails off.
            subtitleLineLimit: 1,
            accessibilityLabel: "\(title), \(line)",
            onTap: onTap
        ) {
            RecipientRowAccessory(timestamp: hit.date, isUnknown: false, unreadMark: .none)
        }
        .accessibilityIdentifier("group-list-search-message")
        .task(id: avatar.subject) {
            await sessionContainer.profileAvatars.load(avatar.subject, picture: avatar.picture)
        }
    }

    /// The same avatar identity the chat's row uses, so both draw the same placeholder colour.
    private var avatarID: String {
        guard conversation.type != .group,
              let userID = conversation.counterpart(excluding: conversationController.selfUserID)?.userID
        else { return conversation.id.description }
        return userID.uuidString
    }

    /// "Author: text", with the author and the matched words in the emphasis weight.
    private var subtitle: AttributedString {
        let emphasis = AppFont.appTextSmall.font(at: dynamicTypeSize)
        let text = GroupListSearchEmphasis.line(snippet.text, match: snippet.match, emphasis: emphasis)
        guard let author = snippet.author else { return text }
        var name = AttributedString("\(author): ")
        name.font = emphasis
        return name + text
    }
}

/// How a search result sets its match apart: the first match in a heavier font than the line around it.
enum GroupListSearchEmphasis {

    /// `text` with `match` in `emphasis`, and the rest in the `Text`'s own font.
    static func line(_ text: String, match: Range<String.Index>?, emphasis: Font) -> AttributedString {
        var line = AttributedString(text)
        if let match, let range = Range(NSRange(match, in: text), in: line) {
            line[range].font = emphasis
        }
        return line
    }
}
