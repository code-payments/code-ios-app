//
//  GroupInfoJoinedPrivate.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashCore
import FlipcashUI

/// A joined private group's info page (node 14847:6754): the group's avatar, name and count, the
/// Mute and Edit buttons, every member in a list that swipes to moderate, and Leave Group last.
///
/// The page holds the list and its rows; the profile screen around it owns the trays, the member
/// sheet and the leave, and passes them in as actions.
struct GroupInfoJoinedPrivatePage: View {

    let conversationID: ConversationID
    let title: String
    /// The roster when it can be read, else the members this device knows of; the host first.
    let portraits: [GroupPortrait]
    let isLeaving: Bool
    /// Space the header leaves above the avatar, under the status and navigation bars.
    let topInset: CGFloat
    let actions: Actions

    /// What the page's controls ask the screen around it to do.
    struct Actions {
        /// Opens the mute duration tray.
        let mute: () -> Void
        /// Opens the group editor.
        let edit: () -> Void
        /// Opens the invite sheet, or the plain share sheet when the viewer may not invite.
        let invite: () -> Void
        /// Opens a member's sheet, or the viewer's own profile.
        let openMember: (GroupPortrait) -> Void
        /// Opens the full Members screen.
        let openRoster: () -> Void
        /// Opens the leave tray.
        let leave: () -> Void
    }

    @Environment(ConversationController.self) private var conversationController
    @Environment(SessionContainer.self) private var sessionContainer
    @Environment(AppRouter.self) private var router
    @Environment(ToastController.self) private var toasts

    @State private var silenceTarget: ModerationTarget?

    private var conversation: Conversation? {
        conversationController.conversation(withID: conversationID)
    }

    private var viewerState: ConversationViewerState? {
        conversation?.viewerState
    }

    private var canModerate: Bool {
        guard let viewerState else { return false }
        return viewerState.canSilence || viewerState.canBan
    }

    private var moderator: MemberModerator {
        MemberModerator(conversationID: conversationID, sessionContainer: sessionContainer, toasts: toasts)
    }

    /// Whether the viewer's own profile has a photo; nil until the profile has loaded.
    private var selfHasPhoto: Bool? {
        sessionContainer.session.profile.map { $0.profilePicture != nil }
    }

    var body: some View {
        // Around the list rather than a row, so a timed restriction drops off the swipe with it.
        TimelineView(.everyMinute) { context in
            list(now: context.date)
        }
        .silenceUserSheet($silenceTarget)
        .task(id: canModerate) {
            guard canModerate else { return }
            await sessionContainer.groupRestrictions.refresh(conversationID)
        }
    }

    private func list(now: Date) -> some View {
        List {
            header
                .plainListRow()

            membersTitle
                .plainListRow()

            // Every member may bring people in; what the sheet offers follows their permission.
            ListRow("Invite People", action: actions.invite) {
                InvitePeopleGlyph()
            } trailing: {
                EmptyView()
            }
            .frame(minHeight: Metrics.rowHeight)
            .accessibilityIdentifier("chat-profile-invite")
            .rowPressHighlight(.listRow(resting: .backgroundMain))
            .plainListRow()

            ForEach(Array(portraits.enumerated()), id: \.element.userID) { index, portrait in
                memberRow(portrait, showsDivider: index < portraits.count - 1)
                    .frame(minHeight: Metrics.rowHeight)
                    .rowPressHighlight(.listRow(resting: .backgroundMain))
                    .swipeActions(edge: .trailing, allowsFullSwipe: false) {
                        swipeActions(for: portrait, now: now)
                    }
                    .plainListRow()
            }

            leaveRow
                .frame(minHeight: Metrics.rowHeight)
                .padding(.top, Metrics.leaveGap)
                .plainListRow()
        }
        .listStyle(.plain)
        .environment(\.defaultMinListRowHeight, 0)
        .scrollContentBackground(.hidden)
        .scrollIndicators(.hidden)
    }

    /// The server's member count while the list shows fewer people than it, else nil.
    nonisolated static func unlistedRosterCount(serverCount: UInt64?, listed: Int) -> UInt64? {
        guard let serverCount, serverCount > UInt64(max(listed, 0)) else { return nil }
        return serverCount
    }

    /// "Members", with an entry to the full screen while some members aren't rows yet.
    private var membersTitle: some View {
        ListSectionTitle("Members")
            .overlay(alignment: .bottomTrailing) {
                if let count = Self.unlistedRosterCount(
                    serverCount: conversation?.rosterSummary.memberCount,
                    listed: portraits.count
                ) {
                    Button(action: actions.openRoster) {
                        HStack(spacing: 4) {
                            Text("\(count)")
                            Image(systemName: "chevron.right")
                                .font(.system(size: 11, weight: .semibold))
                        }
                        .font(.appTextSmall)
                        .foregroundStyle(Color.textSecondary)
                        // A full-size target, grown up and left so the count stays on the title's baseline.
                        .frame(minWidth: Metrics.minTapTarget, minHeight: Metrics.minTapTarget, alignment: .bottomTrailing)
                        .contentShape(Rectangle())
                    }
                    .buttonStyle(.plain)
                    .padding(.trailing, ListRowMetrics.margin)
                    .padding(.bottom, ListRowMetrics.sectionBottom)
                    .accessibilityLabel("See all \(count) members")
                    .accessibilityIdentifier("group-profile-members-count")
                }
            }
    }

    // MARK: - Header -

