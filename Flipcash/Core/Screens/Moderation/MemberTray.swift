//
//  MemberTray.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashCore
import FlipcashUI

/// Where a tap on a face in a transcript's gutter goes: the member tray for another member of a
/// group, and the full profile for the viewer's own face or anyone in a DM.
enum TranscriptAvatarRoute: Equatable {
    case tray(MemberSheetTarget)
    case profile

    /// The route for a tap on `userID`'s face, seen by `viewerID`, in the group `groupID` or in a
    /// DM when it is nil.
    static func resolve(userID: UserID, viewerID: UserID, groupID: ConversationID?) -> TranscriptAvatarRoute {
        guard let groupID, userID != viewerID else { return .profile }
        return .tray(MemberSheetTarget(conversationID: groupID, userID: userID))
    }
}

/// What the member tray offers: its Message capsule, its ⋯ rows, and whether the host rows take
/// taps.
struct MemberTrayContent: Equatable {

    /// How the Message capsule shows.
    enum Message: Equatable {
        /// Opens the DM, or starts one through the give-cash gate and the fee confirmation.
        case enabled
        /// Drawn but inert while the profile and its fee load.
        case disabled
        /// Not drawn, leaving the tray with no capsule: a blocked member's chat stays hidden until
        /// the full profile unblocks them.
        case hidden
    }

    /// One row of the ⋯ menu.
    enum MenuRow: Equatable {
        case report
        case restrict
        case lift
        case remove
    }

    let message: Message
    let menuRows: [MenuRow]
    /// Whether the menu's rows sit in the host's "In <group>" section.
    let isHostSection: Bool
    /// Whether the host rows take taps: only once the roster confirms the member is in the group.
    let hostRowsEnabled: Bool

    /// The tray for a member whose pinned profile action is `pinned` (nil until the profile has
    /// loaded), given the viewer's moderation `options` and the roster's `membership` answer.
    static func resolve(pinned: ProfilePinnedAction?, options: MemberModerationOptions, membership: MembershipCheck) -> MemberTrayContent {
        let message: Message = switch pinned {
        case nil, .some(.none):                                  .disabled
        case .some(.unblock):                                    .hidden
        case .some(.openChat), .some(.startChatting), .some(.startChattingUnpriced): .enabled
        }

        var rows: [MenuRow] = []
        if options.hasGroupActions {
            switch options.silence {
            case .restrict: rows.append(.restrict)
            case .lift:     rows.append(.lift)
            case nil:       break
            }
            if options.canRemove { rows.append(.remove) }
        } else if options.showsReport {
            rows.append(.report)
        }

        return MemberTrayContent(
            message: message,
            menuRows: rows,
            isHostSection: options.hasGroupActions,
            hostRowsEnabled: options.hasGroupActions && membership == .confirmed
        )
    }
}

/// What the member tray hands back to run once it has gone.
enum MemberTrayFollowUp: Equatable {
    /// Opens or starts the DM, as the full profile's pinned button does for `action`.
    case message(ProfilePinnedAction, SendTarget)
    case report
    case restrict(ModerationTarget)
    case remove(ModerationTarget)
}

/// The tray a group transcript opens on another member's avatar: who they are, Message, and a ⋯
/// menu with Report, or the host's Restrict, Lift Restriction and Remove from Group.
struct MemberTray: View {

    let target: MemberSheetTarget
    @Binding var isPresented: Bool
    /// Records what the viewer picked; the presenter runs it once the tray has gone.
    let followUp: (MemberTrayFollowUp) -> Void

    @Environment(SessionContainer.self) private var sessionContainer
    @Environment(ConversationController.self) private var conversationController
    @Environment(BlocklistController.self) private var blocklistController
    @Environment(RatesController.self) private var ratesController
    @Environment(ToastController.self) private var toasts
    @Environment(AppRouter.self) private var router

    @State private var profile: UserProfileViewModel?
    /// Set once the profile read has answered, so Message prices the chat with the member's own fee.
    @State private var hasLoadedProfile = false
    @State private var isLifting = false
    @State private var rosterReadFailed = false

    private var session: Session { sessionContainer.session }

    private var conversation: Conversation? {
        conversationController.conversation(withID: target.conversationID)
    }

    /// What the roster says about this member. A private group's host rows stay disabled until it
    /// confirms them.
    private var membership: MembershipCheck {
        let held = sessionContainer.groupRosters.membership(of: target.userID, in: conversation)
        return held == .pending && rosterReadFailed ? .failed : held
    }

    private var canModerate: Bool {
        guard let state = conversation?.viewerState else { return false }
        return state.canSilence || state.canBan
    }

    private var displayName: String {
        profile?.name ?? target.portrait?.name ?? profile?.displayName ?? ConversationController.fallbackCounterpartName
    }

    private var groupName: String {
        conversation?.title ?? "this group"
    }

    private var origin: UserProfileOrigin { .groupMember(target.conversationID) }

    private func options(at date: Date) -> MemberModerationOptions {
        let state = conversation?.viewerState
        return MemberModerationOptions.resolve(
            canSilence: state?.canSilence ?? false,
            canBan: state?.canBan ?? false,
            isCreator: conversation?.creator == target.userID,
            isSelf: target.userID == session.userID,
            isRestricted: silence(at: date) != nil
        )
    }

