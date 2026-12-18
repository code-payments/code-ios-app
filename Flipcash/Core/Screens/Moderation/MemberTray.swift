//
//  MemberTray.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashCore
import FlipcashUI

/// The person a member tray is open for, the chat it was opened from, and what the entry point
/// already knows about them.
struct MemberTrayTarget: Identifiable, Equatable {

    /// The chat a tray was opened from, which decides what the tray may offer.
    enum Place: Equatable {
        /// A group, whose grants, roster and restrictions decide the ⋯ menu and the capsule.
        case group(ConversationID)
        /// A DM, from an `@mention` in it. No group's grants or roster apply; `counterpart` is the
        /// person the DM is with, when known.
        case directMessage(ConversationID, counterpart: UserID?)
    }

    let place: Place
    let userID: UserID
    /// The name and picture the tapped portrait drew, shown until the profile loads.
    var portrait: GroupPortrait?

    init(groupID: ConversationID, userID: UserID, portrait: GroupPortrait? = nil) {
        self.place = .group(groupID)
        self.userID = userID
        self.portrait = portrait
    }

    init(dmID: ConversationID, counterpart: UserID?, userID: UserID) {
        self.place = .directMessage(dmID, counterpart: counterpart)
        self.userID = userID
        self.portrait = nil
    }

    var id: String {
        switch place {
        case .group(let groupID):        "group-\(groupID)-\(userID)"
        case .directMessage(let dmID, _): "dm-\(dmID)-\(userID)"
        }
    }

    /// The group the tray acts in, or nil when it was opened from a DM.
    var groupID: ConversationID? {
        switch place {
        case .group(let groupID): groupID
        case .directMessage:      nil
        }
    }

    /// The origin the member's full profile opens with from this tray, given `heldDMID`, the DM the
    /// viewer holds with them now. From a DM it is the DM's own origin for the person that DM is
    /// with, so the profile's Message returns to it rather than pushing a second copy.
    func profileOrigin(heldDMID: ConversationID?) -> UserProfileOrigin {
        switch place {
        case .group(let groupID):
            return .groupMember(groupID)
        case .directMessage(let dmID, let counterpart):
            return userID == counterpart || heldDMID == dmID ? .directMessage : .mention
        }
    }
}

/// Where a tap on another person in a chat or in a group's info goes.
enum MemberTapRoute: Equatable {
    case tray(MemberTrayTarget)
    case profile

    /// The route for a tap on `userID`'s face or name, seen by `viewerID`, in the group `groupID`
    /// or in a DM when it is nil: the member tray for another member of a group, and the full
    /// profile for the viewer's own entry or anyone in a DM.
    static func resolve(
        userID: UserID,
        viewerID: UserID,
        groupID: ConversationID?,
        portrait: GroupPortrait? = nil
    ) -> MemberTapRoute {
        guard let groupID, userID != viewerID else { return .profile }
        return .tray(MemberTrayTarget(groupID: groupID, userID: userID, portrait: portrait))
    }

    /// The tray for a tapped `@mention` of `userID`, someone other than the viewer, in the chat
    /// `conversationID`: in the group's place when the chat is a group, and otherwise in the DM's,
    /// with `counterpart` the person the DM is with.
    static func mention(
        of userID: UserID,
        in conversationID: ConversationID,
        isGroup: Bool,
        counterpart: UserID?
    ) -> MemberTrayTarget {
        isGroup
            ? MemberTrayTarget(groupID: conversationID, userID: userID)
            : MemberTrayTarget(dmID: conversationID, counterpart: counterpart, userID: userID)
    }
}

/// What the member tray's ⋯ menu offers, and whether its host rows take taps.
struct MemberTrayContent: Equatable {

    /// One row of the ⋯ menu.
    enum MenuRow: Equatable {
        case report
        case restrict
        case lift
        case remove
    }

    let menuRows: [MenuRow]
    /// Whether the menu's rows sit in the host's "In <group>" section.
    let isHostSection: Bool
    /// Whether the host rows take taps: only once the roster confirms the member is in the group.
    let hostRowsEnabled: Bool

