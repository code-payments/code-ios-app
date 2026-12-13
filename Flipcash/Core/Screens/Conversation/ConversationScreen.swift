//
//  ConversationScreen.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import PhotosUI
import SwiftUI
import UIKit
import Combine
import FlipcashCore
import FlipcashUI

// Traces when the on-screen conversation is set or cleared — the signal both the receive haptic and
// foreground-banner suppression gate on — so a missed buzz or an unsuppressed banner is traceable.
private let logger = Logger(label: "flipcash.conversation")

/// How a conversation is reached: an existing chat, by its id. A tip DM that doesn't exist yet
/// is reached through the counterpart's profile, not here.
nonisolated enum ConversationContext: Hashable {
    case existing(ConversationID)

    /// Resolves the counterpart's synced contact from the directory — the one
    /// rule the nav title, transcript profile card, and profile page share.
    func resolvedContact(in directory: [ResolvedContact]) -> ResolvedContact? {
        switch self {
        case .existing(let conversationID):
            directory.first { $0.dmChatID == conversationID.data }
        }
    }
}

/// A DM conversation: an iMessage-style transcript over a unified bottom bar
/// (Send Cash beside the composer). Reads live messages from
/// `ConversationController`, which owns the single event stream.
struct ConversationScreen: View {

    let context: ConversationContext

    /// Focus the message field on open so the keyboard comes up. Set only by the
    /// post-tip navigation; every other entry point opens keyboard-closed.
    var openKeyboard: Bool = false

    /// The message a message link opened this chat on, or nil for every other entry point.
    var landing: MessageLanding? = nil

    /// The payment request whose details open over this chat on arrival, or nil.
    var openRequest: PaymentRequestID? = nil

    @Environment(ConversationController.self) private var conversationController
    @Environment(ContactSyncController.self) private var contactSyncController
    @Environment(AppRouter.self) private var router
    @Environment(Session.self) private var session
    @Environment(RatesController.self) private var ratesController
    @Environment(PushController.self) private var pushController
    @Environment(Container.self) private var container
    @Environment(SessionContainer.self) private var sessionContainer
    @Environment(\.scenePhase) private var scenePhase
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var didInitialRead = false
    /// The chat's keyboard, handed to the received-bill flow while this screen is up.
    @State private var keyboardHandle = ChatKeyboardHandle()
    @State private var ticketFlight = TicketFlight()
    @State private var didOpenRequest = false
    /// Non-rendered per-visit state (coordinator, draft restore, opening load) kept out of
    /// SwiftUI `@State` invalidation so Frame 1 renders with the transcript and lifecycle hooks
    /// don't trigger redundant body rebuilds.
    @State private var visit = ConversationVisitState()
    /// Bumped when `visit` swaps its coordinator, so the body redraws with the new one.
    @State private var coordinatorGeneration = 0
    @State private var barModel = ConversationBarModel()
    @State private var composer = ComposerModel()
    /// The group's mention picker for this visit, or `nil` in a DM.
    @State private var mentions: MentionPickerModel?
    /// Seeded from the scene so the title has its full width on the first frame; the measurement
    /// below only corrects it.
    @State private var navBarWidth: CGFloat = UIApplication.shared.firstWindowScene?.coordinateSpace.bounds.width ?? 0
    @State private var presentedCard: ContactCard?
    /// Tickers for the mints the gate's copy names, resolved from mint metadata. Empty until they
    /// land, and for every ungated chat.
    @State private var mintNames: [PublicKey: String] = [:]
    /// Whether a `JoinChat` is in flight, so the gate panel's button stops taking taps. The join has
    /// no other UI state — it either seats membership, which re-resolves the gate, or it alerts.
    @State private var isJoiningChat = false
    /// Whether the encryption explainer opened from the transcript's marker is showing.
    @State private var isShowingEncryptionInfo = false
    /// Whether the group-ready card's Invite People sheet is up.
    @State private var isInviting = false
    /// Whether the group-ready card's row is held in the transcript. It is set while the card shows
    /// and cleared once its exit has run, so the row is still there on the render where the card
    /// stops showing and the exit plays; the plain delete follows.
    @State private var messageReport: MessageReportRequest?
    @State private var silenceTarget: ModerationTarget?
    @State private var memberTrayTarget: MemberTrayTarget?
    /// The instant ``gate`` judges a timed silence against. A silence lapses with no event, so
    /// ``silenceExpiry`` moves this to the end and the composer returns without reopening the chat.
    @State private var silenceClock = Date.now
    @State private var messageShare: MessageShareRequest?
    /// Whether `Group: Gate Shown` has gone out for this visit. The destination is keyed by
    /// conversation ID, so a new push is a new visit; a return from a pushed screen is not.
    @State private var didReportGate = false
    /// The stable id and pill set the picker sheet is open for, or nil.
    @State private var reactionPickerRequest: ReactionPickerRequest?
    /// The paid reaction whose sheet is open, once the "$" picker has chosen its emoji.
    @State private var paidReactionTarget: ReactionBoostTarget?
    /// The Send Back offer whose confirm sheet is open.
    @State private var sendBackOffer: SendBackOffer?
    /// The group send whose card was tapped, shown in the details sheet.
    @State private var groupSendDetails: GroupSendDetails?
    /// The payment request whose details sheet is open.
    @State private var paymentRequestDetails: PaymentRequestSelection?
    /// Pays a request from its ticket's Pay button, in the Pay tray.
    @State private var ticketPayFlow = PaymentRequestPayFlow()
    /// The pin bar's measured height, reserved at the transcript's top; 0 while hidden.
    @State private var pinBarHeight: CGFloat = 0
    /// The pinned list sheet and the jump a row asks for.
    @State private var pinnedList = PinnedMessagesPresentation()
    /// Whether a private group's Money sheet (Send or Request) is open.
    @State private var isShowingMoneyActions = false
    /// Whether this tip DM's seal has been verified as buildable before offering Request Money.
    @State private var dmSealReady = false
    /// In-flight DM seal check triggered by "$"; cancelled on disappear so leaving the chat can
    /// never present the previous conversation's Send or Request flow.
    @State private var dmSealCheckTask: Task<Void, Never>?
    /// The invite trays for non-members this screen's messages @mention; made on the first send.
    @State private var mentionInvites: MentionInviteOffers?
    /// The deposit screen an invite tray's `Add More Cash` asked for, opened once the tray has gone.
    @State private var mentionInviteDeposit: PublicKey?
    /// The Money sheet's choice, run once that sheet has gone so the next one can present.
    @State private var pendingMoneyAction: MoneyAction?
    /// Whether the Request Money flow is open.
    @State private var isShowingRequestMoney = false
    /// Where the money menu opens from, the composer's `$`; nil while the menu is closed.
    @State private var moneyMenuAnchor: CGRect?
    /// The stable id, pill set, and long-pressed emoji the reactors sheet is open for, or nil.
    @State private var reactorsRequest: ReactorsRequest?
    /// A reactor whose profile opens once the reactors sheet has finished dismissing.
    @State private var pendingReactorProfile: UserID?
    /// The `@handle` being looked up after a tap, or nil. Taps while one is in flight are dropped,
    /// so a slow lookup cannot push the same profile twice.
    @State private var tappedMention: Username?

    /// The latest request to scroll to a linked message; each new one scrolls once.
    @State private var messageJump: MessageJump?
    /// The landing last acted on, so a reload doesn't jump again while a new link into this
    /// already-open chat (same screen identity, new `landing`) still does.
    @State private var landedOn: MessageLanding?
    /// The chat the back chip returns to, or nil while it is hidden. Set by a landing from another
    /// chat; the chip stays until it is tapped or the reader leaves this chat.
    @State private var backChipTarget: ConversationID?

    /// The join-requests anchor's measured height, reserved at the transcript's top; 0 while hidden.
    @State private var anchorHeight: CGFloat = 0
    /// Whether the keyboard is up, which holds the update toast back.
    @State private var isKeyboardUp = false


    /// This conversation's id when the viewer hosts it as a private group; the anchor is host-only.
    private var hostedConversationID: ConversationID? {
        guard let conversationID,
              let conversation = conversationController.conversation(withID: conversationID),
              conversation.isPrivate,
              conversation.creator == conversationController.selfUserID else { return nil }
        return conversationID
    }

    /// Pending join requests the anchor shows, newest first; empty for anyone but the host.
    private var hostRequests: [LobbyMember] {
        hostedConversationID.map { sessionContainer.hostedLobbies.requests(for: $0) } ?? []
    }

    /// Where the title starts: clear of the back button.
    static let titleLeadingInset: CGFloat = 72
    /// Where the title ends: the bar's trailing margin, since nothing sits on that side.
    static let titleTrailingInset: CGFloat = 16

    /// The synced contact for the counterpart, resolved live from the directory
    /// so a `dmChatID` stored after the first payment flows in. Falls back to
    /// the pushed snapshot when the directory hasn't resolved yet.
    private var contact: ResolvedContact? {
        context.resolvedContact(in: contactSyncController.resolvedContacts.onFlipcash)
    }

    private var coordinator: ConversationLoadCoordinator? { visit.coordinator }

    private var conversationID: ConversationID? {
        switch context {
        case .existing(let conversationID):
            return conversationID
        }
    }

    /// The tip DM counterpart, when this conversation is a tip DM.
    private var tipCounterpart: ConversationMember? {
        if let conversationID,
           let conversation = conversationController.conversation(withID: conversationID),
           conversation.type == .tipDm {
            return conversation.counterpart(excluding: conversationController.selfUserID)
        }
        return nil
    }

    /// Who Send Cash pays: the tip counterpart in a tip DM, the chat itself in
    /// a group, the synced address-book contact when there is one, otherwise a
    /// target built from the counterpart's shared phone number so a chat with a
    /// non-contact can still receive cash. `nil` when none of those resolve.
    private var sendTarget: SendTarget? {
        if let contact, tipCounterpart == nil {
            return .contact(contact)
        }
        guard let conversationID else { return nil }
        return SendTarget(
            conversation: conversationController.conversation(withID: conversationID),
            dmChatID: conversationID.data,
            selfUserID: conversationController.selfUserID
        )
    }

    /// For a tip DM, all counterpart taps open the profile screen — even when
    /// the counterpart is also an address-book contact. A group has no counterpart, so the same
    /// taps open the chat's own profile instead.
    private var profileTapAction: (() -> Void)? {
        if let group = groupConversation {
            return {
                Analytics.groupInfoOpened(
                    memberCount: group.rosterSummary.memberCount,
                    isMember: conversationController.isMember(of: group)
                )
                router.push(.chatProfile(group.id, origin: .chat))
            }
        }
        guard let userID = tipCounterpart?.userID else { return nil }
        return { router.push(.userProfile(userID, origin: .directMessage)) }
    }

    /// Tapping a face in the gutter or a member's name in a system line opens the member tray in a
    /// group, and the profile for the viewer's own entry or in a DM — the same screen the
    /// counterpart's own card opens there.
    private func openAuthor(_ userID: UserID) {
        let route = MemberTapRoute.resolve(
            userID: userID,
            viewerID: session.userID,
            groupID: groupConversation != nil ? conversationID : nil
        )
        switch route {
        case .tray(let target):
            memberTrayTarget = target
        case .profile:
            router.push(.userProfile(userID, origin: groupMemberOrigin))
        }
    }

    /// Where a profile opened from this transcript says it came from. Only a group has members.
    private var groupMemberOrigin: UserProfileOrigin {
        conversationID.map(UserProfileOrigin.groupMember) ?? .directMessage
    }

    /// Tapping the title opens the counterpart's contact card: their address-book
    /// card when they're a contact, otherwise the native "Add to Contacts" sheet
    /// seeded with their number. For a tip DM, opens the profile screen instead.
    /// Inert only when neither a contact nor a phone number is known.
    private var titleTapAction: (() -> Void)? {
        if let profileTapAction { return profileTapAction }
        guard groupConversation == nil, contact != nil || addableContactPhone != nil else { return nil }
        return { openContactCard() }
    }

    /// The counterpart's phone number when they're NOT yet an address-book
    /// contact — the seed for the native "Add to Contacts" sheet. Tip DMs
    /// never expose one; their counterpart is known by profile only.
    private var addableContactPhone: String? {
        guard contact == nil, case .contact(let target)? = sendTarget else { return nil }
        return target.phoneE164
    }

    /// Whether this DM passes the tip-DM and encryption-policy checks for Request/Send, before
    /// verifying that a seal can be built for it.
    private var dmRequestEligible: Bool {
        guard let conversationID else { return false }
        return PaymentRequestAudience.dm(in: conversationController.conversation(withID: conversationID), title: title, canSeal: true) != nil
    }

    /// Who Request Money asks in this DM, when "$" opens the Request/Send sheet here; nil in a group,
    /// a contact DM, or a tip DM that can't carry a request or has no seal, where "$" does what it
    /// did before.
    private var dmRequestAudience: PaymentRequestAudience? {
        guard let conversationID else { return nil }
        return PaymentRequestAudience.dm(in: conversationController.conversation(withID: conversationID), title: title, canSeal: dmSealReady)
    }

    private var title: String {
        if let conversationID {
            return conversationController.displayName(forConversationID: conversationID)
        }
        return contact?.displayName ?? ConversationController.fallbackCounterpartName
    }

    /// The chat's participation rules weighed against the signed-in user: what the bottom of the
    /// screen draws, and whether the transcript is readable at all. `.open` for a chat with no rules.
    ///
    /// Not limited to groups: the server sends rules on some DMs too — the Flipcash account's DM
    /// carries a `never` speaker rule — and a DM participant is always a member, so its speaker
    /// rules close the composer the same way a group's do.
    ///
    /// Recomputed on each observation tick rather than cached, so a balance that crosses the
    /// requirement — or a rate that finally loads — opens the chat without a reopen.
    /// The bubble's "Update Flipcash" action, offered whenever the store has a newer version.
    private var updateAction: ChatBubbleAction? {
        let updates = container.updateAvailability
        guard updates.newerVersion != nil else { return nil }
        return ChatBubbleAction(title: "Update Flipcash") { updates.openStore() }
    }

