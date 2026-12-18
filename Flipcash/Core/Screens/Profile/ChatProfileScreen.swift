//
//  ChatProfileScreen.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import UIKit
import FlipcashCore
import FlipcashUI
import FlipcashStore

/// A group chat's own profile: a public group's cover-colored page with its requirements and
/// pulse, or a private group's shared profile header with its members, and one pinned button that
/// opens the chat.
///
/// Reached by tapping the chat's head card or its navigation title, the way a DM's title opens the
/// counterpart's profile. The actions a member has over the group sit in the ⋯ menu, and Leave
/// Chat ends the scroll. Opened from the chat, there is no pinned button, since the chat is one
/// back away.
struct ChatProfileScreen: View {

    let conversationID: ConversationID
    let origin: ChatProfileOrigin

    @Environment(ConversationController.self) private var conversationController
    @Environment(SessionContainer.self) private var sessionContainer
    @Environment(RatesController.self) private var ratesController
    @Environment(AppRouter.self) private var router
    @Environment(ToastController.self) private var toasts

    @State private var isInviting = false
    @State private var joinedInvite: GroupInfoInvite?
    @State private var isPickingMuteDuration = false
    @State private var isReporting = false
    @State private var isShowingE2ee = false
    @State private var groupLeave = GroupLeave()
    @State private var isRequesting = false
    @State private var hostName: String?
    @State private var dialogItem: DialogItem?
    @State private var isListingChatters = false
    /// The chatter picked in the chatter list, whose profile opens once the list's tray has gone.
    @State private var pickedChatter: UserID?
    @State private var chatters: [SampledChatter] = []
    @State private var memberTrayTarget: MemberTrayTarget?
    @State private var senders: [UserID] = []
    @State private var mintMetadata: [PublicKey: StoredMintMetadata] = [:]
    @State private var mintNamesTimedOut = false
    @State private var scrollFit = ProfileScrollFit()
    /// The leave the joined private page's tray is asking about, read when the tray opened.
    @State private var leavePrompt: GroupLeave.Context?
    @State private var isConfirmingLeave = false
    /// The leave the tray confirmed, started once the tray has gone.
    @State private var confirmedLeave: GroupLeave.Context?

    private var session: Session { sessionContainer.session }

    private var conversation: Conversation? {
        conversationController.conversation(withID: conversationID)
    }

    private var title: String {
        conversation.map { conversationController.displayName(for: $0) } ?? ""
    }

    /// Whether the viewer belongs to this group. Read from the roster rather than the gate:
    /// satisfying the balance rule is not membership. A leave confirmed from the joined private
    /// page holds it true until the landing, because the controller drops membership before the
    /// leave call returns.
    private var isMember: Bool {
        guard let conversation, conversation.type == .group else { return false }
        return conversationController.isMember(of: conversation) || groupLeave.holdsJoinedLayout
    }

    private var isLeaving: Bool {
        groupLeave.isLeaving
    }

    /// Reads ``Conversation/canEdit``, the server's answer, and nothing beside it. Membership and
    /// creator identity are deliberately not consulted; see that property.
    private var canEdit: Bool {
        conversation?.canEdit ?? false
    }

    private var isPrivate: Bool {
        conversation?.isPrivate ?? false
    }

    /// Who the page is drawn for. The Join Requests card and the ⋯ menu both read it, so they
    /// change in the same update.
    private var audience: GroupInfoAudience {
        GroupInfoAudience(
            isPrivate: isPrivate,
            isMember: isMember,
            joinRequestCount: joinRequestCount,
            canModerate: canModerate
        )
    }

    /// A private group's roster as portraits, the host first; empty until the roster is read.
    private var rosterPortraits: [GroupPortrait] {
        let creator = conversation?.creator
        return sessionContainer.groupRosters.members(for: conversationID, creator: creator)
            .compactMap { GroupPortrait($0, creator: creator) }
    }

    /// The roster when it can be read, else the members this device knows of from the chat.
    private var memberPortraits: [GroupPortrait] {
        let roster = rosterPortraits
        guard roster.isEmpty else { return roster }
        return GroupPortrait.known(
            creator: conversation?.creator,
            selfID: conversationController.selfUserID,
            senders: senders,
            members: sessionContainer.knownAuthors.snapshot.membersByUserID
        )
    }

    /// Whether the viewer sees the requester's layout: a private group they don't belong to, whose
    /// chat they can't open without the key the host hands over on approval.
    private var isRequester: Bool {
        isPrivate && !isMember
    }

    /// When the viewer asked to join, while that request is outstanding.
    private var requestedAt: Date? {
        sessionContainer.lobbyRequests.requestedAt(conversationID)
    }

    private var requirements: GroupBalanceRequirements? {
        GroupBalanceRequirements(conversation?.rules)
    }

    /// Every mint the card and the button name, deduplicated.
    private var namedMints: [PublicKey] {
        var mints: [PublicKey] = []
        let candidates = [requirements?.join?.mints.first, requirements?.chat?.mints.first]
        for mint in candidates.compactMap({ $0 }) where !mints.contains(mint) {
            mints.append(mint)
        }
        return mints
    }

