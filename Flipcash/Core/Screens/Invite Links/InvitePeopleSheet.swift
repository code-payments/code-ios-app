//
//  InvitePeopleSheet.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import UIKit
import FlipcashUI
import FlipcashCore

/// Which of a private group's two links the host's link card hands out.
enum InviteCardLink: Equatable {
    /// The current invite link: whoever opens it joins right away.
    case invite
    /// The plain `/chat/{uuid}` link: whoever opens it asks to join.
    case plain
}

extension InviteLinkDialogs {
    /// `createFailed` for the host's link card. Frame 1e's Share Group Link shares the plain link
    /// once and leaves Approve New Members as it is: only the host's tap on the switch changes it.
    static func cardCreateFailed(_ error: Error, onManage: @escaping () -> Void, onShare: @escaping (InviteCardLink) -> Void) -> DialogItem {
        createFailed(error, onManage: onManage, onShareGroupLink: { onShare(.plain) })
    }
}

/// Invite People for a viewer with `can_invite` (surface 1, frames 1m and 1m′, node 13137:203):
/// one link card, the Approve New Members switch that picks its link, and Manage Invites.
///
/// Opening it makes nothing (Decision 9). The first Share Link makes the current link when there is
/// none, with the pill on "Creating link…" until it returns. Copy Link and Show QR Code are on the
/// Invite People sheet Share Link opens; revoking is done in Manage Invites.
private struct InviteLinkCardSheet: View {

    /// What the host picked that needs the sheet gone first.
    enum Choice {
        case share(InviteCardLink)
        case manageInvites
    }

    let conversationID: ConversationID
    let links: GroupInviteLinks
    /// Called as the sheet starts dismissing, so the presenter runs the choice on dismissal.
    let onChoose: (Choice) -> Void

    @Environment(\.dismiss) private var dismiss
    @Environment(ConversationController.self) private var conversationController
    @Environment(SessionContainer.self) private var sessionContainer

    @State private var dialogItem: DialogItem?
    /// Set once this tap has made the link, while the new URL is held on screen.
    @State private var showsSuccess = false
    @State private var startTick = 0
    @State private var successTick = 0

    private var conversation: Conversation? {
        conversationController.conversation(withID: conversationID)
    }

    private var isApproving: Bool {
        sessionContainer.approveNewMembers.isOn(for: conversationID)
    }

    private var approvingBinding: Binding<Bool> {
        Binding {
            isApproving
        } set: {
            sessionContainer.approveNewMembers.set($0, for: conversationID)
        }
    }

    private var pill: InviteLinkCard.Pill {
        if isApproving { return .link(.groupChatInvite(for: conversationID)) }
        if links.isCreating { return .creating }
        if let url = links.current?.url { return .link(url) }
        switch links.loadState {
        case .idle, .loading: return .loading
        case .loaded, .failed: return .empty
        }
    }

    private var caption: String? {
        if isApproving { return InviteLinkCopy.plainLinkCaption }
        return links.current.map { InviteLinkCopy.cardCaption($0.invite) }
    }

    var body: some View {
        PartialSheet {
            InviteLinkCard(
                title: InviteLinkCopy.sheetTitle(groupName: conversation?.title ?? ""),
                pill: pill,
                caption: caption,
                buttonState: showsSuccess ? .success : (links.isCreating ? .loading : .normal),
                isApproving: approvingBinding,
                onShare: share,
                onManageInvites: { choose(.manageInvites) },
                onClose: { dismiss() }
            )
            // PartialSheet sizes to what it measures, so a card squeezed on first layout
            // would keep its truncated subtitles; take the card's full height instead.
            .fixedSize(horizontal: false, vertical: true)
        }
        .dialog(item: $dialogItem)
        .sensoryFeedback(.impact(weight: .light), trigger: startTick)
        .sensoryFeedback(.success, trigger: successTick)
    }

    // MARK: - Actions -

    /// Share Link, making the current invite link first when there is none.
    private func share() {
        if isApproving {
            choose(.share(.plain))
            return
        }
        guard !links.isCreating, !showsSuccess else { return }
        Task {
            do {
                if links.loadState != .loaded { try await links.load() }
                // A link that already exists opens the full sheet at once; only a tap that makes
                // one holds the new link on screen first.
                let existed = links.current?.url != nil
                if !existed {
                    startTick += 1
                    _ = try await links.currentLink()
                    showsSuccess = true
                    successTick += 1
                    try? await Task.sleep(for: PaymentSuccess.hold)
                }
                choose(.share(.invite))
            } catch {
                dialogItem = InviteLinkDialogs.cardCreateFailed(
                    error,
                    onManage: { choose(.manageInvites) },
                    onShare: { choose(.share($0)) }
                )
            }
        }
    }