    private var gate: ConversationGatePresentation {
        guard let conversationID,
              let conversation = conversationController.conversation(withID: conversationID)
        else {
            return awaitingMetadata ? .undetermined : .open
        }
        return conversationGatePresentation(gateVerdicts, isMember: conversationController.isMember(of: conversation))
            .silenced(by: conversation.viewerState?.silence, at: silenceClock)
    }

    /// The silence the viewer is under, when the host has set one that hasn't lapsed.
    private var activeSilence: ConversationSilenceState? {
        guard let conversationID,
              let silence = conversationController.conversation(withID: conversationID)?.viewerState?.silence,
              silence.isActive(at: silenceClock)
        else { return nil }
        return silence
    }

    /// Whether this chat's rules are simply unknown, rather than absent.
    ///
    /// A chat opened by its id — every invite link and every group push — is not in the store until
    /// `GetChat` lands, and ``groupConversation`` is nil for the whole of that round trip. Reading
    /// that nil as "not a group, so nothing to gate" is what would draw a readable transcript and a
    /// live composer over a chat the viewer may not be allowed to read at all. A tip DM is excluded
    /// because its chat genuinely does not exist yet: nothing is being withheld, and the first tip
    /// is what creates it.
    private var awaitingMetadata: Bool {
        guard let conversationID else { return false }
        return conversationController.conversation(withID: conversationID) == nil
    }

    /// The rule verdicts behind ``gate``.
    private var gateVerdicts: ConversationGate {
        guard let conversationID,
              let conversation = conversationController.conversation(withID: conversationID)
        else { return .open }
        return conversationGate(
            session: session,
            rules: conversation.rules,
            creator: conversation.creator,
            rates: ratesController.cachedRates
        )
    }

    /// This chat when it is a group, else nil — the single test every group surface on this screen
    /// branches on, so none of them can disagree about what a group is.
    /// The viewer's mute on this chat, or nil while it is audible or before the chat exists locally.
    private var viewerMute: ConversationMuteState? {
        guard let conversationID else { return nil }
        return conversationController.conversation(withID: conversationID)?.viewerState?.mute
    }

    private var groupConversation: Conversation? {
        guard let conversationID,
              let conversation = conversationController.conversation(withID: conversationID),
              conversation.type == .group
        else { return nil }
        return conversation
    }

    /// The chat whose payment requests this screen polls: a group or a tip DM. A contact DM draws no
    /// request cards, so it polls nothing.
    private var requestChatID: ConversationID? {
        guard let conversationID,
              let conversation = conversationController.conversation(withID: conversationID)
        else { return nil }
        switch conversation.type {
        case .group, .tipDm: return conversationID
        case .contactDm: return nil
        }
    }

    /// The group's roster, or empty for every DM. The transcript names its authors from this, and
    /// their pictures are fetched for it.
    private var groupMembers: [ConversationMember] {
        groupConversation?.members ?? []
    }

    /// The people the transcript attributes its rows to — the window's senders, named by the chat's
    /// own roster where it carries them and by the local cache where it does not. Their pictures are
    /// fetched for this, and their avatar bytes read back for it.
    private var attributedMembers: [ConversationMember] {
        coordinator?.attributedMembers ?? []
    }

    /// The window's senders no roster and no cached profile could name. Fetched by user id, which
    /// is public, so a group larger than the subset its metadata embeds still names every row.
    private var unattributedSenders: [UserID] {
        coordinator?.unattributedSenders ?? []
    }

    /// "12 people" under the title, or nil for a DM, which has no count worth stating.
    ///
    /// From ``ConversationRosterSummary/memberCount``, not `members.count`: the roster a large group
    /// embeds is only a subset, so counting it would under-report the chat.
    private var titleSubtitle: String? {
        groupConversation?.rosterSummary.peopleCount
    }

    /// Whether the group-ready card belongs in the transcript right now.
    private var showsInviteCard: Bool {
        GroupReadyCard.isShown(groupConversation)
    }

    /// The loaded transcript with the group-ready card ahead of it, as the oldest row, while it
    /// shows. When it stops, the row is deleted and the transcript plays the card's exit.
    private var transcriptItems: [ChatItem] {
        let items = coordinator?.items ?? []
        guard showsInviteCard else { return items }
        let card = ChatItem.inviteCard(
            groupName: groupConversation?.title ?? "",
            style: .emptyState
        )
        return [card] + items
    }

    private func openInvite() {
        Analytics.groupInviteSheetOpened(
            source: .chat,
            memberCount: groupConversation?.rosterSummary.memberCount ?? 0
        )
        if let conversationID {
            afterKeyboardLowered { router.presentInvitePeople(conversationID) }
        } else {
            afterKeyboardLowered { isInviting = true }
        }
    }

    /// The group's own picture, fetched under the chat's access context rather than any member's.
    private var groupAvatarSubject: ProfileAvatarStore.AvatarSubject? {
        groupConversation.map { .chat($0.id) }
    }

    /// Avatar bytes for the group's members, keyed by user id.
    ///
    /// Resolved here, in the view, rather than in the mapper: `ConversationLoadCoordinator.Inputs`
    /// is byte-compared on every observation tick and the mapped rows are persisted to the shared
    /// app-group container in the clear, so thumbnails must not travel that way. Reading the store
    /// from `body` is also what makes a landing picture redraw the gutter — the dependency is the
    /// point.
    private var authorAvatars: [UserID: Data] {
        var avatars: [UserID: Data] = [:]
        for member in attributedMembers {
            guard let userID = member.userID,
                  let data = sessionContainer.profileAvatars.data(for: userID) else { continue }
            avatars[userID] = data
        }
        // A group ticket the viewer paid draws their face too; no row is attributed to them.
        let viewerID = sessionContainer.session.userID
        if let data = sessionContainer.profileAvatars.data(for: viewerID) {
            avatars[viewerID] = data
        }
        return avatars
    }

    /// The transcript's rows, with the group's own card in front of them.
    ///
    /// The mint the gate's requirement names, when it names one. A requirement with no mint applies
    /// across every holding, so there is no single token to buy.
    private var gateMint: PublicKey? {
        switch gate {
        case .open, .undetermined:          return nil
        case .join(let requirement):        return requirement.flatMap(Self.mint(of:))
        case .blocked(let requirement):     return Self.mint(of: requirement)
        case .readOnly(let requirement):    return Self.mint(of: requirement)
        }
    }

    /// The mints the gate's copy has to name: the requirement's, when it names one.
    private var gateMints: [PublicKey] {
        gateMint.map { [$0] } ?? []
    }

    /// Ticker for the requirement the panel names, once its metadata lands.
    private var gateMintName: String? { gateMint.flatMap { mintNames[$0] } }

    /// How much more the gate's minimum asks the user to hold, for the panel's Buy button.
    private var gateShortfall: FiatAmount? {
        let requirement: ConversationGateRequirement
        switch gate {
        case .open, .undetermined, .join:   return nil
        case .blocked(let r), .readOnly(let r): requirement = r
        }
        switch requirement {
        case .minimumBalance(let amount, let mint):
            return balanceShortfall(of: amount, mint: mint, holdings: session, rates: ratesController.cachedRates)
        case .staff, .never, .creator, .unsupported, .silenced:
            return nil
        }
    }

    private static func mint(of requirement: ConversationGateRequirement) -> PublicKey? {
        switch requirement {
        case .minimumBalance(_, let mint):  mint
        case .staff, .never, .creator, .unsupported, .silenced:  nil
        }
    }

    /// The newest server-confirmed message — what the receive buzz and mark-read track. A system
    /// message is included; ``ConversationMessage/buzzesOnReceive(selfUserID:)`` withholds only the buzz. Optimistic
    /// pending sends render after the confirmed run, so they must not drive these signals (an unresolved
    /// send would otherwise sit at the transcript's tail and mask incoming messages).
    private var latestConfirmedMessage: ConversationMessage? {
        guard let conversationID else { return nil }
        return conversationController.lastConfirmedMessage(for: conversationID)
    }

    /// The transcript and its bar, configured from this screen's state.
    ///
    /// Split out of `body` so the argument list and the modifier chain below it are two expressions
    /// rather than one. Together they are more than the type checker will finish — it gives up on
    /// CI, where it is working against a tighter budget than on a dev machine.
    ///
    /// `gate` is passed in rather than read here so it stays resolved once per `body`, and so the
    /// closures below keep capturing the same value they always did.
    private func transcript(
        gate: ConversationGatePresentation,
        pagesHistory: Bool
    ) -> ChatScreenRepresentable {
        #if DEBUG
        ChatTypingBenchmarkProbe.count(.screenBody)
        #endif
        return ChatScreenRepresentable(
            items: transcriptItems,
            // Paging history for a chat the server hasn't created yet fetches
            // against an id it doesn't know and error-reports.
            onReachTop: { if pagesHistory { coordinator?.reachedTop() } },
            onRetry: retry,
            onCashCardTap: openCurrencyInfo,
            onPaymentRequestTap: { data in
                afterKeyboardLowered { paymentRequestDetails = PaymentRequestSelection(id: PaymentRequestID(data: data)) }
            },
            onPaymentRequestPay: { data in
                afterKeyboardLowered { payFromTicket(PaymentRequestID(data: data)) }
            },
            onSendBack: { id in afterKeyboardLowered { tapSendBack(id) } },
            onOpenURL: openLink,
            onMentionTap: openMention,
            onShareProfile: shareProfile,
            ownProfile: ownProfile,
            onLinkCardTap: openLinkCard,
            linkCardSource: sessionContainer.linkCardFeed,
            updateAction: updateAction,
            toasts: container.toasts,
            onEncryptionMarkerTap: { isShowingEncryptionInfo = true },
            onInviteCardTap: openInvite,
            onAuthorTap: openAuthor,
            onAuthorAvatarTap: openAuthor,
            onMessageAction: handleMessageAction,
            onQuoteTap: jumpToQuote,
            onMessagesSeen: markSeen,
            reportsReads: reportsReads(gate: gate),
            // The badge object, not its count: the count moves with every row the reader passes,
            // and reading it here would re-run this whole body for each one.
            jumpBadge: coordinator?.jumpBadge,
            onUserScrollBegan: { coordinator?.jumpBadge.userDidScroll() },
            onReactionTap: toggleReaction,
            onReactionLongPress: openReactors,
            onReactionAdd: openReactionPicker,
            onReactionBoost: openPaidReactions,
            reactionStripEntries: reactionStripEntries,
            onReactionStripSelect: toggleReaction,
            onReactionStripAdd: openReactionPicker,
            showsSendCash: sendTarget != nil,
            conversationID: conversationID,
            symbol: ratesController.balanceCurrency.compactSymbol,
            onSendCash: sendCash,
            conversationController: conversationController,
            barModel: barModel,
            composer: composer,
            editingStableID: composer.editingStableID,
            focusOnAppear: openKeyboard,
            gate: gate,
            // A viewer the gate refuses is refused the read too, so a blocked chat they have no
            // history of has nothing under its blur. The shapes stand in for what they are not
            // allowed to see —
            // which is why this reads `withholdsTranscript` and not `obscuresTranscript`: a chat
            // whose rules haven't landed yet is blurred without yet refusing anything.
            // Also stands in while an empty transcript's first load is out, so a chat with nothing
            // cached opens on the placeholder and paints once with its history, except under the
            // group-ready card.
            showsGatePlaceholder: GroupReadyCard.showsGatePlaceholder(
                withholdsTranscript: gate.withholdsTranscript,
                didInitialRead: didInitialRead,
                transcriptIsEmpty: coordinator?.items.isEmpty ?? true,
                cardShown: showsInviteCard
            ),
            gateMintName: gateMintName,
            gateShortfall: gateShortfall,
            gateDisplayCurrency: ratesController.displayCurrency,
            onGateAddFunds: addFunds,
            onGateJoin: joinChat,
            isJoiningChat: isJoiningChat,
            mentions: mentions,
            mentionInvites: mentionInvites,
            authorAvatars: authorAvatars,
            acceptsMedia: acceptsMedia,
            onCameraCapture: stageCapturedPhoto,
            onPhotosAdded: stageAddedPhotos,
            onImagesDropped: stageProvidedImages,
            onTextSent: offerMentionInvites,
            onImagesPasted: stageProvidedImages,
            mintMediaURL: mintMediaURL,
            mediaBlobDecrypt: mediaBlobDecrypt,
            onMediaTap: openMediaViewer,
            transcriptTopInset: Self.transcriptTopInset(slots: [anchorHeight, showsPinBar ? pinBarHeight : 0]),
            messageJump: messageJump,
            keyboardHandle: keyboardHandle,
            ticketFlight: ticketFlight
        )
    }

    /// Whether the chat takes photos: any chat this device has a record of, encrypted or not. False
    /// until the record loads, so the menu never offers a photo before the chat is known.
    private var acceptsMedia: Bool {
        ChatMediaGate.acceptsMedia(conversationID.flatMap(conversationController.conversation(withID:)))
    }

    /// Uploads chat photos on behalf of the signed-in owner, encrypted for the chat when it encrypts.
    private var mediaUploader: ChatMediaUploader {
        let controller = conversationController
        let conversationID = conversationID
        var uploader = ChatMediaUploader(blob: SessionChatMediaBlobStore(session: session, flipClient: container.flipClient))
        uploader.seal = {
            guard let conversationID else { return nil }
            return try await controller.photoSeal(for: conversationID)
        }
        return uploader
    }

    /// Stages photos added from the photo card in the order they were selected, returning the chip
    /// the first became when its image was already loaded. The rest stage as they finish loading.
    private func stageAddedPhotos(
        _ items: [PhotosPickerItem],
        preloader: ChatPhotoPreloader<PhotosPickerItem>
    ) -> ComposerChip.ID? {
        ChatPhotoStaging.stageAdded(
            items,
            into: composer,
            uploader: mediaUploader,
            loaded: preloader.loadedImage(for:),
            load: preloader.image(for:)
        ).handOff
    }