    private func silence(at date: Date) -> ConversationSilenceState? {
        sessionContainer.groupRestrictions.silence(of: target.userID, in: target.conversationID, at: date)
    }

    private var moderationTarget: ModerationTarget {
        ModerationTarget(
            conversationID: target.conversationID,
            userID: target.userID,
            firstName: GroupModerationCopy.firstName(of: displayName),
            groupName: groupName
        )
    }

    /// The full profile's pinned action for this member, or nil until the profile has loaded.
    private var pinnedAction: ProfilePinnedAction? {
        guard let profile, hasLoadedProfile else { return nil }
        let currency = ratesController.balanceCurrency
        let fee = StartChattingFee.amount(
            recipientFee: profile.minDmChatInitFee,
            presets: session.userFlags?.tipPresets(for: currency),
            currency: currency,
            rates: ratesController.cachedRates
        )
        return ProfilePinnedAction.resolve(
            isSelf: target.userID == session.userID,
            isBlocked: blocklistController.isBlocked(target.userID),
            dmID: conversationController.tipDMID(withUserID: target.userID),
            fee: fee
        )
    }

    private var sendTarget: SendTarget {
        .tip(TipRecipient(
            userID: target.userID,
            displayName: profile?.displayName ?? displayName,
            username: profile?.username,
            origin: origin.tipOrigin
        ))
    }

    var body: some View {
        TimelineView(.everyMinute) { context in
            let options = options(at: context.date)
            let pinned = pinnedAction
            let content = MemberTrayContent.resolve(pinned: pinned, options: options, membership: membership)
            ChatMemberTray(
                name: displayName,
                handle: profile?.username?.handle,
                status: status(options, at: context.date),
                note: options.hasGroupActions ? membershipNote : nil,
                action: messageAction(content, pinned: pinned)
            ) {
                ContactAvatarView(
                    id: target.userID.uuidString,
                    displayName: displayName,
                    imageData: profile?.imageData ?? sessionContainer.profileAvatars.data(for: target.userID),
                    blurhash: profile?.blurhash ?? target.portrait?.picture?.thumbnailBlurhash,
                    size: ChatMemberTrayMetrics.avatarSize
                )
            } menu: {
                menu(content)
            }
        }
        .task {
            let seed = target.portrait.map {
                CounterpartSeed(name: $0.name, username: nil, imageData: nil, blurhash: $0.picture?.thumbnailBlurhash)
            } ?? conversationController.counterpartSeed(forUserID: target.userID)
            let model = UserProfileViewModel(
                userID: target.userID,
                flipClient: sessionContainer.flipClient,
                owner: session.ownerKeyPair,
                blocklistController: sessionContainer.blocklistController,
                router: router,
                blockReturnsToOpener: origin.blockReturnsToOpener,
                arrivesFetched: false,
                session: session,
                profileAvatars: sessionContainer.profileAvatars,
                seed: seed
            )
            profile = model
            await model.loadProfile()
            hasLoadedProfile = true
        }
        .task(id: target.id) {
            // A private group's roster may not be held yet; the host rows wait on it.
            guard membership == .pending else { return }
            let answer = await sessionContainer.groupRosters.checkMembership(of: target.userID, in: conversation)
            rosterReadFailed = answer == .failed
        }
        .task(id: target.conversationID) {
            // A host can reach this tray from a cold launch with nothing read yet.
            guard canModerate else { return }
            await sessionContainer.groupRestrictions.refresh(target.conversationID)
        }
    }

    private func status(_ options: MemberModerationOptions, at date: Date) -> String? {
        guard options.showsRestriction, let silence = silence(at: date) else { return nil }
        return GroupModerationCopy.restrictedStatus(silence, now: date)
    }

    /// The line under the disabled host rows once the roster has answered that they can't apply.
    private var membershipNote: String? {
        let firstName = moderationTarget.firstName
        switch membership {
        case .notMember: return GroupModerationCopy.notInGroup(firstName: firstName)
        case .failed:    return GroupModerationCopy.membershipCheckFailed(firstName: firstName)
        case .confirmed, .pending: return nil
        }
    }

    private func messageAction(_ content: MemberTrayContent, pinned: ProfilePinnedAction?) -> TrayAction? {
        switch content.message {
        case .enabled, .disabled:
            TrayAction("Message", isEnabled: content.message == .enabled) {
                guard let pinned else { return }
                close(with: .message(pinned, sendTarget))
            }
        case .hidden:
            nil
        }
    }

    @ViewBuilder
    private func menu(_ content: MemberTrayContent) -> some View {
        if content.isHostSection {
            Section("In \(groupName)") {
                ForEach(content.menuRows, id: \.self) { row in
                    menuButton(row)
                        .disabled(!content.hostRowsEnabled)
                }
            }
        } else {
            ForEach(content.menuRows, id: \.self) { row in
                menuButton(row)
            }
        }
    }