    /// The menu for a viewer with moderation `options`, given the roster's `membership` answer.
    static func resolve(options: MemberModerationOptions, membership: MembershipCheck) -> MemberTrayContent {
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
            menuRows: rows,
            isHostSection: options.hasGroupActions,
            hostRowsEnabled: options.hasGroupActions && membership == .confirmed
        )
    }
}

extension MemberTrayContent {

    /// Whether a tap on `row` may act: the row is offered, and a host row also needs the roster's
    /// confirmation.
    func allows(_ row: MenuRow) -> Bool {
        guard menuRows.contains(row) else { return false }
        switch row {
        case .report:                   return true
        case .restrict, .lift, .remove: return hostRowsEnabled
        }
    }

    /// The ⋯ menu in a DM: Report alone, outside any group section, since no group's grants or
    /// roster apply there.
    static let directMessage = MemberTrayContent(menuRows: [.report], isHostSection: false, hostRowsEnabled: false)

    /// The ⋯ rows for `target`, read when a row is picked and again when its follow-up runs: in a
    /// group, from the grants, roster and restrictions held at `date`; in a DM, ``directMessage``.
    @MainActor
    static func live(
        for target: MemberTrayTarget,
        viewerID: UserID,
        sessionContainer: SessionContainer,
        conversationController: ConversationController,
        at date: Date
    ) -> MemberTrayContent {
        let userID = target.userID
        let conversationID: ConversationID
        switch target.place {
        case .group(let groupID):
            conversationID = groupID
        case .directMessage:
            return .directMessage
        }
        let conversation = conversationController.conversation(withID: conversationID)
        let state = conversation?.viewerState
        let options = MemberModerationOptions.resolve(
            canSilence: state?.canSilence ?? false,
            canBan: state?.canBan ?? false,
            isCreator: conversation?.creator == userID,
            isSelf: userID == viewerID,
            isRestricted: sessionContainer.groupRestrictions.silence(of: userID, in: conversationID, at: date) != nil
        )
        let membership = sessionContainer.groupRosters.membership(of: userID, in: conversation)
        return resolve(options: options, membership: membership)
    }
}

/// Whether the viewer has blocked a member, as far as this launch has read the server's block list.
enum MemberTrayBlockState: Equatable {
    /// No refresh has replaced the cached list yet, so a block may be missing from it.
    case unknown
    case blocked
    case notBlocked

    /// The state `blocklist` holds now for `userID`; unknown until a refresh has landed, since a
    /// failed cache read leaves the list empty and the refresh runs on its own schedule.
    @MainActor
    static func of(_ userID: UserID, in blocklist: BlocklistController) -> MemberTrayBlockState {
        guard blocklist.hasRefreshed else { return .unknown }
        return blocklist.isBlocked(userID) ? .blocked : .notBlocked
    }
}

/// The tray's one capsule and where it leads. It reads Message or View Profile, never both, and is
/// never drawn disabled; it starts no payment.
enum MemberTrayCapsule: Equatable {
    /// Message: opens the DM already held with the member.
    case openChat(ConversationID)
    /// Message: opens an empty pending-DM composer, with the private group `rosterProof` as the
    /// membership proof the start takes.
    case startChat(rosterProof: ConversationID)
    /// View Profile: opens the member's full profile.
    case viewProfile

    /// What the capsule reads.
    enum Label: Equatable {
        case message
        case viewProfile

        /// The capsule's title.
        var title: String {
            switch self {
            case .message:     "Message"
            case .viewProfile: "View Profile"
            }
        }
    }

    /// What the capsule reads for this destination.
    var label: Label {
        switch self {
        case .openChat, .startChat: .message
        case .viewProfile:          .viewProfile
        }
    }

    /// The capsule for a member of the group `groupID`: View Profile when the viewer has blocked
    /// them or the block list hasn't been read; else Message to the DM `dmID` when one exists; else Message to a new DM only when the
    /// group is private, the viewer is still in it and the roster confirms both; else View Profile.
    static func resolve(
        block: MemberTrayBlockState,
        dmID: ConversationID?,
        groupID: ConversationID,
        isPrivate: Bool,
        viewerIsMember: Bool,
        memberCheck: MembershipCheck,
        viewerCheck: MembershipCheck
    ) -> MemberTrayCapsule {
        // A block, or one the list may not show yet, is never messaged from the tray; Unblock
        // stays on the full profile.
        switch block {
        case .unknown, .blocked:
            return .viewProfile
        case .notBlocked:
            break
        }
        if let dmID { return .openChat(dmID) }
        // A new DM starts free only on a private group's proof, which the server checks for both.
        guard isPrivate, viewerIsMember, memberCheck == .confirmed, viewerCheck == .confirmed else {
            return .viewProfile
        }
        return .startChat(rosterProof: groupID)
    }