    /// Whether the requirements can be stated: every token they name is known, so "$10" never turns
    /// into "$10 of NYC" in front of the viewer. A token that won't resolve stops holding them back
    /// after a moment.
    private var requirementsNamed: Bool {
        mintNamesTimedOut || namedMints.allSatisfy { $0 == .usdf || mintMetadata[$0] != nil }
    }

    /// "$10 of NYC", or the bare amount for a dollar-token or any-holding rule: the dollar amount
    /// already states it, the way the gate panel words it. The amount is restated in the display
    /// currency.
    private func holding(_ amount: FiatAmount, mint: PublicKey?) -> String {
        let formatted = ratesController.displayCurrency.amount(amount).formattedDroppingZeroFraction()
        guard let mint, mint != .usdf, let name = mintMetadata[mint]?.name else { return formatted }
        return "\(formatted) of \(name)"
    }

    // MARK: - Body -

    var body: some View {
        screen
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                overflowMenu
            }
        }
        .dialog(item: $dialogItem)
        .memberTray($memberTrayTarget)
        .invitePeople(
            conversationID,
            canInvite: !audience.isJoinedPrivate && conversation?.canInvite == true,
            isPresented: $isInviting,
            onManageInvites: { router.push(.inviteLinks(conversationID)) }
        ) { chatID in
            router.openSharedChat(chatID)
        }
        .sheet(item: $joinedInvite) { invite in
            ShareToChatsSheet(
                subject: .groupInfo(invite),
                isPresented: Binding { joinedInvite === invite } set: { if !$0 { joinedInvite = nil } },
                onInvited: { _ in }
            )
            .task {
                await invite.resolve()
                await invite.expireLink()
            }
            .onChange(of: invite.hasAccess) { _, allowed in
                if !allowed { joinedInvite = nil }
            }
        }
        .tray(isPresented: $isPickingMuteDuration) {
            MuteChatSheet(conversationID: conversationID, isPresented: $isPickingMuteDuration)
        }
        .tray(isPresented: $isShowingE2ee) {
            E2eeLearnMoreSheet(kind: isPrivate ? .privateGroup : .group, isPresented: $isShowingE2ee)
        }
        .tray(isPresented: $isConfirmingLeave, isDismissable: false, onDismiss: startConfirmedLeave) {
            leaveTray
        }
        .tray(isPresented: $isListingChatters, onDismiss: openPickedChatter) {
            ChattersTray(chatters: chatters) { userID in
                pickedChatter = userID
                isListingChatters = false
            }
        }
        .fullScreenCover(isPresented: $isReporting) {
            NavigationStack {
                ReportFlowScreen(target: .chat(conversationID))
            }
        }
        .task {
            // A favorite group can be one the user isn't in, which the feed doesn't hold.
            // Hydration goes first: the cover and permission refreshes skip a chat that isn't stored.
            let conversation = await conversationController.hydratedConversation(withID: conversationID)
            async let avatar: Void = sessionContainer.profileAvatars.load(.chat(conversationID), picture: conversation?.picture)
            async let cover: Void = conversationController.fillCoverPicture(for: conversationID)
            async let permissions: Void = conversationController.refreshViewerPermissions(for: conversationID)
            _ = await (avatar, cover, permissions)
        }
        // No push says a request was decided, so every visit asks. Keyed on membership so an
        // admission that lands while the profile is open stops the asking.
        .task(id: isRequester) {
            guard isRequester else { return }
            if let fresh = await conversationController.refreshRequestedGroup(conversationID) {
                sessionContainer.lobbyRequests.reconcile(with: fresh)
            }
        }
        .task(id: requestedAt != nil ? conversation?.creator : nil) {
            guard requestedAt != nil, let creator = conversation?.creator else { return }
            hostName = try? await sessionContainer.flipClient.fetchProfile(
                userID: creator,
                owner: session.ownerKeyPair
            ).displayName
        }
        // Waits for the conversation to land before asking: a private group's sample is denied.
        .task(id: conversation.map { $0.isPrivate && $0.creator == conversationController.selfUserID }) {
            guard let conversation, conversation.isPrivate, conversation.creator == conversationController.selfUserID else { return }
            await sessionContainer.hostedLobbies.refresh(conversationID)
        }
        // A private group's members read its roster in place of the denied sample.
        .task(id: isPrivate && isMember) {
            guard isPrivate, isMember else { return }
            await sessionContainer.groupRosters.refresh(conversationID)
        }
        // GetRoster is off server-side and SampleChatters refuses private groups, so the grid falls
        // back to the people this device has seen post.
        .task(id: isPrivate && isMember) {
            guard isPrivate, isMember else { return }
            senders = conversationController.senderIDs(in: conversationID)
            let creator = conversation?.creator.map { [$0] } ?? []
            await sessionContainer.knownAuthors.resolve(creator + [conversationController.selfUserID] + senders)
        }
        .task(id: conversation.map { $0.isPrivate } ) {
            guard let conversation, !conversation.isPrivate else { return }
            await loadChatters()
        }
        // Name the requirements in the token they ask for. The mint may be one the user holds
        // nothing of, so the local store can miss and the fetch is what fills it.
        .task(id: namedMints) {
            var metadata: [PublicKey: StoredMintMetadata] = [:]
            for mint in namedMints {
                if let stored = session.storedMintMetadata(for: mint) {
                    metadata[mint] = stored
                } else if let fetched = try? await session.fetchMintMetadata(mint: mint) {
                    metadata[mint] = fetched
                }
            }
            mintMetadata = metadata
        }
        .task(id: namedMints) {
            mintNamesTimedOut = false
            try? await Task.sleep(for: .seconds(1.5))
            guard !Task.isCancelled else { return }
            mintNamesTimedOut = true
        }
    }

    /// A public group gets its cover-colored page; a private group keeps the shared profile layout.
    /// A group not yet loaded gets a plain page, so neither layout draws and then swaps.
    @ViewBuilder
    private var screen: some View {
        if let conversation {
            if audience.isJoinedPrivate {
                joinedPrivateScreen
            } else if conversation.isPrivate {
                privateScreen
            } else {
                publicScreen
            }
        } else {
            Background(color: .backgroundMain) {
                Color.clear
            }
        }
    }

    /// A joined private group's info page: avatar, name and count, Mute and Edit, the members and
    /// Leave Group (node 14847:6754).
    private var joinedPrivateScreen: some View {
        Background(color: .backgroundMain) {
            GeometryReader { proxy in
                GroupInfoJoinedPrivatePage(
                    conversationID: conversationID,
                    title: title,
                    portraits: memberPortraits,
                    isLeaving: isLeaving,
                    topInset: max(proxy.safeAreaInsets.top - JoinedPrivateMetrics.avatarUnderBar, 0),
                    actions: GroupInfoJoinedPrivatePage.Actions(
                        mute: { isPickingMuteDuration = true },
                        edit: { router.push(.editGroup(conversationID)) },
                        invite: openJoinedInvite,
                        openMember: { openMember($0.userID, portrait: $0) },
                        leave: openLeavePrompt
                    )
                )
                .profilePinnedBackdropClearance(isActive: origin != .chat)
                .profileScrollFit($scrollFit)
                // The avatar sits between the bar's buttons, so the list runs under the bar.
                .ignoresSafeArea(edges: .top)
                // Clear over the avatar at rest; the blur comes in once the list scrolls under it.
                .hidesTopScrollEdge(untilOffset: JoinedPrivateMetrics.edgeOffset)
                .hidesBottomScrollEdge(origin == .chat && !scrollFit.fadesBottom)
            }
        }
        .scrollEdgeBar(.bottom) {
            pinnedActions
                .toastClearance(toasts)
        }
    }

    /// Where the joined private page's header sits against the bars (node 15575:895).
    private enum JoinedPrivateMetrics {
        /// How far the avatar's top rises above the bottom of the top safe area, into the bar.
        static let avatarUnderBar: CGFloat = 59
        /// How far the list scrolls before the top edge blurs.
        static let edgeOffset: CGFloat = 8
    }

    /// The shared profile layout, drawn for a private group the viewer hasn't joined.
    private var privateScreen: some View {
        Background(color: .backgroundMain) {
            ScrollView {
                VStack(spacing: 0) {
                    ProfileHeaderView(
                        cover: .group(conversationID, picture: conversation?.coverPicture),
                        title: title,
                        subtitle: nil,
                        bodyText: audience.showsDescription ? conversation?.description : nil,
                        avatar: {
                            ProfileHeaderAvatar(
                                id: conversationID.description,
                                displayName: title,
                                imageData: sessionContainer.profileAvatars.data(for: .chat(conversationID)),
                                blurhash: conversation?.picture?.thumbnailBlurhash
                            )
                        },
                        bannerControls: { EmptyView() },
                        // On the cover rather than in the action row: a timed mute's label is
                        // wide enough to wrap Edit Group and push Share off the screen.
                        coverAccessory: {
                            if isMember {
                                ChatMuteStatusLabel(conversationID: conversationID, reservesSpace: false)
                            }
                        },
                        rowActions: {
                            if canEdit {
                                ProfileEditCapsule(title: "Edit Group") {
                                    router.push(.editGroup(conversationID))
                                }
                                .accessibilityIdentifier("chat-profile-edit")
                            }
                            shareButton
                        },
                        underSubtitle: { EmptyView() }
                    )

                    if isPrivate {
                        privateSummary
                            .padding(.top, 16)
                    }

                    if audience.showsJoinRequestsCard {
                        joinRequestsCard
                            .padding(.top, 24)
                    }

                    if isPrivate, isMember, !memberPortraits.isEmpty {
                        GroupChattingGrid(
                            title: "Members",
                            portraits: Array(memberPortraits.prefix(GroupChattingGrid.memberLimit)),
                            count: conversation?.rosterSummary.memberCount,
                            onCount: rosterPortraits.isEmpty ? nil : { router.push(.groupMembers(conversationID)) }
                        ) { userID in
                            openMember(userID, portrait: memberPortraits.first { $0.userID == userID })
                        }
                        .padding(.top, 24)
                    }

                    if GroupChattingGrid.isVisible(isPrivate: isPrivate, chatters: chatters) {
                        GroupChattingGrid(chatters: chatters) { userID in
                            openMember(userID, portrait: chatters.first { $0.userID == userID }.map(GroupPortrait.init))
                        }
                        .padding(.top, 24)
                    }

                    // The token-name wait sits behind the same gate, so the joined page never
                    // holds for it.
                    if audience.showsRequirements, let requirements, requirementsNamed {
                        balanceRequirements(requirements)
                            .padding(.top, 24)
                    }

                    if endsWithLeaveButton {
                        // Holds the leave button at the bottom of the screen when the content is short.
                        Spacer(minLength: 24)
                        leaveButton
                            .padding(.horizontal, ProfileHeaderMetrics.inset)
                    }
                }
                .frame(minHeight: max(scrollFit.visibleHeight - contentBottomPadding, 0), alignment: .top)
                .padding(.bottom, contentBottomPadding)
            }
            .profilePinnedBackdropClearance(isActive: origin != .chat)
            .profileScrollFit($scrollFit)
            .scrollIndicators(.hidden)
            // The banner runs under the status bar.
            .ignoresSafeArea(edges: .top)
            // The blur only belongs once the banner has scrolled up under the bar.
            .hidesTopScrollEdge(untilOffset: ProfileCoverBanner<EmptyView>.height / 2)
            // The leave button ends the scroll under the empty bar, so the edge blur lifts at the end.
            .hidesBottomScrollEdge(origin == .chat && !scrollFit.fadesBottom)
            .profileCoverBar(hasPhoto: conversation?.coverPicture != nil)
        }
        .scrollEdgeBar(.bottom) {
            pinnedActions
                .toastClearance(toasts)
        }
    }

    // MARK: - Public -

    /// A public group's profile: the cover melting into a page of its own color. The colors come
    /// from the best image there is (see ``PublicGroupBleedSource``).
    private var publicScreen: some View {
        let source = PublicGroupBleedSource(
            conversation: conversation,
            coverData: sessionContainer.profileAvatars.data(for: .groupCover(conversationID)),
            avatarData: sessionContainer.profileAvatars.data(for: .chat(conversationID))
        )
        return PublicGroupProfileView(
            content: publicContent(cover: source?.kind == .cover ? source?.image : nil),
            hasPinned: showsPublicCTA,
            portraitData: { sessionContainer.profileAvatars.data(for: $0) },
            loadPortrait: { portrait in
                await sessionContainer.profileAvatars.load(userID: portrait.userID, picture: portrait.picture)
            },
            onSelectPerson: { userID in
                openMember(userID, portrait: chatters.first { $0.userID == userID }.map(GroupPortrait.init))
            },
            onSeeChatters: {
                isListingChatters = true
            },
            onToken: { token in
                Analytics.tokenInfoOpened(from: .openedFromChat, mint: token.mint)
                router.push(.currencyInfo(token.mint))
            },
            accessory: {
                if isMember {
                    ChatMuteStatusLabel(conversationID: conversationID, reservesSpace: false)
                }
            },
            actions: {
                if canEdit {
                    Button("Edit Group") {
                        router.push(.editGroup(conversationID))
                    }
                    .buttonStyle(PublicGroupOutlineButtonStyle())
                    .accessibilityIdentifier("chat-profile-edit")
                }
                Button("Share") {
                    openInvite()
                }
                .buttonStyle(PublicGroupOutlineButtonStyle())
                .accessibilityLabel("Share group")
                .accessibilityInputLabels(["Share"])
                .accessibilityIdentifier("chat-profile-share")
            },
            hasFooter: isMember,
            footer: {
                if isMember {
                    publicLeaveButton
                }
            },
            pinned: {
                publicPinnedActions
                    .toastClearance(toasts)
            }
        )
        .bleedPalette(key: source?.key, image: source?.image, settings: PublicGroupLook.settings)
        .task(id: conversation?.coverPicture?.blobID) {
            await sessionContainer.profileAvatars.load(.groupCover(conversationID), picture: conversation?.coverPicture)
        }
    }

    /// Leave Chat, closing a public group's stack.
    private var publicLeaveButton: some View {
        Button {
            openLeavePrompt()
        } label: {
            ButtonStateLabel("Leave Chat", state: isLeaving ? .loading : .normal)
        }
        .buttonStyle(PublicGroupClosingButtonStyle())
        .disabled(isLeaving)
        .accessibilityIdentifier("chat-profile-leave")
    }

    private func publicContent(cover: UIImage?) -> PublicGroupProfileContent {
        // Drawn at once: the amounts never name a token, and each tile holds its token's place
        // until the name lands.
        let tiles = requirements.map {
            PublicGroupRequirementTile.tiles(for: $0, metadata: mintMetadata, display: ratesController.displayCurrency)
        } ?? []
        return PublicGroupProfileContent(
            id: conversationID.description,
            title: title,
            memberCount: conversation?.rosterSummary.memberCount,
            description: conversation?.description,
            avatarImageData: sessionContainer.profileAvatars.data(for: .chat(conversationID)),
            avatarBlurhash: conversation?.picture?.thumbnailBlurhash,
            cover: cover,
            requirements: tiles,
            namingTokens: requirements.map { namingTokens(tiles, in: $0) } ?? [],
            yourBalance: requirements.flatMap { yourBalance(in: $0) },
            pulse: chatters.isEmpty ? nil : PublicGroupPulse(chatters: chatters, now: .now),
            host: chatters.first(where: \.isCreator).map(GroupPortrait.init)
        )
    }

    /// The tiles whose token is still being looked up: a mint other than the dollar token with no
    /// name yet, until the lookup gives up.
    private func namingTokens(
        _ tiles: [PublicGroupRequirementTile],
        in requirements: GroupBalanceRequirements
    ) -> Set<PublicGroupRequirementTile.Purpose> {
        guard !mintNamesTimedOut else { return [] }
        var naming: Set<PublicGroupRequirementTile.Purpose> = []
        for tile in tiles {
            let rule: MinimumBalanceRequirement?
            switch tile.purpose {
            case .joinAndChat, .join: rule = requirements.join
            case .chat:               rule = requirements.chat
            }
            if let mint = rule?.mints.first, mint != .usdf, mintMetadata[mint] == nil {
                naming.insert(tile.purpose)
            }
        }
        return naming
    }

    /// Whether the pinned Open Chat button shows: not from the chat itself, where the chat is one
    /// back away.
    private var showsPublicCTA: Bool {
        origin != .chat && conversation != nil
    }

    @ViewBuilder
    private var publicPinnedActions: some View {
        if showsPublicCTA {
            Button("Open Chat") { showChat() }
                .buttonStyle(PublicGroupCapsuleButtonStyle())
                .accessibilityIdentifier("group-profile-cta")
                .padding(.horizontal, PublicGroupCapsuleButtonStyle.sideInset)
                .padding(.top, 12)
                .padding(.bottom, 8)
        }
    }

    // MARK: - Chatting -

    /// Opens the member picked in the chatter list once its tray has gone, so the member tray (or,
    /// for the viewer's own face, the profile push) lands on this screen rather than under the tray.
    private func openPickedChatter() {
        guard let userID = pickedChatter else { return }
        pickedChatter = nil
        openMember(userID, portrait: chatters.first { $0.userID == userID }.map(GroupPortrait.init))
    }

    /// Best effort: a sample that fails to load leaves the section hidden, as an empty one does.
    private func loadChatters() async {
        do {
            chatters = try await sessionContainer.flipClient.sampleChatters(
                owner: session.ownerKeyPair,
                conversationID: conversationID
            ).chatters
        } catch {
            chatters = []
        }
    }

    // MARK: - Join Requests -

    /// Pending requests to join, shown only to this private group's host.
    private var joinRequestCount: Int {
        guard isPrivate, conversation?.creator == conversationController.selfUserID else { return 0 }
        return sessionContainer.hostedLobbies.requests(for: conversationID).count
    }

    private var joinRequestsCard: some View {
        Button {
            router.push(.joinRequests(conversationID))
        } label: {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 2) {
                    Text("Join Requests")
                        .font(.appTextMedium)
                        .foregroundStyle(Color.textMain)
                    Text(PrivateGroupCopy.waiting(count: joinRequestCount))
                        .font(.appTextSmall)
                        .foregroundStyle(Color.textSecondary)
                }
                Spacer()
                Text("\(joinRequestCount)")
                    .font(.appTextHeading)
                    .foregroundStyle(Color.textMain)
                    .padding(.horizontal, 6)
                    .frame(minWidth: 22, minHeight: 22)
                    .background(Color.textSecondary.opacity(0.3), in: .capsule)
                Image(systemName: "chevron.right")
                    .font(.appTextSmall)
                    .foregroundStyle(Color.textSecondary)
            }
            .padding(.horizontal, 16)
            .frame(height: 64)
            .background(Color.backgroundRow, in: RoundedRectangle(cornerRadius: Metrics.boxRadius, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .padding(.horizontal, ProfileHeaderMetrics.inset)
        .accessibilityIdentifier("group-profile-join-requests")
    }

    // MARK: - Balance Requirements -

    private func balanceRequirements(_ requirements: GroupBalanceRequirements) -> some View {
        VStack(alignment: .leading, spacing: 16) {
            Text("Balance Requirements")
                .font(.appTextLarge)
                .foregroundStyle(Color.textMain)
                .accessibilityAddTraits(.isHeader)

            let token = requirements.soleToken.flatMap { mintMetadata[$0] }
            VStack(spacing: 0) {
                if let token {
                    tokenRow(token)
                    Color.rowSeparator
                        .frame(height: 1)
                }
                requirementRow("Join", requirements.join, namesToken: token == nil, identifier: "group-profile-join-minimum")
                Color.rowSeparator
                    .frame(height: 1)
                requirementRow("Chat", requirements.chat, namesToken: token == nil, identifier: "group-profile-chat-minimum")
            }
            .background(Color.backgroundRow, in: RoundedRectangle(cornerRadius: Metrics.boxRadius, style: .continuous))
            // Rounds the token row's press fill to the card.
            .clipShape(RoundedRectangle(cornerRadius: Metrics.boxRadius, style: .continuous))

            if let yourBalance = yourBalance(in: requirements) {
                HStack {
                    Text("Your Balance")
                    Spacer()
                    Text(yourBalance)
                }
                .font(.appTextSmall)
                .foregroundStyle(Color.textSecondary)
                .padding(.horizontal, 16)
                .accessibilityElement(children: .combine)
                .accessibilityIdentifier("group-profile-your-balance")
            }
        }
        .padding(.horizontal, ProfileHeaderMetrics.inset)
    }

    /// The chat's one token, opening its info page. The rows below then state bare amounts.
    private func tokenRow(_ token: StoredMintMetadata) -> some View {
        RowPressButton {
            Analytics.tokenInfoOpened(from: .openedFromChat, mint: token.mint)
            router.push(.currencyInfo(token.mint))
        } label: {
            HStack {
                Text("Community Currency")
                    .font(.appTextSmall)
                    .foregroundStyle(Color.textSecondary)
                Spacer()
                TokenIconWithName(url: token.imageURL, monogramID: token.mint.base58, name: token.name, iconSize: 24)
                Image(systemName: "chevron.right")
                    .font(.appTextSmall)
                    .foregroundStyle(Color.textSecondary)
            }
            .padding(.horizontal, 16)
            .frame(height: 56)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityIdentifier("group-profile-token")
        .rowPressHighlight(.inline())
    }

    private func requirementRow(_ label: String, _ requirement: MinimumBalanceRequirement?, namesToken: Bool, identifier: String) -> some View {
        HStack {
            Text(label)
                .font(.appTextSmall)
                .foregroundStyle(Color.textSecondary)
            Spacer()
            Text(requirement.map { holding($0.amount, mint: namesToken ? $0.mints.first : nil) } ?? "None")
                .font(.appTextMedium)
                .foregroundStyle(Color.textMain)
        }
        .padding(.horizontal, 16)
        .frame(height: 56)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }

    /// What the viewer holds toward the rule, in the rule's token: the join rule when there is
    /// one, else the chat rule.
    private func yourBalance(in requirements: GroupBalanceRequirements) -> String? {
        guard let rule = requirements.join ?? requirements.chat else { return nil }
        let mint = rule.mints.first
        let held = heldBalance(in: mint, session: session).roundedToSmallestUnit()
        return holding(held, mint: mint)
    }

    /// Whether the leave button ends the scroll content: whenever the viewer is a member.
    private var endsWithLeaveButton: Bool {
        isMember
    }

    /// Space under the scroll content.
    private var contentBottomPadding: CGFloat {
        endsWithLeaveButton ? 8 : 24
    }

    // MARK: - Pinned -

    @ViewBuilder
    private var pinnedActions: some View {
        // Opened from the chat, the chat is one back away, so the bar is empty and fades out
        // content that scrolls under the home indicator.
        if origin == .chat {
            Color.clear
                .frame(height: 0)
                .profileBarlessFade(isActive: scrollFit.fadesBottom)
        } else if conversation != nil, isRequester {
            requestActions
                .padding(.horizontal, ProfileHeaderMetrics.inset)
                .padding(.top, 12)
                .padding(.bottom, 8)
        } else if conversation != nil {
            openChatButton
                .padding(.horizontal, ProfileHeaderMetrics.inset)
                .padding(.top, 12)
                .padding(.bottom, 8)
        }
    }

    /// Joining and buying in happen in the chat's own gate, so the profile only ever opens it.
    private var openChatButton: some View {
        Button("Open Chat") { showChat() }
            .buttonStyle(.filled)
            .accessibilityIdentifier("group-profile-cta")
    }

    /// Returns to the chat when it sits underneath, otherwise pushes it over this profile.
    private func showChat() {
        switch origin {
        case .chat:
            router.popTopmost()
        case .featuredGroup, .link:
            router.push(.tipConversation(conversationID))
        }
    }

    // MARK: - Private -

    private var privateSummary: some View {
        VStack(alignment: .leading, spacing: 2) {
            Label {
                Text(PrivateGroupCopy.summary(memberCount: conversation?.rosterSummary.memberCount ?? 0))
            } icon: {
                Image.icon(.lock)
                    .iconSize(14)
            }
            .labelStyle(.titleAndIcon)
            Text("The host approves who joins")
        }
        .font(.appTextSmall)
        .foregroundStyle(Color.textSecondary)
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(.horizontal, ProfileHeaderMetrics.inset)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("chat-profile-private-summary")
    }

    @ViewBuilder
    private var requestActions: some View {
        if let requestedAt {
            VStack(spacing: 16) {
                VStack(spacing: 4) {
                    Text(PrivateGroupCopy.awaitingApproval(hostName: hostName))
                    TimelineView(.everyMinute) { context in
                        Text(PrivateGroupCopy.pendingTitle(requestedAt: requestedAt, now: context.date))
                            .accessibilityIdentifier("group-profile-request-pending")
                    }
                }
                .font(.appTextSmall)
                .foregroundStyle(Color.textSecondary)
                .multilineTextAlignment(.center)
                Button {
                    Task { await cancelRequest() }
                } label: {
                    ButtonStateLabel("Cancel Request", state: isRequesting ? .loading : .normal)
                }
                .buttonStyle(.subtle)
                .disabled(isRequesting)
                .accessibilityIdentifier("group-profile-cancel-request")
            }
        } else {
            Button {
                Task { await requestToJoin() }
            } label: {
                ButtonStateLabel("Request to Join", state: isRequesting ? .loading : .normal)
            }
            .buttonStyle(.filled)
            .disabled(isRequesting)
            .accessibilityIdentifier("group-profile-request")
        }
    }

    private func requestToJoin() async {
        isRequesting = true
        defer { isRequesting = false }
        do {
            switch try await sessionContainer.lobbyRequests.request(conversationID) {
            case .requested:
                break
            case .alreadyMember:
                if let fresh = await conversationController.refreshRequestedGroup(conversationID) {
                    sessionContainer.lobbyRequests.reconcile(with: fresh)
                }
            }
        } catch let error as LobbyRequests.RequestError {
            dialogItem = .info(
                title: error == .banned ? GroupModerationCopy.bannedTitle : PrivateGroupCopy.unavailableTitle(groupName: title),
                subtitle: error == .banned ? GroupModerationCopy.bannedSubtitle(groupName: title) : error.explanation
            ) {
                DialogAction.okay(kind: .standard)
            }
        } catch {
            session.dialogItem = .error(
                title: "Something Went Wrong",
                subtitle: "We were unable to send your request. Please try again"
            )
            ErrorReporting.captureError(error, reason: "Failed to request to join a private group")
        }
    }

    private func cancelRequest() async {
        isRequesting = true
        defer { isRequesting = false }
        do {
            try await sessionContainer.lobbyRequests.cancel(conversationID)
        } catch {
            session.dialogItem = .error(
                title: "Something Went Wrong",
                subtitle: "We were unable to cancel your request. Please try again"
            )
            ErrorReporting.captureError(error, reason: "Failed to cancel a private group request")
        }
    }

    // MARK: - Share -

    private var shareButton: some View {
        ProfileActionCircle(image: Image.icon(.shareOs)) {
            openInvite()
        }
        .accessibilityLabel("Share group")
        .accessibilityIdentifier("chat-profile-share")
    }

    private func openJoinedInvite() {
        let controller = conversationController
        let id = conversationID
        guard let chat = controller.conversation(withID: id), chat.isPrivate, controller.isMember(of: chat) else { return }
        recordInviteOpened()
        joinedInvite = GroupInfoInvite(
            links: sessionContainer.groupInviteLinks.links(for: id),
            access: { controller.groupInfoAccess(for: id) },
            confirmHost: { await controller.confirmInviteHost(for: id) }
        )
    }

    private func openInvite() {
        recordInviteOpened()
        isInviting = true
    }

    private func recordInviteOpened() {
        Analytics.groupInviteSheetOpened(
            source: .profile,
            memberCount: conversation?.rosterSummary.memberCount ?? 0
        )
    }

    /// A portrait opens the member tray; the viewer's own still opens their profile.
    private func openMember(_ userID: UserID, portrait: GroupPortrait?) {
        switch MemberTapRoute.resolve(userID: userID, viewerID: conversationController.selfUserID, groupID: conversationID, portrait: portrait) {
        case .tray(let target):
            memberTrayTarget = target
        case .profile:
            router.push(.userProfile(userID, origin: .groupMember(conversationID)))
        }
    }

    // MARK: - Overflow -

    /// Whether the viewer may silence or ban in this group, which is what opens the Moderation row.
    private var canModerate: Bool {
        guard let state = conversation?.viewerState else { return false }
        return state.canSilence || state.canBan
    }

    /// The Encryption item's glyph: outlined on the joined private page, as node 15577:1321 draws it.
    private var encryptionSymbol: String {
        guard isPrivate else { return "lock.open" }
        return audience.isJoinedPrivate ? "lock" : "lock.fill"
    }

    private var overflowMenu: some View {
        Menu {
            ForEach(audience.menuItems, id: \.self) { item in
                overflowItem(item)
            }
        } label: {
            Image.system(.ellipsis)
                .renderingMode(.template)
        }
        .accessibilityLabel("More")
        .accessibilityIdentifier("chat-profile-overflow")
    }

    @ViewBuilder
    private func overflowItem(_ item: GroupInfoMenuItem) -> some View {
        switch item {
        case .joinRequests(let count):
            Button {
                router.push(.joinRequests(conversationID))
            } label: {
                // A menu draws a label's second text as the row's subtitle.
                Text("Join Requests")
                Text(PrivateGroupCopy.waiting(count: count))
                Image(systemName: "person.badge.plus")
            }
        case .encryption:
            Button {
                isShowingE2ee = true
            } label: {
                Label("Encryption", systemImage: encryptionSymbol)
            }
        case .muteNotifications:
            Button {
                isPickingMuteDuration = true
            } label: {
                Label("Mute Notifications", systemImage: "bell.slash")
            }
        case .moderation:
            // The host's two lists, behind one row so the overflow stays short. Gated on the
            // viewer's server-computed flags, never on being the creator.
            Menu {
                Button {
                    router.push(.silencedMembers(conversationID))
                } label: {
                    Label("Restricted", systemImage: "mic.slash")
                }
                Button {
                    router.push(.removedMembers(conversationID))
                } label: {
                    Label("Removed", systemImage: "person.badge.minus")
                }
            } label: {
                Label("Moderation", systemImage: audience.isJoinedPrivate ? "checkmark.shield" : "shield")
            }
        case .report(let title):
            Divider()
            // Outside the membership check: a group you have already left is the one you are most
            // likely to report.
            Button(role: .destructive) {
                isReporting = true
            } label: {
                Label(title, systemImage: audience.isJoinedPrivate ? "flag" : "exclamationmark.bubble")
            }
            // Menu icons follow the app's textMain tint while the title follows the role.
            .tint(.red)
        }
    }

    // MARK: - Leave -

    /// The private page's leave row: the exit glyph and "Leave Group" in the error colour, on the
    /// shipped subtle button so it shows loading while the call runs.
    private var leaveButton: some View {
        let title = PrivateGroupCopy.leaveAction(isJoinedPrivate: audience.isJoinedPrivate)
        return Button {
            openLeavePrompt()
        } label: {
            if isLeaving {
                ButtonStateLabel(title, state: .loading)
            } else {
                HStack(spacing: 8) {
                    Image.asset(.logout)
                        .renderingMode(.template)
                        .accessibilityHidden(true)
                    Text(title)
                }
                .foregroundStyle(Color.textError)
            }
        }
        .buttonStyle(.subtle)
        .disabled(isLeaving)
        .accessibilityIdentifier("chat-profile-leave")
    }

    /// Opens the leave prompt with the leave's context, read here once. A tap while a prompt is
    /// open or a leave is running opens nothing.
    private func openLeavePrompt() {
        guard dialogItem == nil, !isConfirmingLeave, confirmedLeave == nil, !groupLeave.isLeaving else { return }
        let context = GroupLeave.Context(
            isJoinedPrivate: audience.isJoinedPrivate,
            originStack: router.topmostStack
        )
        if context.isJoinedPrivate {
            leavePrompt = context
            isConfirmingLeave = true
        } else {
            dialogItem = leaveDialog(context)
        }
    }

    private var leaveTray: some View {
        Tray(
            title: "Leave \(title)?",
            message: PrivateGroupCopy.leaveSubtitle(isPrivate: true),
            icon: .destructive,
            style: .error,
            actions: [
                TrayAction("Cancel", role: .secondary) {
                    isConfirmingLeave = false
                },
                TrayAction(PrivateGroupCopy.leaveAction(isJoinedPrivate: true)) {
                    confirmedLeave = leavePrompt
                    isConfirmingLeave = false
                },
            ]
        )
    }

    /// Starts the leave the tray confirmed, once the tray is off screen so the landing isn't
    /// held behind it. A cancel starts nothing.
    private func startConfirmedLeave() {
        leavePrompt = nil
        guard let context = confirmedLeave else { return }
        confirmedLeave = nil
        startLeave(context)
    }

    private func leaveDialog(_ context: GroupLeave.Context) -> DialogItem {
        .info(
            title: "Leave \(title)?",
            subtitle: PrivateGroupCopy.leaveSubtitle(isPrivate: context.isJoinedPrivate)
        ) {
            DialogAction.standard(PrivateGroupCopy.leaveAction(isJoinedPrivate: context.isJoinedPrivate)) {
                startLeave(context)
            }
            DialogAction.cancel()
        }
    }

    /// Leaves, then lands where ``GroupLeave/land(_:router:)`` says.
    ///
    /// Popping one screen would land on the chat the user just left, which the store still holds,
    /// with Join Chat offering to undo it. So a public leave unwinds its stack to the root, and a
    /// joined private leave goes to the main chat list from any entry.
    private func startLeave(_ context: GroupLeave.Context) {
        let groupLeave = groupLeave
        let router = router
        let conversationController = conversationController
        let session = session
        let conversationID = conversationID
        let memberCount = conversation?.rosterSummary.memberCount ?? 0
        Task {
            let outcome = await groupLeave.leave(context, router: router) {
                try await conversationController.leave(conversationID: conversationID)
            }
            switch outcome {
            case .left:
                Analytics.groupLeft(error: nil, memberCount: memberCount)
            case .failed(let error):
                Analytics.groupLeft(error: error, memberCount: memberCount)
                session.dialogItem = .error(
                    title: "Something Went Wrong",
                    subtitle: "We were unable to leave this group. Please try again"
                )
                ErrorReporting.captureError(error, reason: "Failed to leave group")
            case .ignored:
                break
            }
        }
    }
}

/// Everyone in a public group's chatter sample, opened from the pulse card's facepile: the
/// Chatting grid a public group's profile drew before the pulse card, in a tray that scrolls once
/// the grid outgrows it.
private struct ChattersTray: View {

    let chatters: [SampledChatter]
    let onSelect: (UserID) -> Void

    @State private var flow = TrayFlow(root: Step.grid)

    var body: some View {
        TrayStack(flow: flow, actions: { _ in [] }) { _ in
            TrayPage {
                ScrollView {
                    GroupChattingGrid(chatters: chatters, onSelect: onSelect)
                        // The grid insets itself for a full-width page; the tray's card already does.
                        .padding(.horizontal, -ProfileHeaderMetrics.inset)
                }
                .scrollIndicators(.hidden)
                .scrollBounceBehavior(.basedOnSize)
                .frame(maxHeight: Self.maxGridHeight)
            }
        }
    }

    /// The tallest the grid gets before it scrolls: its title and about four rows, which fits the
    /// smallest phone.
    private static let maxGridHeight: CGFloat = 440

    private enum Step: Hashable {
        case grid
    }
}

/// Where a group's profile was opened from.
nonisolated enum ChatProfileOrigin: Hashable {
    /// The group chat's own navigation title, so the chat sits underneath.
    case chat
    /// Anywhere with no chat underneath: a favorite group on the You tab or someone's profile, or
    /// a private group just created.
    case featuredGroup
    /// A group invite card in another chat's transcript, so the chat underneath is not this one.
    case link
}