    // Icons and roles follow the full profile's ⋯ menu; Lift follows the member sheet.
    @ViewBuilder
    private func menuButton(_ row: MemberTrayContent.MenuRow) -> some View {
        switch row {
        case .report:
            Button(role: .destructive) {
                close(with: .report)
            } label: {
                Label {
                    Text("Report")
                } icon: {
                    Image.asset(.flag).renderingMode(.template)
                }
            }
            // Menu icons follow the app's textMain tint while the title follows the role.
            .tint(Color.textError)
            .accessibilityIdentifier("member-tray-report")
        case .restrict:
            Button {
                close(with: .restrict(moderationTarget))
            } label: {
                Label("Restrict", systemImage: "mic.slash")
            }
            .accessibilityIdentifier("member-tray-restrict")
        case .lift:
            Button {
                lift()
            } label: {
                Label("Lift Restriction", systemImage: "lock.open")
            }
            .disabled(isLifting)
            .accessibilityIdentifier("member-tray-lift")
        case .remove:
            Button(role: .destructive) {
                close(with: .remove(moderationTarget))
            } label: {
                Label("Remove from Group", systemImage: "person.badge.minus")
            }
            .tint(Color.textError)
            .accessibilityIdentifier("member-tray-remove")
        }
    }

    private func close(with action: MemberTrayFollowUp) {
        followUp(action)
        isPresented = false
    }

    private func lift() {
        guard !isLifting else { return }
        isLifting = true
        let moderator = MemberModerator(
            conversationID: target.conversationID,
            sessionContainer: sessionContainer,
            toasts: toasts,
            toastDelay: .milliseconds(600)
        )
        let firstName = moderationTarget.firstName
        Task {
            await moderator.lift(target.userID, firstName: firstName)
            isLifting = false
            isPresented = false
        }
    }
}

extension View {

    /// Presents the member tray for `target` while it is non-nil, and runs what the tray picked once
    /// it has gone: the DM or the start-chat path, Report, the Restrict durations or the Remove
    /// confirm.
    func memberTray(_ target: Binding<MemberSheetTarget?>) -> some View {
        modifier(MemberTrayPresenter(target: target))
    }
}

private struct MemberTrayPresenter: ViewModifier {

    @Binding var target: MemberSheetTarget?

    @Environment(SessionContainer.self) private var sessionContainer
    @Environment(ConversationController.self) private var conversationController
    @Environment(RatesController.self) private var ratesController
    @Environment(ToastController.self) private var toasts
    @Environment(AppRouter.self) private var router

    /// The tray's pick, held until it has finished closing so the next screen doesn't land under it.
    @State private var pending: (target: MemberSheetTarget, action: MemberTrayFollowUp)?
    @State private var silenceTarget: ModerationTarget?
    @State private var report: ReportRequest?
    @State private var startChattingRequest: StartChattingRequest?
    /// Whose DM the start-chat path waits on.
    @State private var startChattingUserID: UserID?

    private struct ReportRequest: Identifiable {
        let userID: UserID
        var id: UserID { userID }
    }

    private var startChattingDMID: ConversationID? {
        startChattingUserID.flatMap { conversationController.tipDMID(withUserID: $0) }
    }

    func body(content: Content) -> some View {
        content
            .tray(item: $target, onDismiss: runPending) { value in
                MemberTray(
                    target: value,
                    isPresented: Binding(
                        get: { target != nil },
                        set: { if !$0 { target = nil } }
                    ),
                    followUp: { action in
                        // One pick per tray; a second tap while it closes does nothing.
                        guard pending == nil else { return }
                        pending = (value, action)
                    }
                )
            }
            .silenceUserSheet($silenceTarget)
            .fullScreenCover(item: $report) { request in
                NavigationStack {
                    ReportFlowScreen(target: .user(request.userID))
                }
            }
            .startChattingSheet($startChattingRequest, dmID: startChattingDMID)
    }

    private func runPending() {
        guard let (trayTarget, action) = pending else { return }
        pending = nil
        switch action {
        case .message(let pinned, let sendTarget):
            message(pinned, sendTarget: sendTarget, userID: trayTarget.userID)
        case .report:
            report = ReportRequest(userID: trayTarget.userID)
        case .restrict(let moderationTarget):
            silenceTarget = moderationTarget
        case .remove(let moderationTarget):
            MemberModerator(conversationID: trayTarget.conversationID, sessionContainer: sessionContainer, toasts: toasts)
                .confirmRemove(moderationTarget)
        }
    }

    /// The full profile's pinned button, run for the tray's Message.
    private func message(_ pinned: ProfilePinnedAction, sendTarget: SendTarget, userID: UserID) {
        switch pinned {
        case .none, .unblock:
            break
        case .openChat(let id):
            router.push(.tipConversation(id))
        case .startChattingUnpriced:
            guard passesStartChattingGate(session: sessionContainer.session, ratesController: ratesController, router: router) else { return }
            router.presentSendAmount(sendTarget)
        case .startChatting(let fee):
            guard passesStartChattingGate(session: sessionContainer.session, ratesController: ratesController, router: router) else { return }
            startChattingUserID = userID
            startChattingRequest = StartChattingRequest(target: sendTarget, fee: fee)
        }
    }
}