    /// Stages images dropped on or pasted into the composer, in order, as if picked from the
    /// library. The bar refuses them up front when the chat takes no photos; the gate here covers a
    /// chat that stopped taking them between the drop or paste and this call.
    private func stageProvidedImages(_ providers: [NSItemProvider]) {
        guard acceptsMedia else { return }
        let composer = composer
        let uploader = mediaUploader
        Task {
            await ChatPhotoStaging.stageProvided(providers, into: composer, uploader: uploader)
        }
    }

    /// Stages a photo taken with the inline camera, returning the chip it became.
    private func stageCapturedPhoto(_ capture: ChatCameraCapture) -> ComposerChip.ID? {
        composer.stageChip(image: capture.image, preview: capture.preview, uploader: mediaUploader)?.id
    }

    /// Opens a tapped photo full screen, zooming out of its row, with react, reply, save and forward.
    /// The transcript only hands over a request for a photo the viewer may see, so nothing here can
    /// open or download a BlurHash-only one.
    private func openMediaViewer(_ request: ChatMediaViewerRequest) {
        guard var presenter = UIApplication.shared.currentKeyWindow?.rootViewController else { return }
        while let presented = presenter.presentedViewController {
            presenter = presented
        }
        let viewer = ChatMediaViewerController(
            request: request,
            onReply: { handleMessageAction($0, .reply) },
            onForward: { handleMessageAction($0, .forward) },
            onSave: { image, original in try await PhotoLibrary.save(image: image, original: original) },
            onReact: { stableID, emoji in toggleReaction(stableID, emoji: emoji) },
            onMoreReactions: { openReactionPicker($0) },
            reactionEntries: { stableID in reactionStripEntries(forStableID: stableID) }
        )
        presenter.present(viewer, animated: true)
    }

    /// Mints a download URL for a photo in this chat, read through the chat's access context.
    /// Decrypts this chat's end-to-end encrypted photos with the key its messages open with.
    private var mediaBlobDecrypt: () async -> ChatMediaURLResolver.BlobDecrypt? {
        { [controller = conversationController, conversationID] in
            guard let conversationID else { return nil }
            return await controller.mediaBlobDecrypt(for: conversationID)
        }
    }

    private var mintMediaURL: (BlobID) async throws -> BlobDownloadLink? {
        { [flipClient = container.flipClient, owner = session.ownerKeyPair, conversationID] blobID in
            guard let conversationID else { return nil }
            return try await flipClient.blobDownloadLink(blobID: blobID, owner: owner, accessContext: .chatMessage(conversationID))
        }
    }

    var body: some View {
        // Builds the first coordinator before Frame 1 reads `transcriptItems`; replacing it on an id
        // change is left to `.onChange`, since that commits a read pointer and must not run in body.
        _ = coordinatorGeneration
        _ = visit.firstCoordinator(for: conversationID, make: makeCoordinator)
        // The UIKit transcript hosts the bar internally and owns all keyboard handling, so there's
        // no SwiftUI `.safeAreaInset` bar here.
        //
        // The gate is resolved once here and passed down. It has to be: the transcript calls
        // `onReachTop` on every scroll frame it spends near the top, and reading `gate` re-evaluates
        // the chat's rules against the balance and the rate table each time.
        let gate = self.gate
        let pagesHistory = !gate.obscuresTranscript
        // Stages, rather than one chain. A getter is a single type-check budget however many
        // statements it holds, and this chain is more than the compiler will finish inside one —
        // it gives up on CI, where the budget is tighter than on a dev machine. A function each
        // gives them a budget each.
        return lifecycle(
            presentation(
                loads(
                    chrome(transcript(gate: gate, pagesHistory: pagesHistory))
                )
            ),
            gate: gate
        )
    }

    /// Framing, background, and the navigation bar's own contents.
    private func chrome(_ content: some View) -> some View {
        content
        #if DEBUG
        .task(id: conversationID) {
            guard let conversationID else { return }
            await ChatTypingBenchmark.runIfRequested(
                controller: conversationController,
                conversationID: conversationID,
                selfUserID: conversationController.selfUserID,
                members: { groupMembers.compactMap(\.userID) + attributedMembers.compactMap(\.userID) + unattributedSenders }
            )
        }
        #endif
        .animation(.default, value: reactionToastText)
        .animation(.default, value: backChipTarget)
        .animation(.default, value: hostRequests.map(\.userID))
        .task(id: hostedConversationID) {
            guard let hostedConversationID else { return }
            await sessionContainer.hostedLobbies.refresh(hostedConversationID)
            for member in hostRequests.prefix(3) {
                await sessionContainer.profileAvatars.load(userID: member.userID, picture: member.profile?.profilePicture)
            }
        }
        .onAppear {
            // Coming back from Join Requests: the visit's task doesn't rerun on a pop.
            guard let hostedConversationID else { return }
            Task { await sessionContainer.hostedLobbies.refresh(hostedConversationID) }
        }
        .onChange(of: conversationController.reactions.error) { _, _ in
            scheduleReactionErrorDismissal()
        }
        .sheet(item: $pinnedList.request, onDismiss: {
            if let messageID = pinnedList.takePendingJump() { land(on: messageID) }
        }) { request in
            pinnedListSheet(request)
        }
        .sheet(item: $reactionPickerRequest) { request in
            EmojiPickerSheet(
                recents: sessionContainer.recentReactions.row(limit: RecentReactionsStore.pickerRowLimit, undrawable: ReactionEmojiCache.shared.undrawable)
            ) { emoji in
                if let conversationID {
                    conversationController.reactions.toggle(emoji, messageID: request.messageID, in: conversationID)
                }
                reactionPickerRequest = nil
            }
            .presentationDetents([.medium, .large])
            .presentationDragIndicator(.visible)
        }
        .sheet(item: $groupSendDetails) { details in
            GroupSendDetailsSheet(
                details: liveGroupSendDetails(details),
                openToken: { mint in
                    Analytics.tokenInfoOpened(from: .openedFromChat, mint: mint)
                    router.push(.currencyInfo(mint))
                },
                openProfile: { userID in
                    router.push(.userProfile(userID, origin: groupMemberOrigin))
                }
            )
            .task {
                if let conversationID { await sessionContainer.groupRosters.refresh(conversationID) }
            }
        }
        .task(id: didInitialRead) {
            // Once, when the chat has loaded, so the details come up over the chat rather than the push.
            guard didInitialRead, let openRequest, !didOpenRequest else { return }
            didOpenRequest = true
            paymentRequestDetails = PaymentRequestSelection(id: openRequest)
        }
        .paymentRequestPaySheet(ticketPayFlow)
        .fullScreenCover(item: $paymentRequestDetails) { selection in
            PaymentRequestDetailsScreen(requestID: selection.id, draftInChat: { chatID, text in
                // Only into this chat, and only into an empty composer, as a stored draft would be.
                guard chatID == conversationID else { return }
                composer.restore(ChatDraft(text: text))
            })
                // The cover's own hold: the screen's presenter may disappear underneath it.
                .holdsAccessKeyBackupPrompt()
        }
        .overlay {
            if #available(iOS 26, *), let moneyMenuAnchor {
                AnchoredMoneyMenu(
                    anchor: moneyMenuAnchor,
                    symbol: ratesController.balanceCurrency.compactSymbol,
                    canSend: groupConversation?.rosterSummary.mayHaveOthers ?? true,
                    onPick: pickMoneyAction,
                    onClosed: {
                        self.moneyMenuAnchor = nil
                        // Swapped back in one frame, under the menu's `$` drawn in the same place.
                        withTransaction(Transaction(animation: nil)) { barModel.hidesCashButton = false }
                    }
                )
                .onAppear { withTransaction(Transaction(animation: nil)) { barModel.hidesCashButton = true } }
                // Appears as the `$` itself; only a menu dropped from outside fades.
                .transition(.asymmetric(insertion: .identity, removal: .opacity))
            }
        }
        .sheet(isPresented: $isShowingMoneyActions, onDismiss: runPendingMoneyAction) {
            MoneyActionsSheet(
                audience: dmRequestAudience ?? .group,
                sendMoney: { pendingMoneyAction = .send },
                requestMoney: { pendingMoneyAction = .request }
            )
        }
        .tray(isPresented: $isShowingRequestMoney) {
            if let conversationID {
                PaymentRequestCreateTray(conversationID: conversationID, audience: dmRequestAudience ?? .group)
                    .holdsAccessKeyBackupPrompt()
                    .environment(\.ticketFlight, ticketFlight)
            }
        }
        .sheet(item: $paidReactionTarget) { target in
            PaidReactionSheet(target: target, selfReactions: selfReactions(on: target.messageID))
        }
        .sheet(item: $sendBackOffer) { offer in
            SendBackSheet(offer: offer) { offer in
                _ = await coordinator?.sendBack?.confirm(offer)
            }
        }
        .sheet(item: $reactorsRequest, onDismiss: {
            guard let userID = pendingReactorProfile else { return }
            pendingReactorProfile = nil
            router.push(.userProfile(userID, origin: groupConversation == nil ? .directMessage : groupMemberOrigin))
        }) { request in
            ReactorsSheet(pills: request.pills, model: request.model) { userID in
                pendingReactorProfile = userID
                reactorsRequest = nil
            }
        }
        // Tied to the screen, so leaving mid-lookup cancels the push rather than landing a profile
        // on whatever screen is up by then. The lookup itself carries on and warms the memo.
        .task(id: tappedMention) {
            guard let username = tappedMention else { return }
            let lookup = await sessionContainer.linkCardFeed.person(.username(username))
            guard !Task.isCancelled else { return }
            tappedMention = nil
            open(MentionTapDestination.destination(for: lookup), for: username)
        }
        .ignoresSafeArea(.keyboard)
        // Extend the transcript under the navigation bar so content scrolls beneath it — that's
        // what lets the iOS 26 toolbar scroll-edge effect materialize. The collection view keeps a
        // top content inset (it adjusts for the safe area) so messages stay readable below the bar.
        //
        // The bottom too, so the transcript runs under the home indicator and the composer's fade
        // reaches the display's bottom edge. The screen still holds the bar clear of the home
        // indicator itself — see `KeyboardFloor`.
        .ignoresSafeArea(.container, edges: [.top, .bottom])
        // After the safe-area escape, not before: an overlay inside it would start at the top of the
        // display, under the status bar, rather than below the navigation bar.
        .overlay(alignment: .top) {
            VStack(spacing: 8) {
                if let backChipTarget {
                    MessageLinkBackChip(title: conversationController.displayName(forConversationID: backChipTarget)) {
                        if landing?.isOverReturnChat == true {
                            router.popTopmost()
                        } else {
                            router.navigate(to: .tipConversation(backChipTarget))
                        }
                    }
                    // 10pt under the bar, with the stack's own 8.
                    .padding(.top, 2)
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
                if !hostRequests.isEmpty, let conversationID {
                    JoinRequestsAnchor(
                        requests: hostRequests,
                        avatarData: { sessionContainer.profileAvatars.data(for: $0) },
                        onReview: { afterKeyboardLowered { router.push(.joinRequests(conversationID)) } }
                    )
                    .padding(.horizontal, BarMetrics.edgeInset)
                    .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { anchorHeight = $0 }
                    .onDisappear { anchorHeight = 0 }
                    .transition(.opacity.combined(with: .move(edge: .top)))
                }
                pinSlot
                if let reactionToastText {
                    ToastLabel(reactionToastText)
                        .allowsHitTesting(false)
                        .transition(.opacity.combined(with: .move(edge: .top)))
                }
            }
            .padding(.top, 8)
            .animation(Self.slotMotion, value: showsPinBar)
        }
        .background(Color.backgroundMain)
        .navigationTitle("")
        .toolbarTitleDisplayMode(.inline)
        // The edit blur slides under the navigation bar, so the bar stays sharp through an edit.
        // What it holds changes: the counterpart's name and avatar go, since the edit is about one
        // message rather than the person, and the back button backs out of the edit rather than the
        // chat — leaving the chevron alone in the bar.
        .navigationBarBackButtonHidden(composer.isEditing)
        .toolbar {
            if composer.isEditing {
                ToolbarItem(placement: .topBarLeading) {
                    Button {
                        composer.endEditing()
                    } label: {
                        Image.icon(.arrowLeft)
                            .iconSize(22)
                            .foregroundStyle(Color.textMain)
                    }
                    .accessibilityLabel("Stop editing")
                }
            } else {
                ToolbarItem(placement: .principal) {
                    ConversationTitleItem(
                        title: title,
                        subtitle: titleSubtitle,
                        contact: contact,
                        conversationID: conversationID,
                        // A group's face is the chat's own picture. Falling through to the
                        // counterpart would draw an arbitrary member, since `counterpart(excluding:)`
                        // picks one from the roster subset.
                        imageData: groupAvatarSubject.map { sessionContainer.profileAvatars.data(for: $0) }
                            ?? contact?.imageData
                            ?? sessionContainer.profileAvatars.data(for: tipCounterpart?.userID),
                        blurhash: groupConversation.map { $0.picture?.thumbnailBlurhash }
                            ?? tipCounterpart?.profilePicture?.thumbnailBlurhash,
                        // Too wide to centre, the bar lays the item out from just past the back
                        // button, so the width alone sets where it ends; no offset is needed.
                        width: max(navBarWidth - Self.titleLeadingInset - Self.titleTrailingInset, 0),
                        mute: viewerMute,
                        onTap: titleTapAction,
                        opensProfile: profileTapAction != nil
                    )
                }
            }
        }
    }

    private static let slotMotion = Animation.spring(duration: 0.4, bounce: 0.12)

    /// The transcript's top inset for the slots stacked under the bar (the join-requests anchor, the
    /// pin bar): each one showing takes its height and the stack's 8-point gap.
    static func transcriptTopInset(slots: [CGFloat]) -> CGFloat {
        slots.filter { $0 > 0 }.reduce(0) { $0 + $1 + 8 }
    }