    /// The capsule for someone `@mentioned` in the DM `currentDMID`: View Profile for the person that
    /// DM is with (`isCounterpart`, or `dmID` is that DM), so no chat pushes itself; View Profile
    /// when the viewer has blocked them or the block list hasn't been read; else Message to their
    /// DM `dmID` when one exists; else View Profile. A DM never starts a new DM from the tray.
    static func resolveInDM(
        block: MemberTrayBlockState,
        dmID: ConversationID?,
        currentDMID: ConversationID,
        isCounterpart: Bool
    ) -> MemberTrayCapsule {
        if isCounterpart || dmID == currentDMID { return .viewProfile }
        switch block {
        case .unknown, .blocked:
            return .viewProfile
        case .notBlocked:
            break
        }
        if let dmID { return .openChat(dmID) }
        return .viewProfile
    }

    /// The capsule for `target` from the block list, DMs, membership and roster held now, read when
    /// the tray draws, when the capsule is tapped and when its follow-up runs. A DM's tray reads no
    /// group or roster.
    @MainActor
    static func live(
        for target: MemberTrayTarget,
        viewerID: UserID,
        sessionContainer: SessionContainer,
        conversationController: ConversationController,
        blocklistController: BlocklistController
    ) -> MemberTrayCapsule {
        let userID = target.userID
        let block = MemberTrayBlockState.of(userID, in: blocklistController)
        let dmID = conversationController.tipDMID(withUserID: userID)
        let conversationID: ConversationID
        switch target.place {
        case .group(let groupID):
            conversationID = groupID
        case .directMessage(let currentDMID, let counterpart):
            return resolveInDM(block: block, dmID: dmID, currentDMID: currentDMID, isCounterpart: userID == counterpart)
        }
        let conversation = conversationController.conversation(withID: conversationID)
        let rosters = sessionContainer.groupRosters
        return resolve(
            block: block,
            dmID: dmID,
            groupID: conversationID,
            isPrivate: conversation?.isPrivate ?? false,
            viewerIsMember: conversation.map { conversationController.isMember(of: $0) } ?? false,
            memberCheck: rosters.membership(of: userID, in: conversation),
            viewerCheck: rosters.membership(of: viewerID, in: conversation)
        )
    }
}

/// What the member tray hands back to run once it has gone.
enum MemberTrayFollowUp: Equatable {
    /// Message was tapped; `recipientName` is the name the tray shows, for a new DM's composer.
    case message(recipientName: String)
    case viewProfile
    case report
    case restrict(ModerationTarget)
    case lift(ModerationTarget)
    case remove(ModerationTarget)

    /// The follow-up for a tap on a capsule that read `tapped`, or nil when the capsule held now,
    /// `live`, reads otherwise: the tray then opens nothing and redraws with the new label.
    static func capsuleTap(_ tapped: MemberTrayCapsule.Label, live: MemberTrayCapsule, recipientName: String) -> MemberTrayFollowUp? {
        guard live.label == tapped else { return nil }
        switch tapped {
        case .message:     return .message(recipientName: recipientName)
        case .viewProfile: return .viewProfile
        }
    }
}

/// What the presenter runs for the tray's pick once the tray has gone, checked against what is
/// held at that moment rather than what the tray drew.
enum MemberTrayStep: Equatable {
    case nothing
    case openChat(ConversationID)
    case startChat(PendingDM)
    case viewProfile(UserID)
    case report(UserID)
    case restrict(ModerationTarget)
    case lift(ModerationTarget)
    case remove(ModerationTarget)

