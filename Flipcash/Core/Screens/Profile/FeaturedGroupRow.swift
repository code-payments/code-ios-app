//
//  FeaturedGroupRow.swift
//  Flipcash
//

import SwiftUI
import FlipcashCore
import FlipcashUI

/// Shows a public group's picture, title and description or member count in the picker.
struct FeaturedGroupRow<Trailing: View>: View {

    let group: Conversation
    @ViewBuilder let trailing: Trailing

    @Environment(SessionContainer.self) private var sessionContainer

    private var subtitle: String { group.featuredRowSubtitle }

    var body: some View {
        HStack(spacing: 14) {
            ContactAvatarView(
                id: group.id.description,
                displayName: group.groupLinkTitle,
                imageData: sessionContainer.profileAvatars.data(for: .chat(group.id)),
                blurhash: group.picture?.thumbnailBlurhash,
                size: 48
            )
            VStack(alignment: .leading, spacing: 3) {
                Text(group.groupLinkTitle)
                    .font(.appTextMedium)
                    .foregroundStyle(Color.textMain)
                    .lineLimit(1)
                Text(subtitle)
                    .font(.appTextSmall)
                    .foregroundStyle(Color.textSecondary)
                    .lineLimit(2)
            }
            Spacer(minLength: 12)
            trailing
        }
        .task(id: group.picture?.thumbnailBlobID) {
            await sessionContainer.profileAvatars.load(.chat(group.id), picture: group.picture)
        }
    }
}

extension Conversation {
    /// The secondary line of a featured-group row: the group's description, or its member count when it has none.
    var featuredRowSubtitle: String {
        if let description = description?.trimmingCharacters(in: .whitespacesAndNewlines), !description.isEmpty {
            return description
        }
        return rosterSummary.peopleCount
    }

    /// The single VoiceOver label for a featured-group row: title, then subtitle.
    var featuredRowAccessibilityLabel: String {
        "\(groupLinkTitle), \(featuredRowSubtitle)"
    }
}