    /// The pin bar under the app bar.
    private var pinSlot: some View {
        VStack(spacing: 8) {
            if let conversationID, let pin = conversationController.pins.barPin(in: conversationID) {
                PinBar(
                    quote: pinQuote(pin),
                    count: visiblePins.count,
                    index: visiblePins.firstIndex { $0.messageID == pin.messageID } ?? 0,
                    thumbnailLocation: pinThumbnailLocation,
                    onTap: { jumpToBarPin(pin, in: conversationID) },
                    onList: { openPinnedList(waiting: nil) }
                )
                .padding(.horizontal, BarMetrics.edgeInset)
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { pinBarHeight = $0 }
                .onDisappear { pinBarHeight = 0 }
                .transition(.opacity.combined(with: .move(edge: .top)))
            }
        }
    }

    // MARK: - Pins

    /// The pins the viewer can see, newest first.
    private var visiblePins: [ConversationPin] {
        conversationID.map(conversationController.pins.visible(in:)) ?? []
    }

    /// Whether the bar is shown, read before its exit transition ends so the transcript moves
    /// with it rather than after it.
    private var showsPinBar: Bool {
        conversationID.flatMap(conversationController.pins.barPin(in:)) != nil
    }

    /// Whether the viewer may pin and unpin here, as the server decides it.
    private var canPin: Bool {
        conversationID.flatMap(conversationController.conversation(withID:))?.viewerState?.canPin ?? false
    }

    /// The bar's quote of a pin, named the way the reply strip names a message's author.
    private func pinQuote(_ pin: ConversationPin) -> ChatQuote {
        guard let message = pin.message else {
            return ChatQuote(stableID: nil, authorName: "", snippet: "", kind: .text)
        }
        return pinQuote(message)
    }

    private func pinQuote(_ message: ConversationMessage) -> ChatQuote {
        ChatItem.pinQuote(
            of: message,
            selfUserID: session.userID,
            authorName: message.senderID.flatMap { coordinator?.senderName(for: $0) }
                ?? ConversationController.fallbackCounterpartName,
            cashBranding: { fiat in
                guard let balance = session.balance(for: fiat.mint) else { return ("Cash", nil) }
                return (balance.name, balance.imageURL)
            },
            viewerAmount: session.displayCurrency.amount
        )
    }

    /// Where the bar's pinned photo loads from, through the pinned list's resolver.
    private func pinThumbnailLocation(_ kind: ChatQuote.Kind) async -> ChatMediaLocation? {
        pinnedList.mintMediaURL = mintMediaURL
        pinnedList.mediaBlobDecrypt = mediaBlobDecrypt
        return await pinnedList.mediaURLResolver.thumbnailLocation(for: kind, canReact: true)
    }

    /// Lands on the bar's pin, then moves the bar on to the next older one.
    private func jumpToBarPin(_ pin: ConversationPin, in conversationID: ConversationID) {
        land(on: pin.messageID)
        conversationController.pins.advanceBar(in: conversationID)
    }

    /// Opens the pinned list; with a `waiting` message, as the prompt to unpin one so it can pin.
    private func openPinnedList(waiting: ConversationMessage?) {
        pinnedList.mintMediaURL = mintMediaURL
        pinnedList.mediaBlobDecrypt = mediaBlobDecrypt
        pinnedList.keyboard.suppress()
        afterKeyboardLowered {
            pinnedList.request = PinnedMessagesRequest(waiting: waiting)
        }
    }

    /// The pictures of everyone who sent a visible pin, the viewer included.
    private var pinnedSenderAvatars: [UserID: Data] {
        var avatars: [UserID: Data] = [:]
        for senderID in Set(visiblePins.compactMap { $0.message?.senderID }) {
            avatars[senderID] = sessionContainer.profileAvatars.data(for: senderID)
        }
        return avatars
    }

    /// Who the pinned list names over `message`: "You" for the viewer, else the sender as the
    /// transcript names them.
    private func pinnedListAuthor(of message: ConversationMessage, in row: ChatMessage) -> ChatAuthor {
        let senderID = message.senderID ?? UUID()
        let name = senderID == session.userID ? "You" : pinnerName(senderID)
        return ChatAuthor(id: senderID, name: name, blurhash: row.author?.blurhash)
    }

    /// The name "Pinned by" gives `userID`: "you", else their name in this chat.
    private func pinnerName(_ userID: UserID) -> String {
        if userID == session.userID { return "you" }
        if let name = coordinator?.senderName(for: userID), !name.isEmpty { return name }
        return "Member"
    }

    @ViewBuilder
    private func pinnedListSheet(_ request: PinnedMessagesRequest) -> some View {
        if let conversationID {
            PinnedMessagesSheet(
                conversationID: conversationID,
                pins: conversationController.pins,
                canPin: canPin,
                selfUserID: session.userID,
                waitingSnippet: request.waiting.map { pinQuote($0).snippet },
                waiting: request.waiting,
                row: { message in
                    coordinator?.row(for: message).map { $0.pinnedListRow(author: pinnedListAuthor(of: message, in: $0)) }
                },
                quote: pinQuote,
                name: pinnerName,
                avatarData: pinnedSenderAvatars,
                linkCardSource: sessionContainer.linkCardFeed,
                mediaURLResolver: pinnedList.mediaURLResolver,
                onSelect: { pinnedList.pendingJump = $0 }
            )
        }
    }

    /// A ticket's Pay: opens the Pay tray for the viewer's share, or the dialog preparing it ends on.
    private func payFromTicket(_ requestID: PaymentRequestID) {
        ticketPayFlow.payAnotherWay = { payAnotherWay(for: requestID) }
        Task { await ticketPayFlow.payFromTicket(requestID, sessionContainer: sessionContainer, router: router) }
    }

    /// Pay Another Way from the Pay tray: a DM request drafts in this chat's composer, where the
    /// viewer already is (R31); a group's opens the requester's DM with the draft. `nil` when the
    /// request lacks a creator, a chat or a fixed amount.
    private func payAnotherWay(for requestID: PaymentRequestID) -> (() -> Void)? {
        let requests = sessionContainer.paymentRequests
        guard let request = requests.request(requestID), let creator = request.creator, let chatID = request.chatID else { return nil }
        let member = sessionContainer.groupRosters
            .members(for: chatID, creator: creator)
            .first { $0.userID == creator }
            ?? conversationController.conversation(withID: chatID)?.members.first { $0.userID == creator }
        guard let dm = PayAnotherWay.dm(for: request, recipientName: PayAnotherWay.recipientName(of: member)) else { return nil }
        return {
            if let draftChat = PayAnotherWay.draftChat(for: request) {
                // Only into this chat, and only into an empty composer, as a stored draft would be.
                guard draftChat == conversationID else { return }
                composer.restore(ChatDraft(text: dm.draft))
                return
            }
            router.push(PayAnotherWay.destination(
                for: dm,
                existingDM: conversationController.tipDMID(withUserID: dm.recipient),
                drafts: sessionContainer.chatDrafts
            ))
        }
    }

    /// Runs `present` once the keyboard is out of sight, so a cover or push never starts over a raised
    /// keyboard. The composer's field holds focus, so resigning it also stops it re-raising the keyboard
    /// when the presentation closes.
    private func afterKeyboardLowered(_ present: @escaping () -> Void) {
        guard isKeyboardUp else { return present() }
        Task {
            await KeyboardHideWaiter().wait { KeyboardSuppressor.lower() }
            present()
        }
    }