    private func choose(_ choice: Choice) {
        dismiss()
        onChoose(choice)
    }
}

/// A link-shaped stand-in for the pill until there is a link, in the app's redacted placeholder
/// treatment; it pulses while the link is being made.
private struct LinkPlaceholder: View {
    let isPulsing: Bool
    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var dim = false

    var body: some View {
        Text("https://app.flipcash.com/chat/invite")
            .foregroundStyle(Color.textMain)
            .redacted(reason: .placeholder)
            .opacity(isPulsing && dim ? 0.4 : 1)
            .onAppear { updatePulse() }
            .onChange(of: isPulsing) { updatePulse() }
    }

    private func updatePulse() {
        guard isPulsing, !reduceMotion else {
            withAnimation(nil) { dim = false }
            return
        }
        withAnimation(.easeInOut(duration: 0.7).repeatForever(autoreverses: true)) { dim = true }
    }
}

/// Frames 1m and 1m′ as plain state, for the sheet and its previews.
struct InviteLinkCard: View {

    enum Pill: Equatable {
        /// The first `GetChatInvites` is in flight.
        case loading
        /// `CreateInvite` is in flight.
        case creating
        /// No current link, and none made yet.
        case empty
        case link(URL)
    }

    let title: String
    let pill: Pill
    let caption: String?
    let buttonState: ButtonState
    @Binding var isApproving: Bool
    let onShare: () -> Void
    let onManageInvites: () -> Void
    let onClose: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    /// The card fill (Link card, Approve New Members, Manage Invites): frame 1m's white 8% in dark.
    static let cardFill = Color.fillSubtle
    /// The link pill fill inside the link card: frame 1m's white 6% in dark.
    static let pillFill = Color.paymentRequestRowFill
    /// The caption and Approve New Members subtitle. Figma has Inter Regular 13 at white 60%;
    /// Medium at 68% matches its weight in the app face.
    private static let secondaryFont = AppFont.default(size: 13, weight: .medium)
    /// The caption and subtitle colour: frame 1m's white 68% in dark, the secondary text colour in light.
    static let secondaryText = Color(light: .textSecondary, dark: .white.opacity(0.68))

    var body: some View {
        VStack(alignment: .leading, spacing: 12) {
            header
                .padding(.bottom, 8)

            linkCard
            approveRow

            ActionCardRow(
                icon: Image(systemName: "list.bullet"),
                title: "Manage Invites",
                subtitle: "Make more links with an expiry or a use limit",
                identifier: "invite-people-manage",
                fill: Self.cardFill,
                action: onManageInvites
            )
        }
        .padding(.horizontal)
        // 16pt top puts the ✕ where the E2EE sheet has it.
        .padding(.top, 16)
        .padding(.bottom, 20)
        // Approve New Members crossfades the pill, caption and subtitle; any height change rides along.
        .animation(reduceMotion ? nil : .easeInOut(duration: 0.22), value: isApproving)
    }

    /// The title centred across the full sheet width, with the E2EE sheet's ✕ on the trailing edge.
    private var header: some View {
        ZStack {
            Text(title)
                .font(.appTextLarge)
                .foregroundStyle(Color.textMain)
                .lineLimit(1)
                // Equal insets on both sides keep the title centred and clear of the ✕.
                .padding(.horizontal, 56)
                .frame(maxWidth: .infinity)

            HStack {
                Spacer()
                CloseButton(style: .glass, action: onClose)
            }
        }
    }

    private var linkCard: some View {
        VStack(spacing: 12) {
            pillView

            Button(action: onShare) {
                ButtonStateLabel("Share Link", state: buttonState)
            }
            .buttonStyle(.filled)
            .disabled(!buttonState.isNormal)
            .accessibilityIdentifier("invite-card-share")
        }
        .padding(20)
        .frame(maxWidth: .infinity)
        .background(Self.cardFill)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
    }

    /// The link with its caption under it. The caption arrives with the link, so it sits inside
    /// the pill's 48pt minimum instead of growing the sheet; larger text still grows the pill.
    private var pillView: some View {
        VStack(spacing: 2) {
            pillText
                .contentTransition(.opacity)
                .font(.default(size: 14, weight: .medium))
                .lineLimit(1)
                .truncationMode(.middle)
                .accessibilityIdentifier("invite-card-pill")

            if let caption {
                Text(caption)
                    .font(Self.secondaryFont)
                    .foregroundStyle(Self.secondaryText)
                    .multilineTextAlignment(.center)
                    .contentTransition(.opacity)
                    .accessibilityIdentifier("invite-card-caption")
            }
        }
        .frame(maxWidth: .infinity)
        .padding(.horizontal, 16)
        .padding(.vertical, 4)
        .frame(minHeight: 48)
        .background(Self.pillFill, in: RoundedRectangle(cornerRadius: 24, style: .continuous))
    }