    /// The step for `pick` on `userID`, given the capsule and the ⋯ rows held now. A capsule pick
    /// runs only while the capsule still reads what was tapped.
    static func resolve(
        _ pick: MemberTrayFollowUp,
        userID: UserID,
        capsule: MemberTrayCapsule,
        menu: MemberTrayContent
    ) -> MemberTrayStep {
        switch pick {
        case .message(let recipientName):
            switch capsule {
            case .openChat(let dmID):
                return .openChat(dmID)
            case .startChat(let rosterProof):
                return .startChat(PendingDM(recipient: userID, recipientName: recipientName, rosterProof: rosterProof, draft: "", source: .memberTray))
            case .viewProfile:
                return .nothing
            }
        case .viewProfile:
            switch capsule {
            case .viewProfile:          return .viewProfile(userID)
            case .openChat, .startChat: return .nothing
            }
        case .report:
            return menu.allows(.report) ? .report(userID) : .nothing
        case .restrict(let target):
            return menu.allows(.restrict) ? .restrict(target) : .nothing
        case .lift(let target):
            return menu.allows(.lift) ? .lift(target) : .nothing
        case .remove(let target):
            return menu.allows(.remove) ? .remove(target) : .nothing
        }
    }
}

/// The tray a tap on another person opens, in a group or from an `@mention` in a DM: who they are,
/// one capsule that reads Message or View Profile, and a ⋯ menu with Report, or in a group the
/// host's Restrict, Lift Restriction and Remove from Group.
struct MemberTray: View {

    let target: MemberTrayTarget
    /// Hands back what the viewer picked and closes the tray; the presenter runs it once the tray
    /// has gone.
    let accept: (MemberTrayFollowUp) -> Void

    @Environment(SessionContainer.self) private var sessionContainer
    @Environment(ConversationController.self) private var conversationController
    @Environment(BlocklistController.self) private var blocklistController
    @Environment(AppRouter.self) private var router

    @State private var profile: UserProfileViewModel?
    @State private var rosterReadFailed = false
    /// Set once the block list refresh this tray waited on has finished, since `hasRefreshed`
    /// isn't observed and the capsule must redraw when it flips.
    @State private var blocklistSettled = false

    private var session: Session { sessionContainer.session }

    private var conversation: Conversation? {
        target.groupID.flatMap { conversationController.conversation(withID: $0) }
    }

    /// What the roster says about this member. A private group's host rows stay disabled until it
    /// confirms them.
    private var membership: MembershipCheck {
        let held = sessionContainer.groupRosters.membership(of: target.userID, in: conversation)
        return held == .pending && rosterReadFailed ? .failed : held
    }

    /// Whether the roster has yet to confirm this member, before any failed read is counted.
    private var rosterPending: Bool {
        sessionContainer.groupRosters.membership(of: target.userID, in: conversation) == .pending
    }

    private struct RosterCheck: Equatable {
        let target: String
        let isPending: Bool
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

    private var origin: UserProfileOrigin {
        target.profileOrigin(heldDMID: conversationController.tipDMID(withUserID: target.userID))
    }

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
        guard let groupID = target.groupID else { return nil }
        return sessionContainer.groupRestrictions.silence(of: target.userID, in: groupID, at: date)
    }

    private var firstName: String {
        GroupModerationCopy.firstName(of: displayName)
    }

    /// What the host rows act on; nil from a DM, which has no group to act in.
    private var moderationTarget: ModerationTarget? {
        target.groupID.map {
            ModerationTarget(conversationID: $0, userID: target.userID, firstName: firstName, groupName: groupName)
        }
    }

    /// The ⋯ rows `options` and the roster allow in a group, or ``MemberTrayContent/directMessage``.
    private func content(_ options: MemberModerationOptions) -> MemberTrayContent {
        switch target.place {
        case .group:         MemberTrayContent.resolve(options: options, membership: membership)
        case .directMessage: .directMessage
        }
    }

    /// The capsule the block list, DMs, membership and roster held now give this member.
    private var capsule: MemberTrayCapsule {
        _ = blocklistSettled
        return MemberTrayCapsule.live(
            for: target,
            viewerID: session.userID,
            sessionContainer: sessionContainer,
            conversationController: conversationController,
            blocklistController: blocklistController
        )
    }