    /// The fetches the transcript needs: gate token names, sender names, and avatars.
    private func loads(_ content: some View) -> some View {
        content
        // The update toast, once per version: a beat after the chat opens, never over a raised keyboard.
        .task {
            guard !openKeyboard else { return }
            try? await Task.sleep(for: UpdatePolicy.chatSettle)
            guard !Task.isCancelled, !isKeyboardUp else { return }
            container.updateAvailability.showToastIfEligible(on: container.toasts, timeout: UpdatePolicy.chatTimeout)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillShowNotification)) { _ in
            isKeyboardUp = true
            container.updateAvailability.dismissToast(on: container.toasts)
        }
        .onReceive(NotificationCenter.default.publisher(for: UIResponder.keyboardWillHideNotification)) { _ in
            isKeyboardUp = false
        }
        .task {
            await ReactionEmojiCache.shared.warmIfNeeded()
        }
        // Name the gate's requirement in the token it asks for. The mint may be one the user holds
        // nothing of, so the local store can miss and the fetch is what fills it.
        .task(id: gateMints) {
            var names: [PublicKey: String] = [:]
            for mint in gateMints {
                if let stored = session.storedMintMetadata(for: mint) {
                    names[mint] = stored.name
                } else if let fetched = try? await session.fetchMintMetadata(mint: mint).name {
                    names[mint] = fetched
                }
            }
            mintNames = names
        }
        // Read what the device already knows about this chat's senders, for the ones its own roster
        // leaves out. One read per open: the local cache is not moving under an open transcript.
        .task(id: groupConversation?.id) {
            guard groupConversation != nil else { return }
            await sessionContainer.knownAuthors.reload()
        }
        // A group saved before the moderation permissions existed holds them as false, so the host
        // would see no Silence or Remove row. The controller fetches once per open, shared with the profile.
        .task(id: groupConversation?.id) {
            guard let id = groupConversation?.id else { return }
            await conversationController.refreshViewerPermissions(for: id)
        }
        // Once per open; `PinsChanged` keeps the list current from there.
        .task(id: conversationID) {
            guard let conversationID else { return }
            await conversationController.pins.load(conversationID)
        }
        // Payment requests change with no event, so poll while the chat is on screen in the
        // foreground. A return to the foreground re-keys the task, which refetches at once.
        // A tip DM polls too, and reads its open DM requests by id since its OPEN page doesn't list them.
        .task(id: PaymentRequestPoll(conversationID: requestChatID, isActive: scenePhase == .active)) {
            guard let chatID = requestChatID, scenePhase == .active else { return }
            let requests = sessionContainer.paymentRequests
            var retries = 0
            while !Task.isCancelled {
                await requests.refreshChat(chatID)
                await requests.refreshDmRequests(chatID)
                // A card still loading after a failed read retries sooner than the poll.
                if requests.isSettling(chatID) {
                    try? await Task.sleep(for: PaymentRequests.retryDelay(attempt: retries))
                    retries += 1
                } else {
                    try? await Task.sleep(for: PaymentRequests.pollInterval)
                    retries = 0
                }
            }
        }
        // One picker per visit, so its suggestion fetch runs once per visit.
        .onChange(of: groupConversation?.id, initial: true) { _, groupID in
            mentions = groupID.map { MentionPickerModel(source: sessionContainer.rosterSearch, chatID: $0) }
        }
        .onChange(of: activeSilence) { previous, current in
            guard GroupModerationCopy.silenceLifted(from: previous, to: current) else { return }
            container.toasts.show(.init(GroupModerationCopy.silenceLiftedToast, systemImage: "bubble.left", duration: .seconds(3)))
        }
        .task(id: activeSilence) {
            silenceClock = .now
            guard case .until(let end)? = activeSilence else { return }
            try? await Task.sleep(for: .seconds(max(0, end.timeIntervalSinceNow)) + .milliseconds(250))
            guard !Task.isCancelled else { return }
            silenceClock = .now
        }
        // Name the senders the chat's roster and the local cache both leave out. Keyed on that set,
        // so it runs when a page of older messages reveals a sender nothing here can name — and not
        // again once the fetch has landed them.
        .task(id: unattributedSenders) {
            guard !unattributedSenders.isEmpty else { return }
            await sessionContainer.knownAuthors.resolve(unattributedSenders)
        }
        // Fetch the pictures for the transcript's author gutter. Keyed on who the rows are actually
        // attributed to, so a sender the roster names later — or that the local cache names — is
        // fetched when they appear rather than only at open.
        .task(id: attributedMembers.compactMap(\.userID)) {
            sessionContainer.profileAvatars.preload(
                attributedMembers.map { (userID: $0.userID, picture: $0.profilePicture) }
            )
        }
        // Fetch the group's own picture for the title bar, under the chat's access context.
        .task(id: groupConversation?.picture?.thumbnailBlobID) {
            guard let groupAvatarSubject else { return }
            await sessionContainer.profileAvatars.load(
                groupAvatarSubject,
                picture: groupConversation?.picture
            )
        }
        // Fetch the signed-in user's own avatar for a shared-profile widget that names them.
        .task(id: sessionContainer.session.profile?.profilePicture?.thumbnailBlobID) {
            guard let picture = sessionContainer.session.profile?.profilePicture else { return }
            await sessionContainer.profileAvatars.load(userID: sessionContainer.session.userID, picture: picture)
        }
        // Fetch the tip counterpart's avatar for the title and profile card.
        .task(id: tipCounterpart?.userID) {
            await sessionContainer.profileAvatars.load(
                userID: tipCounterpart?.userID,
                picture: tipCounterpart?.profilePicture
            )
        }
    }

    /// A sheet, cover or tray this screen owns is up, or one is about to follow a dismissing sheet.
    /// The Access Key prompt cannot cover these, so it waits (spec A2).
    private var isPresentingLocally: Bool {
        pinnedList.request != nil
            || reactionPickerRequest != nil
            || groupSendDetails != nil
            || paymentRequestDetails != nil
            || isShowingMoneyActions
            || pendingMoneyAction != nil
            || isShowingRequestMoney
            || moneyMenuAnchor != nil
            || paidReactionTarget != nil
            || sendBackOffer != nil
            || reactorsRequest != nil
            || presentedCard != nil
            || isShowingEncryptionInfo
            || messageShare != nil
            || silenceTarget != nil
            || memberTrayTarget != nil
            || messageReport != nil
            || isInviting
    }

    /// What this screen puts on top of itself, and the measurement the title bar needs.
    private func presentation(_ content: some View) -> some View {
        content
        .holdsAccessKeyBackupPrompt(whilePresenting: isPresentingLocally)
        .groupReadyInvite(conversationID: conversationID, canInvite: groupConversation?.canInvite ?? false, isPrivate: groupConversation?.isPrivate ?? false, isPresented: $isInviting, router: router)
        .sheet(item: $presentedCard) { card in
            ContactCardView(card: card)
                .ignoresSafeArea()
        }
        .tray(isPresented: $isShowingEncryptionInfo) {
            E2eeLearnMoreSheet(kind: .dm, isPresented: $isShowingEncryptionInfo)
        }
        .tray(item: mentionInviteTray, onDismiss: mentionInviteTrayDismissed) { presented in
            if let mentionInvites {
                MentionInviteTray(offers: mentionInvites, presented: presented) { mint in
                    mentionInviteDeposit = mint
                }
            }
        }
        .fullScreenCover(item: $messageShare) { share in
            ShareToChatsSheet(
                subject: .message(share.url),
                isPresented: Binding(
                    get: { messageShare != nil },
                    set: { if !$0 { messageShare = nil } }
                )
            ) { chatID in
                // The chat the message is in stays in the picker, and sending there leaves the
                // viewer where they already are.
                guard chatID != conversationID else { return }
                router.push(.tipConversation(chatID))
            }
        }
        .silenceUserSheet($silenceTarget)
        .memberTray($memberTrayTarget)
        .fullScreenCover(item: $messageReport) { report in
            NavigationStack {
                ReportFlowScreen(
                    target: .message(chatID: report.chatID, messageID: report.messageID)
                )
            }
        }
        .background {
            // Measure the bar width so the title item can be sized to fill it past the back
            // button — the system toolbar won't honor maxWidth on a principal item, so an explicit
            // width is the only way to let the avatar + name left-align across the bar.
            GeometryReader { proxy in
                Color.clear
                    .onAppear { navBarWidth = proxy.size.width }
                    .onChange(of: proxy.size.width) { _, width in navBarWidth = width }
            }
        }
        // While composing, a downward swipe should lower the keyboard — not
        // tear down the whole Send sheet.
        .interactiveDismissDisabled(barModel.isComposing)
        // The transcript explains an applied edit or delete on its own; a conflict or a failure is
        // only visible as "nothing happened", so it is reported here.
        .onChange(of: conversationController.mutationAlert) { _, alert in
            presentMutationAlert(alert)
        }
        // Keyed on existence, not just the ID: a matched contact's chat ID is
        // pre-assigned, and fetching messages for a chat the server hasn't
        // created yet error-reports. Fires when the chat materializes.
    }

    /// Opening, closing, and everything that has to be written down before either —
    /// read watermarks, the draft, and the donated activity.
    ///
    /// Takes `gate` rather than reading it, so these closures capture the value `body` resolved.
    private func lifecycle(_ content: some View, gate: ConversationGatePresentation) -> some View {
        content
        .task(id: conversationID) {
            guard let conversationID else { return }
            // Opening a chat is reading it, so a mark from the list goes, whatever the gate says.
            conversationController.chatOpened(conversationID)
            // Ensure the conversation metadata is in the store before the title, tip styling, and Send
            // Cash target rely on it. The post-tip open (and any push/link that lands here before the
            // feed or stream has the freshly-created chat) would otherwise render the unresolved
            // counterpart — a "Flipcash User" title and no Send Cash button. No-ops when already loaded.
            _ = await conversationController.hydratedConversation(withID: conversationID)
            // The gate is read after hydration, not before: `GetChat` is what delivers the rules,
            // and it carries no listener gate of its own. Everything below it does — a transcript
            // the user may not read answers `DENIED` to the fetch, the pointer advance, and the
            // catch-up alike — so a blocked chat stops here with its metadata and nothing else.
            guard !gate.obscuresTranscript else { return }
            await loadTranscript(for: conversationID)
        }
        .onChange(of: gate, initial: true) { _, gate in
            reportGateShown(gate)
        }
        // A message link lands once the opening read has stored the newest page, so paging back
        // to the message starts from history the database holds.
        .onChange(of: didInitialRead, initial: true) { _, _ in
            landIfNeeded()
        }
        .onChange(of: landing) { _, _ in
            landIfNeeded()
        }
        .onChange(of: gate.obscuresTranscript) { _, obscures in
            // The opening task read the gate it started with, which for a chat reached by link or
            // push is `.undetermined`: a non-member the rules admit, or a balance that crosses the
            // requirement mid-screen, lifts the blur without re-running it. A join loads for itself.
            guard !obscures, !didInitialRead, !isJoiningChat, let conversationID else { return }
            Task { await loadTranscript(for: conversationID) }
        }
        // Buzz on a live message from the other side while this conversation is on screen. `old != nil`
        // and `didInitialRead` skip the opening history load; the sender and visibility checks skip the
        // user's own sends and arrivals in a chat they've navigated away from. A server notice doesn't
        // buzz, though `latestConfirmedMessage` still includes it so mark-read sees it.
        .sensoryFeedback(.impact(weight: .light), trigger: latestConfirmedMessage?.stableID) { old, _ in
            guard old != nil, didInitialRead,
                  let last = latestConfirmedMessage,
                  last.buzzesOnReceive(selfUserID: conversationController.selfUserID),
                  conversationController.visibleConversationID == conversationID,
                  // One buzz: a message that raises the received bill is felt through the bill.
                  conversationController.chatCashBills?.isBilling(last.id) != true
            else { return false }
            return true
        }
        .onAppear {
            setVisibleConversation(conversationID, source: "onAppear")
            conversationController.chatCashBills?.keyboard = keyboardHandle
            syncCoordinator(conversationID)
            composer.linkPreview.load = ComposerLinkPreview.loader(
                metadata: sessionContainer.linkMetadataSource,
                images: WebImageSource()
            )
            composer.linkPreview.upload = ComposerLinkPreview.uploader(
                { mediaUploader },
                senderID: sessionContainer.session.userID
            )
            restoreDraft(conversationID)
        }
        // A matched contact's chat is created mid-screen on the first payment,
        // flipping the ID from nil to the new conversation; track it live.
        .onChange(of: conversationID) { _, id in
            setVisibleConversation(id, source: "onChange")
            syncCoordinator(id)
            restoreDraft(id)
        }
        .onChange(of: composer.draft) { _, _ in saveDraft() }
        // Typing on the raised keyboard takes the `$` into the field, and a keyboard going or coming
        // moves the bar: either way the menu's `$` no longer stands on the composer's.
        .onChange(of: composer.draft.isEmpty) { _, _ in dropMoneyMenu() }
        .onChange(of: composer.chips.isEmpty) { _, _ in dropMoneyMenu() }
        .onChange(of: isKeyboardUp) { _, _ in dropMoneyMenu() }
        // Mode rather than `replyTarget` alone: it also covers the edit transitions, where what is
        // worth saving swaps between the field and the draft the edit displaced.
        .onChange(of: composer.mode) { _, _ in saveDraft() }
        // Neither a pop nor a background kill guarantees a later callback, so both write through
        // rather than waiting out the debounce. The idle-stop task suspends with the app, so leaving
        // the foreground stops typing now; `AppDelegate` holds the app awake until it is sent.
        .onChange(of: scenePhase) { _, phase in
            guard phase != .active else { return }
            saveDraft(flushing: .sync)
            coordinator?.pendingRead.commit()
            if let conversationID {
                conversationController.stopSelfTyping(in: conversationID)
            }
        }
        .onDisappear {
            dmSealCheckTask?.cancel()
            dmSealCheckTask = nil
            // A chat left with the menu open comes back to its `$`, not a menu over the transcript.
            moneyMenuAnchor = nil
            barModel.hidesCashButton = false
            mentionInvites?.leave()
            visit.restoreKeyboardAfterMentionInvite = false
            if conversationController.chatCashBills?.keyboard === keyboardHandle {
                conversationController.chatCashBills?.keyboard = nil
            }
            saveDraft(flushing: .async)
            coordinator?.pendingRead.commit()
            if let conversationID {
                conversationController.flushReadPointer(in: conversationID)
            }
            // The composer's focus `onChange` can't fire once unmounted, so stop typing here.
            if let conversationID {
                conversationController.stopSelfTyping(in: conversationID)
            }
            // Guarded so a forward push that already set another ID isn't cleared.
            let matched = conversationController.visibleConversationID == conversationID
            logger.info("Clearing visible conversation on disappear", metadata: [
                "conversationID": conversationID.map { "\($0)" } ?? "nil",
                "matched": "\(matched)",
            ])
            if matched {
                conversationController.visibleConversationID = nil
            }
        }
        // Donate the open chat for Siri prediction, Handoff, and Spotlight.
        // Only an existing chat carries an id worth resuming; a contact without
        // a chat yet has nothing to hand off to.
        .userActivity(AppUserActivity.openChat, isActive: conversationID != nil) { activity in
            guard let conversationID else { return }
            activity.title = title
            activity.userInfo = [AppUserActivity.chatIDKey: conversationID.base64URLEncoded]
            activity.requiredUserInfoKeys = [AppUserActivity.chatIDKey]
            activity.persistentIdentifier = conversationID.base64URLEncoded
            activity.isEligibleForSearch = true
            activity.isEligibleForHandoff = true
            activity.isEligibleForPrediction = true
        }
    }

    /// Puts the chat's stored draft back into an untouched composer, once per chat id.
    ///
    /// Silent by design: nothing here touches focus, so a restored draft does not bring the
    /// keyboard up — that is still `openKeyboard`'s alone, set only by the post-tip entry.
    private func restoreDraft(_ id: ConversationID?) {
        guard let id, visit.restoredDraftID != id else { return }
        visit.restoredDraftID = id
        guard let stored = sessionContainer.chatDrafts.draft(for: id) else { return }
        composer.restore(stored)
    }

    private enum DraftFlush {
        case none
        case async
        case sync
    }

    /// Records what the composer is holding. Gated on the restore having run for this chat, so the
    /// empty field the screen starts with cannot delete the draft it is about to be given.
    private func saveDraft(flushing: DraftFlush = .none) {
        guard let conversationID, visit.restoredDraftID == conversationID else { return }
        sessionContainer.chatDrafts.save(composer.persistableDraft, for: conversationID)
        switch flushing {
        case .none:  break
        case .async: sessionContainer.chatDrafts.flush(wait: false)
        case .sync:  sessionContainer.chatDrafts.flush(wait: true)
        }
    }

    /// Marks this conversation as the one on screen — the gate for foreground-banner suppression and
    /// the receive haptic — and traces the change so a first-open visibility gap is diagnosable.
    private func setVisibleConversation(_ id: ConversationID?, source: String) {
        logger.info("Set visible conversation", metadata: [
            "source": "\(source)",
            "conversationID": id.map { "\($0)" } ?? "nil",
        ])
        conversationController.visibleConversationID = id
        if let id { conversationController.reactionAlerts?.conversationOpened(id) }
    }

    /// Opens the native iOS contact card for the counterpart: their
    /// address-book card when they're a contact, otherwise the "Add to
    /// Contacts" sheet seeded with their number.
    private func openContactCard() {
        presentedCard = ContactCard.make(contact: contact, addablePhone: addableContactPhone)
    }

    private func presentMutationAlert(_ alert: ConversationController.MutationAlert?) {
        guard let alert else { return }
        session.dialogItem = DialogItem.alert(title: alert.title, subtitle: alert.subtitle) {
            DialogAction.okay(kind: .destructive) {
                conversationController.mutationAlert = nil
            }
        }
    }

    /// Routes a context-menu choice. Copy never arrives here — the transcript handles it locally.
    private func handleMessageAction(_ stableID: String, _ action: MessageCapability) {
        guard let message = coordinator?.loader.messages.first(where: { $0.stableID == stableID }) else { return }

        switch action {
        case .copy:
            break
        case .reply:
            let preview = Self.replyPreview(for: message, display: ratesController.displayCurrency) { session.balance(for: $0.mint)?.name ?? "Cash" }
            composer.beginReplying(to: ComposerModel.ReplyTarget(
                messageID: message.id,
                stableID: stableID,
                // A group names the real writer; `counterpartName` is the DM's single other party
                // and would attribute every reply in a group to whoever the chat is titled after.
                authorName: message.isFromSelf(conversationController.selfUserID)
                    ? "You"
                    : (message.senderID.flatMap { coordinator?.attributedName(for: $0) }
                        ?? coordinator?.counterpartName
                        ?? ""),
                authorID: message.senderID,
                snippet: preview.snippet,
                kind: preview.kind
            ))
        case .edit:
            // A photo's edit is its caption; the photo itself can't change.
            switch message.content {
            case .text(let text):
                composer.beginEditing(messageID: message.id, stableID: stableID, currentText: text)
            case .media(_, let caption?) where !caption.isEmpty:
                composer.beginEditing(messageID: message.id, stableID: stableID, currentText: caption)
            case .media, .cash, .deleted, .encrypted, .widget, .system:
                return
            }
        case .delete:
            confirmDelete(message.id)
        case .report:
            // A report names the message, not the chat and not the writer: a chat-level report from
            // here would name a DM id this client derived, and the server has never been told about
            // that one.
            guard let conversationID else { return }
            messageReport = MessageReportRequest(id: stableID, chatID: conversationID, messageID: message.id)
        case .forward:
            guard let conversationID else { return }
            messageShare = MessageShareRequest(id: stableID, url: .messageLink(in: conversationID, messageID: message.id))
        case .savePhoto:
            savePhoto(message, stableID: stableID)
        case .saveAllPhotos:
            saveAllPhotos(inStackFrontedBy: stableID)
        case .pin:
            pin(message)
        case .unpin:
            unpin(message.id)
        case .silence:
            silenceTarget = moderationTarget(for: message)
        case .remove:
            guard let target = moderationTarget(for: message) else { return }
            session.dialogItem = target.removeDialog(moderation: groupModeration(target.conversationID)) { error in
                session.dialogItem = .error(
                    title: "Something Went Wrong",
                    subtitle: "We were unable to remove \(target.firstName). Please try again"
                )
                ErrorReporting.captureError(error, reason: "Failed to remove user")
            }
        }
    }

    /// Saves the photo in `message` to the library the way the full-screen viewer does: its original
    /// bytes when held, otherwise the image this device already drew. Nothing is downloaded here.
    private func savePhoto(_ message: ConversationMessage, stableID: String) {
        guard case .media(let attachments, _) = message.content, let attachment = attachments.first else { return }
        let original = ChatMediaImageSource.originalData(blobID: attachment.blobID, in: .shared)
        let image = conversationController.pendingMediaImage(forMessageID: stableID)
            ?? attachment.blobID.flatMap { ChatMediaImageSource.cachedImage(blobID: $0, in: .shared) }
            ?? original.flatMap(UIImage.init(data:))
        guard let image else {
            session.dialogItem = .error(title: "Couldn't Save Photo", subtitle: "Please try again.")
            return
        }
        Task {
            do {
                try await PhotoLibrary.save(image: image, original: original)
                container.toasts.show(.init("Saved to Photos", systemImage: "checkmark.circle.fill", duration: .seconds(2)))
            } catch {
                showPhotoLibraryDenied()
            }
        }
    }

    /// Saves every photo of the card stack `stableID` fronts to the library, oldest first, the way
    /// Save Photo saves one. A photo this device hasn't drawn yet is downloaded first; one that still
    /// can't be had is skipped and counted in the failure dialog.
    private func saveAllPhotos(inStackFrontedBy stableID: String) {
        guard let front = chatMessage(withStableID: stableID),
              case .media(let media) = front.content else { return }
        let messages = coordinator?.loader.messages ?? []
        let attachments: [MediaAttachment] = media.stackPhotos.compactMap { photo in
            guard !photo.isRedacted, let message = messages.first(where: { $0.stableID == photo.messageID }) else { return nil }
            switch message.content {
            case .media(let attachments, _): return attachments.first
            case .text, .cash, .deleted, .encrypted, .widget, .system: return nil
            }
        }
        let resolver = pinnedList.mediaURLResolver
        Task {
            var saved = 0
            for attachment in attachments {
                var image = attachment.blobID.flatMap { ChatMediaImageSource.cachedImage(blobID: $0, in: .shared) }
                    ?? ChatMediaImageSource.originalData(blobID: attachment.blobID, in: .shared).flatMap(UIImage.init(data:))
                if image == nil, let location = await resolver.location(for: attachment) {
                    image = await ChatMediaImageSource.image(blobID: attachment.blobID, location: location, surface: .save)
                }
                guard let image else { continue }
                do {
                    try await PhotoLibrary.save(image: image, original: ChatMediaImageSource.originalData(blobID: attachment.blobID, in: .shared))
                    saved += 1
                } catch {
                    showPhotoLibraryDenied()
                    return
                }
            }
            let total = media.stackPhotos.filter { !$0.isRedacted }.count
            if saved == total {
                container.toasts.show(.init("Saved to Photos", systemImage: "checkmark.circle.fill", duration: .seconds(2)))
            } else {
                session.dialogItem = .error(
                    title: "Couldn't Save All Photos",
                    subtitle: "\(saved) of \(total) photos were saved. Please try again."
                )
            }
        }
    }

    /// The dialog for a save the photo library refused, which only Settings can fix.
    private func showPhotoLibraryDenied() {
        session.dialogItem = .error(
            title: "Failed to Save",
            subtitle: "Please allow Flipcash access to Photos in Settings in order to save this photo."
        ) {
            .destructive("Open Settings") {
                URL.openSettings()
            };
            .notNow()
        }
    }

    /// Pins `message`. At the server's cap the viewer is asked to unpin one first.
    private func pin(_ message: ConversationMessage) {
        guard let conversationID else { return }
        let pins = conversationController.pins
        Task {
            switch await pins.pin(message, in: conversationID) {
            case .pinned:
                break
            case .full:
                openPinnedList(waiting: message)
            case .failed:
                session.dialogItem = .error(title: "Couldn't Pin Message", subtitle: "Please try again.")
            }
        }
    }

    /// Unpins the message `messageID`.
    private func unpin(_ messageID: MessageID) {
        guard let conversationID else { return }
        let pins = conversationController.pins
        Task {
            guard await pins.unpin(messageID, in: conversationID) else {
                session.dialogItem = .error(title: "Couldn't Unpin Message", subtitle: "Please try again.")
                return
            }
        }
    }

    /// The sender of `message` as the host's Silence and Remove prompts address them.
    private func moderationTarget(for message: ConversationMessage) -> ModerationTarget? {
        guard let conversationID, let senderID = message.senderID else { return nil }
        let name = coordinator?.attributedName(for: senderID) ?? ""
        return ModerationTarget(
            conversationID: conversationID,
            userID: senderID,
            firstName: name.isEmpty ? "Member" : GroupModerationCopy.firstName(of: name),
            groupName: title
        )
    }

    private func groupModeration(_ conversationID: ConversationID) -> GroupModeration {
        GroupModeration(moderation: container.flipClient, owner: session.ownerKeyPair, conversationID: conversationID, didRemove: { [rosters = sessionContainer.groupRosters] in rosters.remove($0, from: conversationID) })
    }

    /// The transcript's own `ChatMessage` for a row, by its stable id — what the reaction handlers
    /// need (pills, `canReact`), as opposed to `handleMessageAction`'s `ConversationMessage` lookup.
    private func chatMessage(withStableID stableID: String) -> ChatMessage? {
        for item in (coordinator?.items ?? []) {
            if case .message(let message) = item, message.id == stableID {
                return message
            }
        }
        return nil
    }

    /// Toggles `emoji` on the row, whichever way it is not currently showing — the same call a pill
    /// tap and a strip selection both make.
    private func toggleReaction(_ stableID: String, emoji: String) {
        guard let conversationID, let messageID = coordinator?.loader.messages.first(where: { $0.stableID == stableID })?.id else { return }
        conversationController.reactions.toggle(emoji, messageID: messageID, in: conversationID)
    }

    /// Opens the reactors sheet for the message. It lists everyone, so which pill was pressed doesn't matter.
    private func openReactors(_ stableID: String, emoji _: String) {
        guard let message = chatMessage(withStableID: stableID), !message.reactions.isEmpty,
              let messageID = coordinator?.loader.messages.first(where: { $0.stableID == stableID })?.id else { return }
        guard let conversationID else { return }
        // Built and started here rather than in the sheet, so the first pages load while the sheet
        // is still sliding up.
        let model = ReactorsListModel(
            source: FlipClientReactorsSource(client: container.flipClient, owner: session.ownerKeyPair),
            conversationID: conversationID,
            messageID: messageID,
            emojis: message.reactions.map(\.emoji)
        )
        Task { await model.loadMoreIfNeeded() }
        reactorsRequest = ReactorsRequest(id: stableID, pills: message.reactions, model: model)
    }

    /// Opens the picker sheet for the row's trailing "+" or the strip's own "+".
    private func openReactionPicker(_ stableID: String) {
        guard let messageID = coordinator?.loader.messages.first(where: { $0.stableID == stableID })?.id else { return }
        reactionPickerRequest = ReactionPickerRequest(id: stableID, messageID: messageID)
    }

    /// Opens the Paid Reactions sheet for the row's leading "$", which boosts one of the user's own
    /// reactions on the message.
    private func openPaidReactions(_ stableID: String) {
        guard let conversationID,
              let message = coordinator?.loader.messages.first(where: { $0.stableID == stableID }),
              let sender = message.senderID,
              !message.isFromSelf(conversationController.selfUserID),
              !selfReactions(on: message.id).isEmpty else { return }
        let chat: ReactionBoostSplit.Chat
        if let group = groupConversation {
            guard let creator = group.creator else { return }
            chat = .group(creator: creator)
        } else {
            chat = .dm
        }
        paidReactionTarget = ReactionBoostTarget(
            conversationID: conversationID,
            messageID: message.id,
            messageSender: sender,
            chat: chat,
            conversationType: conversationController.conversation(withID: conversationID)?.type
        )
    }

    /// The user's reactions on a loaded message, as the transcript shows them.
    private func selfReactions(on messageID: MessageID) -> [SelfReaction] {
        coordinator?.loader.messages.first(where: { $0.id == messageID })?.reactionState?.selfReactions ?? []
    }

    /// The long-press strip's content: the six defaults, always first and in place, then the user's
    /// most used, then the row's own reactions, then the start of the catalog, filtered to what the
    /// current OS build can draw. Empty suppresses the strip.
    private func reactionStripEntries(for message: ChatMessage) -> [ReactionStrip.Entry] {
        reactionStripEntries(selfReactions: message.selfReactions)
    }

    /// The viewer's strip for a photo, including one behind a card stack's front, which has no row
    /// of its own and so is read from the message.
    private func reactionStripEntries(forStableID stableID: String) -> [ReactionStrip.Entry] {
        if let row = chatMessage(withStableID: stableID) {
            return reactionStripEntries(for: row)
        }
        guard let message = coordinator?.loader.messages.first(where: { $0.stableID == stableID }) else { return [] }
        return reactionStripEntries(selfReactions: message.reactionState?.selfReactions ?? [])
    }

    private func reactionStripEntries(selfReactions: [SelfReaction]) -> [ReactionStrip.Entry] {
        let undrawable = ReactionEmojiCache.shared.undrawable
        let fixed = RecentReactions.defaults.filter { !undrawable.contains($0) }
        let mostUsed = sessionContainer.recentReactions
            .row(limit: fixed.count + RecentReactionsStore.stripLimit, undrawable: undrawable)
            .filter { !fixed.contains($0) }
            .prefix(RecentReactionsStore.stripLimit)
        let recents = fixed + mostUsed
        return ReactionStrip.filled(
            ReactionStrip.entries(recents: recents, selfReactions: selfReactions),
            from: ReactionEmojiCache.shared.stripCatalog,
            limit: RecentReactionsStore.stripFillLimit
        )
    }

    /// Maps a reaction failure to the copy the spec calls for. `.reactionFailed` covers both the
    /// network path and a server rejection that isn't the reaction-type cap.
    private func reactionErrorCopy(_ error: ReactionError) -> String {
        switch error {
        case .reactionFailed:
            "Couldn't add reaction"
        case .tooManyReactionTypes:
            "This message has the maximum number of reactions"
        }
    }

    /// The toast text for the controller's current `reactions.error`, or nil — read by `chrome`'s
    /// overlay, the same "just show it, no confirmation" treatment as other best-effort chat actions.
    private var reactionToastText: String? {
        conversationController.reactions.error.map(reactionErrorCopy)
    }

    /// Clears the error a beat after it's shown, so the toast dismisses itself rather than sticking
    /// until the next reaction attempt.
    private func scheduleReactionErrorDismissal() {
        guard conversationController.reactions.error != nil else { return }
        Task {
            try? await Task.sleep(for: .seconds(2.5))
            conversationController.reactions.error = nil
        }
    }

    /// The message a report is being filed against, so the sheet can be presented by item rather
    /// than from a loose boolean and a second piece of state that could disagree with it.
    private struct MessageReportRequest: Identifiable {
        /// The transcript row's stable id — already unique per row, and already a `String`.
        let id: String
        let chatID: ConversationID
        let messageID: MessageID
    }

    private struct MessageShareRequest: Identifiable {
        /// The transcript row's stable id.
        let id: String
        let url: URL
    }

    private struct ReactionPickerRequest: Identifiable {
        let id: String
        let messageID: MessageID
    }

    private struct ReactorsRequest: Identifiable {
        let id: String
        let pills: [ReactionPill]
        let model: ReactorsListModel
    }

    /// The composer strip's preview of the message being answered — the same three-way split the
    /// transcript's quote panel uses, so the strip and the sent bubble read alike.
    ///
    /// A tombstone cannot reach here: `MessageCapability.resolve` grants a deleted message nothing,
    /// so its row has no menu. The branch keeps the switch exhaustive.
    static func replyPreview(
        for message: ConversationMessage,
        display: DisplayCurrency,
        token: (ExchangedFiat) -> String
    ) -> (snippet: String, kind: ChatQuote.Kind) {
        switch message.content {
        case .text(let text):
            (ChatQuote.snippet(forText: text), .text)
        case .cash(let fiat):
            (
                display.amount(fiat).formatted(),
                .cash(token: token(fiat))
            )
        case .media(let attachments, let caption):
            (
                ChatQuote.snippet(forText: ChatMediaStrings.quoteSnippet(caption: caption)),
                .media(thumbnailBlobID: message.redacted ? nil : attachments.first?.quoteThumbnailBlobID, sealed: attachments.first?.sealed)
            )
        case .deleted:
            (ChatQuote.deletedSnippet, .unavailable)
        case .widget(.shareProfile):
            (ChatQuote.sharedProfileSnippet, .text)
        case .widget(.paymentRequest):
            (ChatQuote.paymentRequestSnippet, .text)
        case .encrypted, .widget(.unrecognized), .system:
            (ChatQuote.unavailableSnippet, .unavailable)
        }
    }

    /// Brings the quoted original into the window when the local database has it. Returns without
    /// effect otherwise — history that was never fetched is out of scope, and the panel that
    /// points at it is already non-tappable.
    ///
    /// A pending row's stable id is a UUID string, so the conversion fails and the jump is a no-op —
    /// correct, since an unconfirmed message is by definition at the bottom of the window already.
    private func jumpToQuote(_ stableID: String) {
        guard let value = UInt64(stableID) else { return }
        _ = coordinator?.loader.reveal(MessageID(value: value))
    }

    /// Brings `messageID` into the window, paging older history when it isn't stored, then scrolls
    /// to it and flashes it. A message the server no longer has leaves the transcript where it is.
    private func land(on messageID: MessageID) {
        guard let loader = coordinator?.loader else { return }
        Task {
            guard await loader.revealPaging(messageID) else {
                session.dialogItem = .info(title: "Message Unavailable", subtitle: "This message may have been deleted.")
                return
            }
            messageJump = MessageJump(stableID: String(messageID.value), token: (messageJump?.token ?? 0) + 1)
        }
    }

    private func landIfNeeded() {
        guard didInitialRead, let landing, landing != landedOn else { return }
        landedOn = landing
        backChipTarget = landing.returnTo
        land(on: landing.messageID)
    }

    private func confirmDelete(_ messageID: MessageID) {
        guard let conversationID else { return }

        // WhatsApp's sheet offers "Delete for everyone" beside "Delete for me"; we have no
        // delete-for-me, so the one action we do have names its scope and stands alone.
        session.dialogItem = DialogItem.alert(
            title: "Delete Message?",
            subtitle: "This can't be undone"
        ) {
            DialogAction.destructive("Delete For Everyone") {
                Task { await conversationController.delete(messageID: messageID, in: conversationID) }
            }
            DialogAction.cancel()
        }
    }

    private func sendCash() {
        guard let sendTarget else { return }
        switch sendTarget {
        case .privateGroup:
            // Requesting needs no balance, so the give-cash gate waits for the Send choice. The menu
            // opens from the `$` where it stands, over a raised keyboard too: it grows up from the bar.
            if #available(iOS 26, *), barModel.cashButtonFrame != .zero {
                moneyMenuAnchor = barModel.cashButtonFrame
            } else {
                afterKeyboardLowered { isShowingMoneyActions = true }
            }
        case .tip where dmRequestEligible:
            // Verify a DM seal can be built before offering Request; if the peer's key cannot be
            // resolved, fall back to today's tip send rather than creating an unsendable request.
            guard let conversationID else {
                presentSendAmount(sendTarget)
                return
            }
            guard dmSealCheckTask == nil else { return }
            let targetConversationID = conversationID
            dmSealCheckTask = Task {
                defer { dmSealCheckTask = nil }
                let hasSeal = await conversationController.openingSeal(for: targetConversationID) != nil
                guard !Task.isCancelled,
                      self.conversationID == targetConversationID,
                      conversationController.visibleConversationID == targetConversationID
                else { return }
                dmSealReady = hasSeal
                guard dmRequestAudience != nil else {
                    presentSendAmount(sendTarget)
                    return
                }
                if isKeyboardUp {
                    await KeyboardHideWaiter().wait { KeyboardSuppressor.lower() }
                }
                guard !Task.isCancelled,
                      self.conversationID == targetConversationID,
                      conversationController.visibleConversationID == targetConversationID
                else { return }
                isShowingMoneyActions = true
            }
        case .contact, .tip, .group:
            presentSendAmount(sendTarget)
        }
    }

    private func presentSendAmount(_ sendTarget: SendTarget) {
        let context: AddMoneyContext = switch sendTarget {
        case .tip:              .sendTips
        case .contact, .group, .privateGroup: .giveCash
        }
        let rate = ratesController.rateForBalanceCurrency()
        if let dialog = giveCashGate(session: session, rate: rate).blockingDialog(router: router, addMoneySource: .chat, context: context) {
            session.dialogItem = dialog
            return
        }
        router.presentSendAmount(sendTarget)
    }

    private enum MoneyAction {
        case send
        case request
    }

    /// Runs the money menu's choice once the keyboard is down: Request opens its flow, and Send the
    /// send flow behind the give-cash gate.
    private func pickMoneyAction(_ action: GlassMoneyAction) {
        // The bar is about to drop away from the menu, so it fades where it stands rather than
        // closing into a `$` that has moved.
        if isKeyboardUp { dropMoneyMenu() }
        afterKeyboardLowered {
            switch action {
            case .request:
                isShowingRequestMoney = true
            case .send:
                guard let sendTarget else { return }
                presentSendAmount(sendTarget)
            }
        }
    }

    /// Fades the money menu out where it stands and puts the composer's `$` back under it, for a
    /// menu whose `$` has moved away.
    private func dropMoneyMenu() {
        guard moneyMenuAnchor != nil else { return }
        withTransaction(Transaction(animation: nil)) { barModel.hidesCashButton = false }
        withAnimation(.easeOut(duration: 0.15)) { moneyMenuAnchor = nil }
    }

    private func runPendingMoneyAction() {
        guard let action = pendingMoneyAction else { return }
        // Cleared first so a missing target cannot leave the prompt held.
        pendingMoneyAction = nil
        guard let sendTarget else { return }
        switch action {
        case .send:    presentSendAmount(sendTarget)
        case .request: isShowingRequestMoney = true
        }
    }

    /// Re-send a failed message tapped in the transcript. The id is the row's stable id, which for a
    /// failed message is its client message id.
    private func retry(messageID: String) {
        guard let conversationID, let clientMessageID = UUID(uuidString: messageID) else { return }
        Task { await conversationController.retry(clientMessageID: clientMessageID, in: conversationID) }
    }

    /// `details` renamed from the current roster, so names the sheet's roster refresh brings in
    /// replace the "Someone" a cold roster gave at tap time.
    private func liveGroupSendDetails(_ details: GroupSendDetails) -> GroupSendDetails {
        guard let conversationID,
              let message = (coordinator?.loader.messages ?? []).first(where: { $0.stableID == details.id }) else { return details }
        return GroupSendDetails(
            message: message,
            members: sessionContainer.groupRosters.members(for: conversationID, creator: groupConversation?.creator),
            selfUserID: session.userID
        ) ?? details
    }

    /// Push the tapped cash card's token currency info onto the current chat stack (so back returns
    /// here), or, in a private group, open the details sheet for a payment that names its receivers. The id is the row's stable id; resolve it
    /// to the cash message.
    private func openCurrencyInfo(messageID: String) {
        // Resolve against the displayed window (the DB-backed transcript), not the store — the window
        // can hold older/paged messages the trimmed store no longer does.
        guard let message = (coordinator?.loader.messages ?? []).first(where: { $0.stableID == messageID }) else { return }
        if let conversationID, groupConversation?.isPrivate == true, let details = GroupSendDetails(
            message: message,
            members: sessionContainer.groupRosters.members(for: conversationID, creator: groupConversation?.creator),
            selfUserID: session.userID
        ) {
            groupSendDetails = details
            return
        }
        switch message.content {
        case .cash(let fiat):
            Analytics.tokenInfoOpened(from: .openedFromChat, mint: fiat.mint)
            router.push(.currencyInfo(fiat.mint))
        case .text, .deleted, .encrypted, .widget, .media, .system:
            break
        }
    }

    /// Offers a DM invite to each non-member `text`, just sent here, @mentions.
    private func offerMentionInvites(_ text: String) {
        guard let conversationID, let group = groupConversation else { return }
        let offers = mentionInvites ?? MentionInviteOffers(
            services: SessionMentionInviteServices(container: sessionContainer),
            ledger: sessionContainer.mentionInviteLedger,
            presentation: .strip,
            onWillPresentTray: { [keyboardHandle, visit] in
                if !visit.restoreKeyboardAfterMentionInvite {
                    visit.restoreKeyboardAfterMentionInvite = keyboardHandle.isUp
                }
            }
        )
        mentionInvites = offers
        let chat = MentionInviteChat(id: conversationID, isGroup: true, canInvite: group.canInvite)
        Task { await offers.messageSent(text, in: chat) }
    }

    /// The modal sheet opened when the sender taps `View Invite` on a paid offer in the strip;
    /// dismissing it advances to the next queued person back in the strip and restores the keyboard.
    private var mentionInviteTray: Binding<MentionInviteOffers.Presented?> {
        Binding(
            get: { mentionInvites?.presented },
            set: { if $0 == nil { mentionInvites?.dragged() } }
        )
    }

    private func mentionInviteTrayDismissed() {
        mentionInvites?.dismissed()
        if let mint = mentionInviteDeposit {
            mentionInviteDeposit = nil
            visit.restoreKeyboardAfterMentionInvite = false
            router.push(.currencyInfoForDeposit(mint))
            return
        }
        if mentionInvites?.presented == nil {
            let shouldRestore = visit.restoreKeyboardAfterMentionInvite
            visit.restoreKeyboardAfterMentionInvite = false
            if shouldRestore, UIApplication.shared.applicationState == .active {
                keyboardHandle.raise()
            }
        }
    }

    /// Send Back for one open of `id`. Not gated on chat type: the row follows the message's offer.
    private func makeSendBack(_ id: ConversationID) -> SendBackController? {
        let router = router
        return SendBackController(
            conversationID: id,
            services: LiveSendBackServices(session: session, ratesController: ratesController),
            analytics: LiveSendBackAnalytics(),
            presenter: LiveSendBackPresenter(session: session, ratesController: ratesController) { mint in
                router.push(.currencyInfoForDeposit(mint))
            }
        )
    }

    /// The receiver's tap on Send Back: the balance check, then the confirm sheet or the
    /// insufficient-balance modal. The id is the row's stable id; resolve it to the cash message.
    private func tapSendBack(_ messageID: String) {
        guard let conversationID,
              let sendBack = coordinator?.sendBack,
              let message = (coordinator?.loader.messages ?? []).first(where: { $0.stableID == messageID }),
              case .cash(let fiat) = message.content,
              let senderID = message.senderID
        else { return }
        let balance = session.balance(for: fiat.mint)
        let offer = SendBackOffer(
            conversationID: conversationID,
            messageID: message.id,
            senderID: senderID,
            original: fiat,
            recipientName: title,
            token: balance?.name ?? "Cash",
            iconURL: balance?.imageURL
        )
        Task {
            if let confirmed = await sendBack.tap(offer) {
                sendBackOffer = confirmed
            }
        }
    }

    /// The gate panel's CTA: buys the mint the requirement names, or opens add-cash when there is no
    /// one token to buy — a requirement spanning every holding, and a dollar-token one, which is
    /// satisfied by adding cash rather than by swapping into the thing the cash already is. Both
    /// routes leave the chat on the stack, so satisfying the requirement returns to an ungated screen.
    private func addFunds() {
        guard let gateMint, gateMint != .usdf else {
            Analytics.groupGateFundingTapped(method: .addCash, gateMint: gateMint)
            router.presentAddMoney(.general, source: .chat)
            return
        }
        guard canPayForGateShortfall(buying: gateMint) else {
            Analytics.groupGateFundingTapped(method: .addCash, gateMint: gateMint)
            router.presentAddMoney(.buyCurrency, source: .buyShortfall)
            return
        }
        Analytics.groupGateFundingTapped(method: .buyToken, gateMint: gateMint)
        router.push(.buyCurrency(gateMint))
    }

    /// Whether one held balance can pay for the gap, as the buy flow pays from a single source and
    /// can't spend the token being bought. With no gap to state, any spendable balance will do.
    private func canPayForGateShortfall(buying mint: PublicKey) -> Bool {
        let rate = ratesController.rateForBalanceCurrency()
        let sources = session.balances(for: rate).filter {
            $0.stored.mint != mint && $0.exchangedFiat.hasDisplayableValue()
        }
        guard let needed = gateShortfall?.converted(to: .usd, rates: ratesController.cachedRates) else {
            return !sources.isEmpty
        }
        return sources.contains { $0.exchangedFiat.usdfValue >= needed }
    }

    /// Sends `Group: Gate Shown` the first time this visit draws a join gate. A gate that is
    /// still `.undetermined` waits for its answer; a member's read-only panel isn't a join gate.
    private func reportGateShown(_ gate: ConversationGatePresentation) {
        guard !didReportGate, let group = groupConversation else { return }
        let access: GroupAccess
        switch gate {
        case .join:                          access = .eligible
        case .blocked:                       access = .blocked
        case .open, .undetermined, .readOnly: return
        }
        didReportGate = true
        Analytics.groupGateShown(
            access: access,
            gateMint: group.rules.gateMint,
            memberCount: group.rosterSummary.memberCount
        )
    }

    /// Moves the READ pointer past a message the transcript reports on screen, once scrolling settles.
    private func markSeen(_ messageID: MessageID) {
        guard let conversationID else { return }
        if let coordinator, coordinator.conversationID == conversationID {
            coordinator.pendingRead.markSeen(messageID)
        } else {
            conversationController.advanceReadPointer(to: messageID, in: conversationID)
        }
    }

    /// Whether rows on screen count as read: only while the app is in front, since UIKit keeps
    /// applying transcript updates in the background, and never under the gate's blur.
    private func reportsReads(gate: ConversationGatePresentation) -> Bool {
        scenePhase == .active && !gate.obscuresTranscript
    }

    /// Everything the screen does once the gate lets it read. Factored out of the opening `.task`
    /// because a join opens the gate mid-screen, which does not re-run that task.
    private func loadTranscript(for conversationID: ConversationID) async {
        // A chat stored up to its feed head opens from disk; one behind it catches up from its
        // cursor; one never loaded fetches the newest page. Missed-while-open windows are reconciled
        // by the foreground / reconnect / live-gap triggers instead.
        // Only a sync that reached the head seats the badge's arrival cutoff; after a failed one, the
        // next transcript landing does, whichever path runs it.
        await conversationController.syncTranscript(for: conversationID, trigger: .open) {
            // The coordinator may not exist yet; `syncCoordinator` applies this when it builds one.
            visit.loadedConversationID = conversationID
            if let coordinator, coordinator.conversationID == conversationID {
                coordinator.jumpBadge.openingLoadLanded()
            }
        }
        // Reading the thread clears its own delivered pushes; other chats keep theirs.
        await pushController.clearDeliveredNotifications(for: [conversationID])
        didInitialRead = true
    }

    /// The gate panel's Join: joins the chat, which seats membership and re-resolves the gate to
    /// ``ConversationGatePresentation/open``. A refused join leaves the screen exactly as it was, so
    /// the failure has to be said out loud rather than shown by the gate not moving.
    private func joinChat() {
        guard let conversationID, !isJoiningChat else { return }
        isJoiningChat = true
        // Read before the join, which seats a roster that already counts the viewer.
        let memberCount = groupConversation?.rosterSummary.memberCount ?? 0
        // From the rules, not the gate: a successful join opens the gate, which then names no mint.
        let gateMint = groupConversation?.rules.gateMint
        Task {
            defer { isJoiningChat = false }
            do {
                try await conversationController.join(conversationID: conversationID)
                Analytics.communityChatJoined(error: nil, memberCount: memberCount, gateMint: gateMint, chatID: conversationID)
                await loadTranscript(for: conversationID)
            } catch {
                Analytics.communityChatJoined(error: error, memberCount: memberCount, gateMint: gateMint, chatID: conversationID)
                let banned: Bool = { if case ErrorJoinChat.banned = error { return true } else { return false } }()
                session.dialogItem = DialogItem.alert(
                    title: banned ? GroupModerationCopy.bannedTitle : "Couldn't Join Chat",
                    subtitle: banned ? GroupModerationCopy.bannedSubtitle(groupName: title) : joinFailureSubtitle(error)
                ) {
                    DialogAction.okay(kind: .standard)
                }
            }
        }
    }

    /// `rulesNotSatisfied` is the server disagreeing with the gate this screen just drew, so it gets
    /// the one message the user can act on; everything else is a generic retry.
    private func joinFailureSubtitle(_ error: Error) -> String {
        guard case ErrorJoinChat.rulesNotSatisfied = error else {
            return "Something went wrong. Please try again."
        }
        return "You don't meet this chat's requirements yet."
    }

    private func openLink(_ url: URL) {
        // A link to a message in this chat jumps in place; routing it would remount the chat.
        if Route.isFlipcashLink(url),
           case .chatMessage(let chatID, let messageID)? = Route(url: url)?.path,
           chatID == conversationID {
            land(on: messageID)
            return
        }
        ChatLinkOpener(
            openDeepLink: { container.deepLinkController.open($0, sourceChat: conversationID) },
            openExternally: {
                ExternalLinkOpener(session: session, trustedWebsites: container.trustedWebsites).open($0)
            }
        ).open(url)
    }

    /// Opens the share sheet on the widget's person, with the public link their own You tab shares.
    private func shareProfile(_ card: LinkCard.User, displayName: String?) {
        let item = TipCodeShareItem.profile(url: card.url, displayName: displayName)
        ShareSheet.present(activityItem: item) { _ in }
    }

    /// The session profile as a card, for a widget naming the viewer's own handle. Read from `body`,
    /// so a picture landing redraws it. Nil until the profile has a claimed handle.
    private var ownProfile: OwnProfileCard? {
        guard let profile = sessionContainer.session.profile, let username = profile.username else { return nil }
        let userID = sessionContainer.session.userID
        return OwnProfileCard(
            username: username,
            resolved: LinkCard.User.Resolved(
                userID: userID,
                isOwn: true,
                displayName: profile.displayName ?? "",
                handle: username.handle,
                joined: nil,
                imageData: sessionContainer.profileAvatars.data(for: userID),
                blurHash: profile.profilePicture?.thumbnailBlurhash
            )
        )
    }

    /// Looks up a tapped `@handle` and opens whoever it names. Resolved on tap rather than as the
    /// message maps: a transcript full of handles would otherwise cost a lookup per handle for
    /// people nobody taps.
    private func openMention(_ username: Username) {
        guard tappedMention == nil else { return }
        tappedMention = username
    }

    private func open(_ destination: MentionTapDestination, for username: Username) {
        switch destination {
        case .memberTray(let userID):
            guard let conversationID else { return }
            memberTrayTarget = MemberTapRoute.mention(
                of: userID,
                in: conversationID,
                isGroup: groupConversation != nil,
                counterpart: tipCounterpart?.userID
            )
        case .ownTipCard:
            router.showOwnTipCard()
        case .noSuchAccount:
            session.dialogItem = .info(title: "No Such Account", subtitle: "Nobody has claimed \(username.handle)")
        case .lookupFailed:
            session.showConnectionFailure(.error(
                title: "Couldn't Open Profile",
                subtitle: "Please check your connection and try again"
            ))
        }
    }

    /// Where a tapped link card lands, which is not the same place for every kind.
    ///
    /// A cash card goes out through the deep-link path its URL would have taken — claiming is that
    /// path's job and the card has no part in it — unless the viewer can't chat here. A
    /// group card and a token card push onto this chat's own stack instead, so back returns to the
    /// conversation that held the link: the deep-link handler's `.chat` and `.token` routes both
    /// replace the stack. A group card opens the group's profile, whose Open Chat leads to the chat;
    /// the chat gates itself, offering the join or the buy, so the card never joins from here.
    private func openLinkCard(_ card: LinkCard, messageStableID: String) {
        switch card {
        case .cash(let cash):
            switch gate.cashCollectionBlock(allowsReactions: gateVerdicts.allowsReactions) {
            case nil:
                break
            case .notMember:
                session.dialogItem = .info(title: "Join to Collect", subtitle: "Join this chat to collect cash sent in it.")
                return
            case .cannotChat:
                session.dialogItem = .info(title: "Chat to Collect", subtitle: "Only people who can chat here can collect cash sent in it.")
                return
            }
            noteCashLinkTap(entropy: cash.entropy, messageStableID: messageStableID)
            openLink(card.url)
        case .web:
            // Through the same "You're Leaving Flipcash" path as a tap on the link text.
            openLink(card.url)
        case .message:
            // The card and its Join, Buy and Request buttons all lead to the message: in place in
            // this chat, else its landing, where the chat gates itself and offers the join, the buy
            // or the request. The card never joins, buys or requests from here.
            openLink(card.url)
        case .group(let group):
            // An invite link opens its own preview, which sends a member on to the chat.
            guard let chatID = group.chatID else {
                openLink(card.url)
                return
            }
            // A link to the chat already on screen has nowhere to go.
            guard chatID != conversationID else { return }
            Analytics.groupInviteFollowed(source: .chatCard)
            // The group's profile, seeded from the card's own lookup as a featured group seeds it;
            // its Open Chat leads on to the chat. Before the lookup answers there is nothing to
            // seed it with, so the tap opens the chat, which fetches the group by its id.
            if let conversation = sessionContainer.linkCardFeed.groupConversation(for: card) {
                conversationController.hold(conversation)
                router.push(.chatProfile(chatID, origin: .link))
            } else {
                router.push(.tipConversation(chatID))
            }
        case .token(let token):
            Analytics.tokenInfoOpened(from: .openedFromChat, mint: token.mint)
            router.push(.currencyInfo(token.mint))
        case .user:
            // The card is its own button, disabled with no account behind it, so a tap always
            // finds the lookup's answer here.
            guard case .user(.resolved(let user))? = sessionContainer.linkCardFeed.known(card) else { return }
            if user.isOwn {
                router.showOwnTipCard()
                return
            }
            // A link to the person this DM is already with has nowhere to go.
            guard user.userID != tipCounterpart?.userID else { return }
            // Their profile, as a tapped `@handle` opens it; its Message button leads on to the DM.
            router.push(.userProfile(user.userID, origin: .mention))
        }
    }

    /// Arms the thank-you for a voucher someone else sent, in a chat the viewer can post to. The
    /// reply goes out only if the claim this tap starts collects — see ``CashLinkClaimReplies``.
    private func noteCashLinkTap(entropy: String, messageStableID: String) {
        guard !gate.replacesComposer,
              let coordinator,
              let message = coordinator.loader.messages.first(where: { $0.stableID == messageStableID }),
              !message.isFromSelf(conversationController.selfUserID)
        else { return }
        coordinator.claimReplies.tapped(entropy: entropy, messageID: message.id)
    }

    /// Builds (or clears) the transcript loader/coordinator as the conversation id resolves — including
    /// a re-resolution to a *different* id (a contact's pre-assigned chat id replaced by the
    /// server-assigned one), which must re-window the new conversation, not keep rendering the old.
    private func syncCoordinator(_ id: ConversationID?) {
        let held = visit.coordinator
        if visit.ensureCoordinator(for: id, make: makeCoordinator) !== held {
            coordinatorGeneration += 1
        }
    }

    private func makeCoordinator(_ id: ConversationID) -> ConversationLoadCoordinator {
        ConversationLoadCoordinator(
            conversationID: id,
            controller: conversationController,
            session: session,
            knownAuthors: sessionContainer.knownAuthors,
            paymentRequests: sessionContainer.paymentRequests,
            sendBack: makeSendBack(id),
            openingLoadLanded: visit.loadedConversationID == id
        )
    }


}