    @ViewBuilder
    private var pillText: some View {
        switch pill {
        case .loading:
            ProgressView()
                .tint(Color.textMain)
        case .creating:
            LinkPlaceholder(isPulsing: true)
        case .empty:
            LinkPlaceholder(isPulsing: false)
        case .link(let url):
            Text(InviteLinkPanel.display(url))
                .foregroundStyle(Color.textMain)
        }
    }

    private var approveRow: some View {
        Toggle(isOn: $isApproving) {
            VStack(alignment: .leading, spacing: 4) {
                Text("Approve New Members")
                    .font(.appTextMedium)
                    .foregroundStyle(Color.textMain)
                Text(InviteLinkCopy.approveSubtitle(isOn: isApproving))
                    .font(Self.secondaryFont)
                    .foregroundStyle(Self.secondaryText)
                    .contentTransition(.opacity)
            }
            .multilineTextAlignment(.leading)
        }
        .tint(.success)
        .padding(20)
        .background(Self.cardFill)
        .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
        .accessibilityIdentifier("invite-card-approve")
    }
}

/// Presents Invite People and whatever its link card picks, once the card's sheet has gone.
private struct InvitePeoplePresenter: ViewModifier {

    let conversationID: ConversationID
    let canInvite: Bool
    @Binding var isPresented: Bool
    let onManageInvites: () -> Void
    let onInvited: (ConversationID) -> Void

    private enum Share: Identifiable {
        case invite(GroupInviteLinks)
        case join
        var id: String {
            switch self {
            case .invite: "invite"
            case .join: "join"
            }
        }
    }

    @Environment(SessionContainer.self) private var sessionContainer

    @State private var links: GroupInviteLinks?
    /// The link card's choice, run once its sheet has gone so the next one can present.
    @State private var pendingChoice: InviteLinkCardSheet.Choice?
    @State private var share: Share?

    func body(content: Content) -> some View {
        // Read here, not only in the sheet's closure: a value only a closure reads doesn't
        // re-render this body when the task sets it, and the sheet would open on a stale nil.
        let links = self.links
        return content
            .task(id: canInvite) {
                guard canInvite, self.links == nil else { return }
                self.links = sessionContainer.groupInviteLinks.links(for: conversationID)
            }
            .sheet(isPresented: canInvite ? $isPresented : .constant(false), onDismiss: runPendingChoice) {
                if let links {
                    InviteLinkCardSheet(conversationID: conversationID, links: links) { pendingChoice = $0 }
                        // Reads which link is current; makes nothing.
                        .task { try? await links.load() }
                }
            }
            .sheet(isPresented: canInvite ? .constant(false) : $isPresented) {
                ShareToChatsSheet(subject: .group(conversationID), isPresented: $isPresented, onInvited: onInvited)
            }
            .sheet(item: $share) { share in
                switch share {
                case .invite(let links):
                    ShareToChatsSheet(subject: .inviteLink(conversationID, links), isPresented: isSharing, onInvited: invited)
                case .join:
                    ShareToChatsSheet(subject: .group(conversationID), isPresented: isSharing, onInvited: invited)
                }
            }
    }

    private var isSharing: Binding<Bool> {
        Binding { share != nil } set: { if !$0 { share = nil } }
    }

    private func runPendingChoice() {
        guard let choice = pendingChoice else { return }
        pendingChoice = nil
        switch choice {
        case .share(.invite):
            guard let links else { return }
            share = .invite(links)
        case .share(.plain):
            share = .join
        case .manageInvites:
            onManageInvites()
        }
    }


    private func invited(_ chatID: ConversationID) {
        share = nil
        onInvited(chatID)
    }
}

extension View {

    /// Invite People for a group: the link card for a viewer with `can_invite`, and the plain
    /// link's share sheet for everyone else, as before invite links.
    func invitePeople(
        _ conversationID: ConversationID,
        canInvite: Bool,
        isPresented: Binding<Bool>,
        onManageInvites: @escaping () -> Void,
        onInvited: @escaping (ConversationID) -> Void
    ) -> some View {
        modifier(InvitePeoplePresenter(
            conversationID: conversationID,
            canInvite: canInvite,
            isPresented: isPresented,
            onManageInvites: onManageInvites,
            onInvited: onInvited
        ))
    }
}

// MARK: - Previews -

private let previewURL = URL(string: "https://app.flipcash.com/chat/invite#s=kQ3vR8mZp4LwN2yTb7cXe1aFhJ6sDg0uVq5oIrKxT9a")!
private let previewPlainURL = URL(string: "https://app.flipcash.com/chat/52fba6a9-3940-899e-af16-eddf7c6364b2")!