    var body: some View {
        TimelineView(.everyMinute) { context in
            let options = options(at: context.date)
            let content = content(options)
            ChatMemberTray(
                name: displayName,
                handle: profile?.username?.handle,
                status: status(options, at: context.date),
                note: options.hasGroupActions ? membershipNote : nil,
                action: capsuleAction(capsule.label)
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
        }
        .task(id: RosterCheck(target: target.id, isPending: rosterPending)) {
            // A private group's roster may not be held yet, or may have stopped confirming anyone
            // while the tray is open; the capsule and the host rows wait on it.
            guard target.groupID != nil, rosterPending else { return }
            rosterReadFailed = false
            let answer = await sessionContainer.groupRosters.checkMembership(of: target.userID, in: conversation)
            rosterReadFailed = answer == .failed
        }
        .task {
            // Until a refresh lands the capsule reads View Profile; this joins the one in flight.
            guard !blocklistController.hasRefreshed else { return }
            await blocklistController.refresh()
            blocklistSettled = true
        }
        .task(id: target.id) {
            // A host can reach this tray from a cold launch with nothing read yet.
            guard let groupID = target.groupID, canModerate else { return }
            await sessionContainer.groupRestrictions.refresh(groupID)
        }
    }

    private func status(_ options: MemberModerationOptions, at date: Date) -> String? {
        guard options.showsRestriction, let silence = silence(at: date) else { return nil }
        return GroupModerationCopy.restrictedStatus(silence, now: date)
    }

    /// The line under the disabled host rows once the roster has answered that they can't apply.
    private var membershipNote: String? {
        switch membership {
        case .notMember: return GroupModerationCopy.notInGroup(firstName: firstName)
        case .failed:    return GroupModerationCopy.membershipCheckFailed(firstName: firstName)
        case .confirmed, .pending: return nil
        }
    }

    private func capsuleAction(_ label: MemberTrayCapsule.Label) -> TrayAction {
        TrayAction(label.title) {
            // Checked again on the tap; a capsule whose label has moved redraws and opens nothing.
            guard let action = MemberTrayFollowUp.capsuleTap(label, live: capsule, recipientName: displayName) else { return }
            close(with: action)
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

    // Icons and roles follow the full profile's ⋯ menu.
    @ViewBuilder
    private func menuButton(_ row: MemberTrayContent.MenuRow) -> some View {
        switch row {
        case .report:
            Button(role: .destructive) {
                pick(.report, for: .report)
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
                pick(.restrict) { .restrict($0) }
            } label: {
                Label("Restrict", systemImage: "mic.slash")
            }
            .accessibilityIdentifier("member-tray-restrict")
        case .lift:
            Button {
                pick(.lift) { .lift($0) }
            } label: {
                Label("Lift Restriction", systemImage: "lock.open")
            }
            .accessibilityIdentifier("member-tray-lift")
        case .remove:
            Button(role: .destructive) {
                pick(.remove) { .remove($0) }
            } label: {
                Label("Remove from Group", systemImage: "person.badge.minus")
            }
            .tint(Color.textError)
            .accessibilityIdentifier("member-tray-remove")
        }
    }

    private func close(with action: MemberTrayFollowUp) {
        accept(action)
    }

    /// The ⋯ rows the grants, roster and restrictions allow right now, which may have moved since
    /// the menu was drawn.
    private func liveMenu() -> MemberTrayContent {
        MemberTrayContent.live(
            for: target,
            viewerID: session.userID,
            sessionContainer: sessionContainer,
            conversationController: conversationController,
            at: .now
        )
    }

    /// Hands `action` back for `row` only while the live state still allows that row.
    private func pick(_ row: MemberTrayContent.MenuRow, for action: MemberTrayFollowUp) {
        guard liveMenu().allows(row) else { return }
        close(with: action)
    }

    /// Hands a host row's action on the group's member back, as ``pick(_:for:)`` does.
    private func pick(_ row: MemberTrayContent.MenuRow, _ action: (ModerationTarget) -> MemberTrayFollowUp) {
        guard let moderationTarget else { return }
        pick(row, for: action(moderationTarget))
    }
}

/// The member tray's one pick, from the tap that closes the tray to its run once the tray has gone.
/// Nothing run from here writes to the presenter's target, so a pick still in flight can't close a
/// tray opened since.
@MainActor
final class MemberTrayPicks {

    private var pending: (target: MemberTrayTarget, action: MemberTrayFollowUp)?

    /// Records `action` as the pick of the tray opened for `tray` and closes that tray, only while
    /// `target` still holds it and no pick is waiting; any other pick is dropped.
    func accept(_ action: MemberTrayFollowUp, for tray: MemberTrayTarget, closing target: Binding<MemberTrayTarget?>) {
        guard pending == nil, target.wrappedValue == tray else { return }
        pending = (tray, action)
        target.wrappedValue = nil
    }

    /// The pick of the tray that has just gone, handed back once.
    func take() -> (target: MemberTrayTarget, action: MemberTrayFollowUp)? {
        defer { pending = nil }
        return pending
    }

    /// Runs Lift Restriction on `target` through `lift`, the shipped call and its toast.
    @discardableResult
    func run(lift target: ModerationTarget, with lift: @escaping @MainActor (ModerationTarget) async -> Void) -> Task<Void, Never> {
        Task { await lift(target) }
    }
}

extension View {

    /// Presents the member tray for `target` while it is non-nil, and runs what the tray picked once
    /// it has gone: the DM, the pending-DM composer, the full profile, Report, the Restrict durations,
    /// Lift Restriction or the Remove confirm.
    func memberTray(_ target: Binding<MemberTrayTarget?>) -> some View {
        modifier(MemberTrayPresenter(target: target))
    }
}

private struct MemberTrayPresenter: ViewModifier {

    @Binding var target: MemberTrayTarget?

    @Environment(SessionContainer.self) private var sessionContainer
    @Environment(ConversationController.self) private var conversationController
    @Environment(BlocklistController.self) private var blocklistController
    @Environment(ToastController.self) private var toasts
    @Environment(AppRouter.self) private var router

    /// The tray's pick, held until it has finished closing so the next screen doesn't land under it.
    @State private var picks = MemberTrayPicks()
    @State private var silenceTarget: ModerationTarget?
    @State private var report: ReportRequest?

    private struct ReportRequest: Identifiable {
        let userID: UserID
        var id: UserID { userID }
    }

    func body(content: Content) -> some View {
        content
            .tray(item: $target, onDismiss: runPending) { value in
                MemberTray(target: value) { action in
                    picks.accept(action, for: value, closing: $target)
                }
            }
            .silenceUserSheet($silenceTarget)
            .fullScreenCover(item: $report) { request in
                NavigationStack {
                    ReportFlowScreen(target: .user(request.userID))
                }
            }
    }

    /// Runs the tray's pick for the member the tray was opened for, against the capsule and ⋯ rows
    /// held now, not those the tray drew.
    private func runPending() {
        guard let (trayTarget, action) = picks.take() else { return }
        let userID = trayTarget.userID
        let menu = MemberTrayContent.live(
            for: trayTarget,
            viewerID: sessionContainer.session.userID,
            sessionContainer: sessionContainer,
            conversationController: conversationController,
            at: .now
        )
        let capsule = MemberTrayCapsule.live(
            for: trayTarget,
            viewerID: sessionContainer.session.userID,
            sessionContainer: sessionContainer,
            conversationController: conversationController,
            blocklistController: blocklistController
        )
        let step = MemberTrayStep.resolve(action, userID: userID, capsule: capsule, menu: menu)
        switch step {
        case .nothing:
            break
        case .openChat(let id):
            router.push(.tipConversation(id))
        case .startChat(let dm):
            router.push(.pendingDM(dm))
        case .viewProfile(let profileID):
            let heldDMID = conversationController.tipDMID(withUserID: profileID)
            router.push(.userProfile(profileID, origin: trayTarget.profileOrigin(heldDMID: heldDMID)))
        case .report(let reported):
            report = ReportRequest(userID: reported)
        case .restrict(let moderationTarget):
            silenceTarget = moderationTarget
        case .lift(let moderationTarget):
            let moderator = MemberModerator(
                conversationID: moderationTarget.conversationID,
                sessionContainer: sessionContainer,
                toasts: toasts,
                toastDelay: .milliseconds(600)
            )
            picks.run(lift: moderationTarget) { await moderator.lift($0.userID, firstName: $0.firstName) }
        case .remove(let moderationTarget):
            MemberModerator(conversationID: moderationTarget.conversationID, sessionContainer: sessionContainer, toasts: toasts)
                .confirmRemove(moderationTarget)
        }
    }
}