/// A chat screen's per-visit coordinator and load and draft bookkeeping, which nothing rendered observes.
@MainActor
final class ConversationVisitState {
    var coordinator: ConversationLoadCoordinator?
    var loadedConversationID: ConversationID?
    var restoredDraftID: ConversationID?
    /// Whether the composer held the keyboard when the current run of mention-invite trays opened.
    var restoreKeyboardAfterMentionInvite = false

    /// The held coordinator, or one built for `id` when none is held; never replaces or commits a held one.
    func firstCoordinator(
        for id: ConversationID?,
        make: (ConversationID) -> ConversationLoadCoordinator
    ) -> ConversationLoadCoordinator? {
        if let coordinator { return coordinator }
        return ensureCoordinator(for: id, make: make)
    }

    /// The coordinator for `id`, replacing a held one for another id after committing its pending read.
    func ensureCoordinator(
        for id: ConversationID?,
        make: (ConversationID) -> ConversationLoadCoordinator
    ) -> ConversationLoadCoordinator? {
        if coordinator?.conversationID == id {
            return coordinator
        }
        coordinator?.pendingRead.commit()
        guard let id else {
            coordinator = nil
            return nil
        }
        let created = make(id)
        coordinator = created
        return created
    }
}

/// The undrawable emoji and the reaction strip's catalog, loaded once per process off the main thread.
@MainActor
final class ReactionEmojiCache {