#Preview("1m · Approve New Members") {
    @Previewable @State var isApproving = false
    Background(color: .backgroundMain) {
        VStack {
            Spacer()
            InviteLinkCard(
                title: "Invite to Moony",
                pill: .link(isApproving ? previewPlainURL : previewURL),
                caption: isApproving ? InviteLinkCopy.plainLinkCaption : "0 joined · Expires Nov 3",
                buttonState: .normal,
                isApproving: $isApproving,
                onShare: {}, onManageInvites: {}, onClose: {}
            )
            .background(Color.backgroundSecondary, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .padding(8)
        }
    }
}

#Preview("1b · Creating link") {
    Background(color: .backgroundMain) {
        VStack {
            Spacer()
            InviteLinkCard(
                title: "Invite to Moony",
                pill: .creating,
                caption: nil,
                buttonState: .loading,
                isApproving: .constant(false),
                onShare: {}, onManageInvites: {}, onClose: {}
            )
            .background(Color.backgroundSecondary, in: RoundedRectangle(cornerRadius: 28, style: .continuous))
            .padding(8)
        }
    }
}

extension ConversationController {
    /// Returns the viewer's current access to invites from joined private Group Info.
    func groupInfoAccess(for id: ConversationID) -> GroupInfoInvite.Access {
        guard let chat = conversation(withID: id) else { return .unavailable }
        return .init(chat: chat, viewer: selfUserID, isMember: isMember(of: chat))
    }
}

/// Pins the link for one presentation so a delayed response or a change of role cannot switch its target.
@MainActor
@Observable
final class GroupInfoInvite: Identifiable {
    /// Only a creator who can invite may share a sealed link or manage invites.
    enum Access: Equatable {
        case host, guest, unavailable

        /// Resolves the viewer's role independently of edit permission.
        init(chat: Conversation, viewer: UserID, isMember: Bool) {
            guard chat.type == .group, chat.isPrivate, isMember, let creator = chat.creator else {
                self = .unavailable
                return
            }
            if creator != viewer {
                self = .guest
            } else {
                self = chat.canInvite ? .host : .unavailable
            }
        }
    }

    private let links: GroupInviteLinks
    private let original: Access
    private let access: () -> Access
    private let confirmHost: () async -> Bool
    private var entry: GroupInviteLinks.Entry?

    /// Whether the sheet is still waiting for the host's link.
    private(set) var isLoading: Bool

    /// The group the sheet was opened for.
    var conversationID: ConversationID { links.conversationID }

    /// Whether the viewer still has the access they opened the sheet with.
    var hasAccess: Bool { original != .unavailable && access() == original }

    /// Starts a new presentation without inheriting a previously loaded grant or link.
    init(links: GroupInviteLinks, access: @escaping () -> Access, confirmHost: @escaping () async -> Bool) {
        self.links = links
        self.access = access
        self.confirmHost = confirmHost
        original = access()
        isLoading = original == .host
    }

    /// Reads the link for this presentation, rechecking access before and after each request.
    func resolve() async {
        guard isLoading else { return }
        defer { isLoading = false }
        guard hasAccess, await confirmHost(), !Task.isCancelled, hasAccess else { return }
        do {
            try await links.load()
            guard !Task.isCancelled, hasAccess, links.loadState == .loaded else { return }
            let url = try await links.currentLink()
            guard !Task.isCancelled, hasAccess, let current = links.current,
                  current.url == url, current.invite.conversationID == conversationID,
                  InviteLinkText.isInviteLink(url), let fragment = url.fragment,
                  InviteLinkSecret(fragment: fragment) != nil else { return }
            entry = current
        } catch {
            // Keep the tiles unavailable until the viewer reopens the sheet.
            entry = nil
        }
    }

    /// Removes a timed link from the pill and any open QR when it expires.
    func expireLink() async {
        guard let expiry = entry?.invite.expiresAt else { return }
        do {
            try await Task.sleep(for: .seconds(max(0, expiry.timeIntervalSinceNow)))
            entry = nil
        } catch { return }
    }

    /// The link all three tiles can use now, including while a permissions update is awaiting redraw.
    var link: GroupCardScreen.Card.Link? {
        guard hasAccess else { return nil }
        switch original {
        case .guest:
            return .plain
        case .host:
            guard !isLoading, let entry, let url = entry.url, links.loadState == .loaded,
                  !links.revoking.contains(entry.id), links.current == entry,
                  entry.invite.maxUses == 0 || entry.invite.useCount < entry.invite.maxUses,
                  entry.invite.expiresAt.map({ $0 > .now }) ?? true else { return nil }
            return .invite(url, expiresAt: entry.invite.expiresAt)
        case .unavailable:
            return nil
        }
    }
}
