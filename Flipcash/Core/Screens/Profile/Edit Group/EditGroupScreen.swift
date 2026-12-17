//
//  EditGroupScreen.swift
//  Flipcash
//

import SwiftUI
import FlipcashCore
import FlipcashUI

/// A group's editor, in Edit Profile's shape: the cover and photo at the top, then a card per field,
/// each opening its own screen that saves on its own.
///
/// Balance Requirements shows only on a public group with a join minimum, the one rule set the
/// server lets a group change. It reads the stored rules, so an edit from anywhere shows here at once.
///
/// A private group the viewer has joined edits only its photo and name: the cover, description and
/// rules stay as the server holds them, since each field saves on its own and nothing here sends them.
struct EditGroupScreen: View {

    let conversationID: ConversationID

    @Environment(ConversationController.self) private var conversationController
    @Environment(SessionContainer.self) private var sessionContainer
    @Environment(RatesController.self) private var ratesController
    @Environment(AppRouter.self) private var router

    @State private var mintNames: [PublicKey: String] = [:]
    @State private var confirmedInviteHost: ConversationID?
    @State private var manageFrom: AppRouter.StackPosition?

    private static let coverHeight: CGFloat = 126
    private static let avatarSize: CGFloat = 68
    /// The Group Info page's own avatar size, so the joined private editor shows the same photo.
    private static let joinedAvatarSize: CGFloat = 88
    /// Frame 1.11's horizontal inset for the joined private editor.
    private static let joinedInset: CGFloat = 20
    private static let cardSpacing: CGFloat = 12

    private var conversation: Conversation? {
        conversationController.conversation(withID: conversationID)
    }

    /// Whether the viewer has joined this private group, which trims the editor to photo and name.
    private var isJoinedPrivate: Bool {
        guard let conversation else { return false }
        return conversation.isPrivate && conversationController.isMember(of: conversation)
    }

    private var inviteCandidate: ConversationID? {
        guard conversation?.canEdit == true,
              conversationController.groupInfoAccess(for: conversationID) == .host else { return nil }
        return conversationID
    }

    /// Nil unless the group's rules can be edited: a public group with a join minimum. A join
    /// minimum can't be added to a group without one, nor a private group given rules.
    private var requirements: GroupBalanceRequirements? {
        guard conversation?.isPrivate == false,
              let requirements = GroupBalanceRequirements(conversation?.rules),
              requirements.join != nil else { return nil }
        return requirements
    }