    /// Shared process-wide cache for reaction strip and emoji picker filtering.
    static let shared = ReactionEmojiCache()

    /// Immutable filtered catalog data produced off the main thread.
    nonisolated struct Snapshot: Sendable {
        let undrawable: Set<String>
        let stripCatalog: [String]
    }

    /// Cached snapshot once loaded, or nil before the first load completes.
    private(set) var snapshot: Snapshot?
    private var loadTask: Task<Snapshot?, Never>?

    private let loadCatalog: @Sendable () async throws -> EmojiCatalogContents
    private let loadUndrawable: @Sendable ([EmojiCatalogEntry]) async -> Set<String>

    /// Creates a cache backed by the given catalog and drawability loaders.
    init(
        loadCatalog: @escaping @Sendable () async throws -> EmojiCatalogContents = { try await EmojiCatalog.shared.load() },
        loadUndrawable: @escaping @Sendable ([EmojiCatalogEntry]) async -> Set<String> = { UndrawableEmojiCache.shared.undrawable(in: $0) }
    ) {
        self.loadCatalog = loadCatalog
        self.loadUndrawable = loadUndrawable
    }

    /// Emoji this OS build cannot draw, or empty while the first load is still in flight.
    var undrawable: Set<String> { snapshot?.undrawable ?? [] }