    private var header: some View {
        VStack(spacing: 0) {
            ContactAvatarView(
                id: conversationID.description,
                displayName: title,
                imageData: sessionContainer.profileAvatars.data(for: .chat(conversationID)),
                blurhash: conversation?.picture?.thumbnailBlurhash,
                size: Metrics.avatarSize
            )
            .accessibilityHidden(true)

            Text(title)
                .font(.appDisplaySmall)
                .foregroundStyle(Color.textMain)
                .multilineTextAlignment(.center)
                .padding(.top, Metrics.avatarToTitle)
                .padding(.horizontal, ListRowMetrics.margin)
                .accessibilityAddTraits(.isHeader)

            if let count = conversation?.rosterSummary.memberCount {
                Text(PrivateGroupCopy.memberCount(count))
                    .font(.appTextSmall)
                    .foregroundStyle(Color.textSecondary)
                    .padding(.top, Metrics.titleToCount)
                    .accessibilityIdentifier("chat-profile-member-count")
            }

            // Drawn once the viewer's state has loaded, so Mute never stands for a state it can't
            // read.
            if viewerState != nil {
                HStack(alignment: .top, spacing: GroupInfoActionButton.Metrics.columnGap) {
                    GroupInfoMuteButton(conversationID: conversationID, onMute: actions.mute)
                    if conversation?.canEdit == true {
                        GroupInfoActionButton(title: "Edit", icon: Image.icon(.pencil2), action: actions.edit)
                            .accessibilityIdentifier("chat-profile-edit")
                    }
                }
                .padding(.top, Metrics.countToActions)
                .transition(.opacity)
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.top, topInset)
        .padding(.bottom, Metrics.actionsToSection)
        .animation(.spring(duration: 0.3, bounce: 0), value: viewerState != nil)
    }

    // MARK: - Members -

    private func memberRow(_ portrait: GroupPortrait, showsDivider: Bool) -> some View {
        let isSelf = portrait.userID == sessionContainer.session.userID
        let badge = GroupInfoMemberBadge(isHost: portrait.isHost, isSelf: isSelf, selfHasPhoto: selfHasPhoto)
        return ListRow(portrait.name, showsDivider: showsDivider) {
            switch badge {
            case .addPhoto:
                router.push(.changeProfilePicture)
            case .host, .you, nil:
                actions.openMember(portrait)
            }
        } leading: {
            ContactAvatarView(
                id: portrait.userID.uuidString,
                displayName: portrait.name,
                imageData: sessionContainer.profileAvatars.data(for: portrait.userID),
                blurhash: portrait.picture?.thumbnailBlurhash,
                size: ListRowMetrics.leadingSlot
            )
        } trailing: {
            if let badge {
                Text(badge.title)
                    .font(.appTextMedium)
                    .foregroundStyle(badge == .addPhoto ? Color.textMain : Color.textSecondary)
                    .lineLimit(1)
            }
        }
        .accessibilityIdentifier("group-info-member-row")
        .task(id: portrait.userID) {
            await sessionContainer.profileAvatars.load(userID: portrait.userID, picture: portrait.picture)
        }
    }

    /// What the member sheet offers for this member, so a swipe and the sheet never disagree.
    @ViewBuilder
    private func swipeActions(for portrait: GroupPortrait, now: Date) -> some View {
        let silence = canModerate ? sessionContainer.groupRestrictions.silence(of: portrait.userID, in: conversationID, at: now) : nil
        let options = MemberModerationOptions.resolve(
            canSilence: viewerState?.canSilence ?? false,
            canBan: viewerState?.canBan ?? false,
            isCreator: conversation?.creator == portrait.userID,
            isSelf: portrait.userID == sessionContainer.session.userID,
            isRestricted: silence != nil
        )
        MemberSwipeActions(
            portrait: portrait,
            options: options,
            target: ModerationTarget(
                conversationID: conversationID,
                userID: portrait.userID,
                firstName: GroupModerationCopy.firstName(of: portrait.name),
                groupName: conversation?.title ?? "this group"
            ),
            moderator: moderator
        ) { target in
            silenceTarget = target
        }
    }

    // MARK: - Leave -

    private var leaveRow: some View {
        ListRow(
            PrivateGroupCopy.leaveAction(isJoinedPrivate: true),
            tone: .destructive,
            showsDivider: false,
            action: actions.leave
        ) {
            ListRowIcon(Image.asset(.logout))
        } trailing: {
            if isLeaving {
                ProgressView()
            }
        }
        .disabled(isLeaving)
        .accessibilityIdentifier("chat-profile-leave")
    }

    // MARK: - Metrics -

    /// The drawn page's spacing (node 15575:895).
    private enum Metrics {
        static let avatarSize: CGFloat = 88
        static let avatarToTitle: CGFloat = 14
        static let titleToCount: CGFloat = 4
        static let countToActions: CGFloat = 36
        /// Space between the actions and the Members title's own top padding.
        static let actionsToSection: CGFloat = 26
        /// The drawn row: 20 above and below a 21pt line, a point taller than `ListRow`'s own.
        static let rowHeight: CGFloat = 61
        /// The smallest tappable size for the Members count.
        static let minTapTarget: CGFloat = 44
        /// Space between the last member and Leave Group.
        static let leaveGap: CGFloat = 20
    }
}

/// Invite People's leading glyph: a plus in a filled circle the size of the row's slot.
private struct InvitePeopleGlyph: View {
    var body: some View {
        Image.system(.plus)
            .font(.system(size: 14, weight: .semibold))
            .frame(width: ListRowMetrics.leadingSlot, height: ListRowMetrics.leadingSlot)
            .background(Color.backgroundRow, in: Circle())
    }
}

private extension View {
    /// A list row drawn edge to edge with no separator or background of the list's own.
    func plainListRow() -> some View {
        listRowInsets(EdgeInsets())
            .listRowSeparator(.hidden)
            .listRowBackground(Color.clear)
    }
}