    var body: some View {
        Background(color: .backgroundMain) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    if isJoinedPrivate {
                        centeredPhoto
                        nameRow
                            .padding(.top, 48)
                        if let id = inviteCandidate, confirmedInviteHost == id {
                            ActionCardRow(
                                icon: Image(systemName: "list.bullet"),
                                title: "Manage Invites",
                                subtitle: "Make more links with an expiry or a use limit",
                                identifier: "edit-group-manage-invites",
                                fill: .fillSubtle
                            ) {
                                guard inviteCandidate == id, manageFrom == nil else { return }
                                manageFrom = router.positionOfTopmost()
                            }
                            .disabled(manageFrom != nil)
                            .task(id: manageFrom) { [manageFrom] in
                                guard let position = manageFrom else { return }
                                let allowed = await conversationController.confirmInviteHost(for: id)
                                guard !Task.isCancelled else { return }
                                self.manageFrom = nil
                                guard allowed, inviteCandidate == id else {
                                    confirmedInviteHost = nil
                                    return
                                }
                                guard router.isTopmost(position) else { return }
                                router.push(.inviteLinks(id))
                            }
                            .onDisappear { manageFrom = nil }
                            .padding(.top, Self.cardSpacing)
                        }
                    } else {
                        cover
                        photo
                        fieldCards
                            .padding(.top, 20)
                        if let requirements {
                            balanceRequirements(requirements)
                                .padding(.top, 28)
                        }
                    }
                }
                .padding(.horizontal, isJoinedPrivate ? Self.joinedInset : ProfileHeaderMetrics.inset)
                // Frame 1.11 puts the joined editor's photo 24pt under the navigation bar.
                .padding(.top, isJoinedPrivate ? 15 : 24)
                .padding(.bottom, 24)
            }
        }
        .navigationTitle("Edit Group")
        .toolbarTitleDisplayMode(.inline)
        // An edit permission the server withdraws while this screen is open leaves the user on a
        // list of things they can no longer save. Unwinding is the honest answer, and matches the
        // gate that put the menu item there in the first place.
        .onChange(of: conversation?.canEdit ?? false) { _, canEdit in
            if !canEdit { router.popTopmost() }
        }
        .task(id: inviteCandidate) { [inviteCandidate] in
            confirmedInviteHost = nil
            guard let id = inviteCandidate, await conversationController.confirmInviteHost(for: id),
                  !Task.isCancelled, self.inviteCandidate == id else { return }
            confirmedInviteHost = id
        }
        .onDisappear { confirmedInviteHost = nil }
        .task(id: conversation?.picture?.thumbnailBlobID) {
            await sessionContainer.profileAvatars.load(.chat(conversationID), picture: conversation?.picture)
        }
        // The mint may be one the user holds nothing of, so the local store can miss and the fetch
        // is what fills it.
        .task(id: requirements?.mints) {
            let session = sessionContainer.session
            var names: [PublicKey: String] = [:]
            for mint in requirements?.mints ?? [] {
                if let stored = session.storedMintMetadata(for: mint) {
                    names[mint] = stored.name
                } else if let fetched = try? await session.fetchMintMetadata(mint: mint).name {
                    names[mint] = fetched
                }
            }
            mintNames = names
        }
    }

    // MARK: - Cover & photo -

    private var cover: some View {
        Button {
            router.push(.editGroupCover(conversationID))
        } label: {
            ProfileCoverBanner(cover: .group(conversationID, picture: conversation?.coverPicture), bannerHeight: Self.coverHeight)
                .clipShape(RoundedRectangle(cornerRadius: Metrics.boxRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("edit-group-cover")
        .overlay(alignment: .topTrailing) {
            Button("Change cover") {
                router.push(.editGroupCover(conversationID))
            }
            .buttonStyle(.plain)
            .modifier(CoverChip())
            .padding(Self.cardSpacing)
            .accessibilityIdentifier("edit-group-change-cover")
        }
    }

    /// The group picture overlapping the cover's bottom edge, with a camera badge and a caption beside it.
    private var photo: some View {
        Button {
            router.push(.editGroupPicture(conversationID))
        } label: {
            HStack(alignment: .bottom, spacing: Self.cardSpacing) {
                ContactAvatarView(
                    id: conversationID.description,
                    displayName: conversation?.title ?? "",
                    imageData: sessionContainer.profileAvatars.data(for: .chat(conversationID)),
                    blurhash: conversation?.picture?.thumbnailBlurhash,
                    size: Self.avatarSize
                )
                .overlay { Circle().strokeBorder(Color.backgroundMain, lineWidth: 5) }
                .overlay(alignment: .bottomTrailing) { cameraBadge }

                Text("Change photo")
                    .font(.appTextSmall)
                    .foregroundStyle(Color.textSecondary)
                    .padding(.bottom, 6)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("edit-group-picture")
        .padding(.top, -Self.avatarSize / 2)
        .padding(.leading, 16)
    }

    /// The joined private editor's photo: centered, with Change Photo beneath it and no badge.
    private var centeredPhoto: some View {
        Button {
            router.push(.editGroupPicture(conversationID))
        } label: {
            VStack(spacing: 18) {
                ContactAvatarView(
                    id: conversationID.description,
                    displayName: conversation?.title ?? "",
                    imageData: sessionContainer.profileAvatars.data(for: .chat(conversationID)),
                    blurhash: conversation?.picture?.thumbnailBlurhash,
                    size: Self.joinedAvatarSize
                )

                Text("Change Photo")
                    .font(.appTextMessage)
                    .foregroundStyle(Color.textMain)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("edit-group-picture")
        .frame(maxWidth: .infinity)
    }

    private var cameraBadge: some View {
        Image.asset(.camera)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .foregroundStyle(Color.textMain)
            .frame(width: 16, height: 16)
            .frame(width: 28, height: 28)
            .background(Circle().fill(Color.action.opacity(0.1)))
            .background(Circle().fill(Color.backgroundMain))
            .offset(x: 6, y: 2)
    }

    // MARK: - Fields -

    private var fieldCards: some View {
        VStack(spacing: Self.cardSpacing) {
            nameCard

            FieldCard(title: "Description", value: nonEmpty(conversation?.description), placeholder: "Add a description", lineLimit: 3) {
                router.push(.editGroupDescription(conversationID))
            }
            .accessibilityIdentifier("edit-group-description")
        }
    }

    private var nameCard: some View {
        FieldCard(title: "Group name", value: nonEmpty(conversation?.title), placeholder: "Add a name") {
            router.push(.editGroupName(conversationID))
        }
        .accessibilityIdentifier("edit-group-name")
    }

    /// The joined private editor's name: a flat Name label over an unboxed 61pt value row, as in
    /// frame 1.11.
    private var nameRow: some View {
        Button {
            router.push(.editGroupName(conversationID))
        } label: {
            VStack(alignment: .leading, spacing: 0) {
                Text("Name")
                    .font(.default(size: 14, weight: .semibold))
                    .foregroundStyle(Color.textSecondary)

                HStack(spacing: 12) {
                    Text(nonEmpty(conversation?.title) ?? "Add a name")
                        .font(.appTextMessage)
                        .foregroundStyle(nonEmpty(conversation?.title) == nil ? Color.textSecondary : Color.textMain)
                        .lineLimit(1)
                        .frame(maxWidth: .infinity, alignment: .leading)

                    Image(systemName: "chevron.right")
                        .font(.default(size: 12, weight: .semibold))
                        .foregroundStyle(Color.textSecondary.opacity(0.6))
                        .frame(width: 16, height: 16)
                }
                .frame(minHeight: 61)
            }
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("edit-group-name")
    }

    // MARK: - Balance requirements -

    private func balanceRequirements(_ requirements: GroupBalanceRequirements) -> some View {
        VStack(alignment: .leading, spacing: 8) {
            Text("Balance Requirements")
                .font(.appTextMedium)
                .foregroundStyle(Color.textMain)

            VStack(spacing: 0) {
                requirementRow("Join", requirements.join, role: .join)
                Divider()
                    .overlay(Color.rowSeparator)
                requirementRow("Chat", requirements.chat, role: .chat)
            }
            .background(Color.backgroundRow, in: RoundedRectangle(cornerRadius: Metrics.boxRadius, style: .continuous))
            // Rounds the first and last rows' press fills to the card.
            .clipShape(RoundedRectangle(cornerRadius: Metrics.boxRadius, style: .continuous))

            Text("People keep their balance. These amounts determine who can join and send messages.")
                .font(.appTextSmall)
                .foregroundStyle(Color.textSecondary)
        }
        .accessibilityIdentifier("edit-group-balance-requirements")
    }

    private func requirementRow(_ title: String, _ requirement: MinimumBalanceRequirement?, role: GroupBalanceRole) -> some View {
        RowPressButton {
            router.push(.editGroupBalanceRequirement(conversationID, role: role))
        } label: {
            HStack {
                Text(title)
                    .font(.appTextMedium)
                    .foregroundStyle(Color.textSecondary)
                Spacer()
                Text(requirement.map { GroupBalanceRequirements.formatted($0, mintName: $0.mints.first.flatMap { mintNames[$0] }, in: ratesController.displayCurrency) } ?? "None")
                    .font(.appTextMedium)
                    .foregroundStyle(Color.textMain)
                Image(systemName: "chevron.right")
                    .font(.appTextSmall)
                    .foregroundStyle(Color.textSecondary)
            }
            .padding(.horizontal, 16)
            .padding(.vertical, 14)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(role == .join ? "edit-group-join-requirement" : "edit-group-chat-requirement")
        .rowPressHighlight(.inline())
    }

    private func nonEmpty(_ string: String?) -> String? {
        guard let string, !string.isEmpty else { return nil }
        return string
    }
}