    /// The catalog's first category filtered to drawable emoji, or empty while loading.
    var stripCatalog: [String] { snapshot?.stripCatalog ?? [] }

    /// Loads and filters the catalog off the main thread once; later calls return immediately.
    func warmIfNeeded() async {
        if snapshot != nil { return }
        if let loadTask {
            _ = await loadTask.value
            return
        }
        let loadCatalog = loadCatalog
        let loadUndrawable = loadUndrawable
        let task = Task.detached(priority: .utility) { () -> Snapshot? in
            guard let contents = try? await loadCatalog() else { return nil }
            let undrawable = await loadUndrawable(contents.emoji)
            let first = contents.categories.first
            let stripCatalog = contents.emoji
                .filter { $0.category == first && !undrawable.contains($0.emoji) }
                .map(\.emoji)
            return Snapshot(undrawable: undrawable, stripCatalog: stripCatalog)
        }
        loadTask = task
        let result = await task.value
        loadTask = nil
        if let result {
            snapshot = result
        }
    }
}

// MARK: - Title -

/// Avatar + name, left-aligned in the principal slot and sized to run from the back button to the
/// bar's trailing margin (the system toolbar won't honor maxWidth on a principal item). When
/// `onTap` is non-nil the whole item becomes a button that opens the counterpart's contact card or
/// profile screen.
private struct ConversationTitleItem: View {

    let title: String
    /// The line under the title — a group's member count. Nil in a DM, where the title sits
    /// vertically centred on its own.
    let subtitle: String?
    let contact: ResolvedContact?
    let conversationID: ConversationID?
    let imageData: Data?
    let blurhash: String?
    let width: CGFloat
    var mute: ConversationMuteState? = nil
    let onTap: (() -> Void)?
    let opensProfile: Bool

    var body: some View {
        let label = ConversationTitleLabel(
            title: title,
            subtitle: subtitle,
            contact: contact,
            conversationID: conversationID,
            imageData: imageData,
            blurhash: blurhash,
            width: width,
            mute: mute
        )
        if let onTap {
            let hint = opensProfile ? "Opens profile" : (contact != nil ? "Opens contact card" : "Adds to Contacts")
            Button(action: onTap) { label }
                .buttonStyle(.plain)
                // The button reads as one element, so the bell's own label is discarded. Read from
                // the mute here rather than kept as a flag, and a moment stale at the instant a
                // timed one lapses — this redraws on store changes, not on the bell's clock.
                .accessibilityLabel(
                    [title, subtitle, mute?.isActive() == true ? "muted" : nil]
                        .compactMap { $0 }
                        .joined(separator: ", ")
                )
                .accessibilityHint(hint)
        } else {
            label
        }
    }
}

/// A chat's avatar and name as its navigation bar shows them, laid out across `width`.
struct ConversationTitleLabel: View {

    let title: String
    let subtitle: String?
    let contact: ResolvedContact?
    let conversationID: ConversationID?
    let imageData: Data?
    let blurhash: String?
    let width: CGFloat
    var mute: ConversationMuteState? = nil

    var body: some View {
        HStack(spacing: 12) {
            ContactAvatarView(
                id: contact?.contactId ?? conversationID?.description ?? title,
                displayName: title,
                imageData: imageData,
                blurhash: blurhash,
                size: 44
            )
            .accessibilityHidden(true)
            // The 44pt avatar already sets the bar's height, so the second line costs nothing and a
            // titled-only DM keeps the layout it has (nodes 10125:19191-19194).
            VStack(alignment: .leading, spacing: 0) {
                HStack(spacing: 4) {
                    Text(title)
                        .font(.default(size: 17, weight: .semibold))
                        .foregroundStyle(Color.textMain)
                        .lineLimit(1)
                    MuteBell(mute)
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.default(size: 13, weight: .regular))
                        .foregroundStyle(Color.textMain.opacity(0.6))
                        .lineLimit(1)
                }
            }
            .accessibilityElement(children: .combine)
        }
        .frame(width: width, alignment: .leading)
    }
}

