//
//  ChatScreenRepresentable.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import PhotosUI
import SwiftUI
import UIKit
import FlipcashCore
import FlipcashUI

/// Hosts the fully-UIKit chat (transcript + bar) inside SwiftUI. SwiftUI supplies the already-mapped
/// messages and hosts the single bottom bar — Send Cash beside the composer — pinned to the keyboard
/// layout guide. All scroll, keyboard, and flow-under behavior lives in the UIKit screen.
struct ChatScreenRepresentable: UIViewControllerRepresentable {

    let items: [ChatItem]
    /// Fired when the transcript nears the top — the owner fetches the next older page (the
    /// transcript preserves scroll offset across the prepend). This is the incremental
    /// reverse-infinite paging that the UIKit rebuild exists to enable.
    let onReachTop: () -> Void
    /// Fired when the user taps a failed outgoing row; the argument is the message's stable id (its
    /// client message id). The owner re-sends it.
    let onRetry: (String) -> Void
    /// Fired when the user taps a cash card; the argument is the message's stable id. The owner opens
    /// that token's currency info.
    let onCashCardTap: (String) -> Void
    /// Fired with a payment request's id bytes when its card is tapped. The owner opens Request details.
    var onPaymentRequestTap: (Data) -> Void = { _ in }
    /// Fired with a payment request's id bytes when its ticket's Pay is tapped. The owner opens the
    /// Pay tray; `nil` opens Request details as a tap on the card does.
    var onPaymentRequestPay: ((Data) -> Void)? = nil
    /// Fired with a cash message's id when its receiver taps Send Back.
    var onSendBack: (String) -> Void = { _ in }
    /// Fired when the user taps a URL in a message. The owner routes it through the deep-link handler,
    /// falling back to the system browser.
    let onOpenURL: (URL) -> Void
    /// Fired when the user taps an `@handle` in a message. The owner looks the handle up and opens
    /// that person's profile.
    let onMentionTap: (Username) -> Void
    /// Fired when the Share button on a shared-profile widget is tapped, with the name it shows once resolved.
    let onShareProfile: (LinkCard.User, String?) -> Void
    let ownProfile: OwnProfileCard?
    /// Fired when the user taps the card drawn in place of a link, with the whole card and the
    /// stable id of the message it came on. The owner decides where it lands, which differs by kind.
    let onLinkCardTap: (LinkCard, String) -> Void
    /// Where a link card looks its link up — see ``LinkCardFeed``. Container-scoped, so it outlives
    /// both this view and the rows that subscribe to it.
    let linkCardSource: any LinkCardSource
    /// The "Update Flipcash" capsule an `.updateApp` bubble draws, or nil while no newer version is known.
    let updateAction: ChatBubbleAction?
    /// The app's toast, raised over the bar and narrowed to its width while the chat is open. Passed in:
    /// the bar's hosting controller doesn't inherit the environment.
    let toasts: ToastController
    /// Fired when the user taps the "Encrypted" marker above a DM's first encrypted message.
    let onEncryptionMarkerTap: () -> Void
    /// Fired when the user taps Invite People on the group-ready card.
    let onInviteCardTap: () -> Void
    /// Fired when the user taps an inviter's name in a group's invite notice, and an author's face
    /// in its gutter while `onAuthorAvatarTap` is nil, with that user's id.
    let onAuthorTap: (UserID) -> Void
    /// Fired when the user taps an author's face in a group's gutter, with that author's user id;
    /// nil sends the tap to `onAuthorTap`.
    var onAuthorAvatarTap: ((UserID) -> Void)? = nil
    /// Fired when a context-menu action is chosen on a row, with the row's stable id. Copy never
    /// arrives here — the transcript puts the text on the pasteboard itself.
    let onMessageAction: (String, MessageCapability) -> Void
    /// Brings the quoted original into the loader's window; the scroll follows here.
    let onQuoteTap: (String) -> Void
    /// Fired with the newest message someone else sent that the reader has had on screen, each time
    /// it moves forward.
    let onMessagesSeen: (MessageID) -> Void
    /// Whether rows on screen count as read right now.
    let reportsReads: Bool
    /// The jump-to-bottom badge's count. Observed by the coordinator, not read by the owning view's
    /// body, so a change redraws only the button. Nil shows no badge.
    let jumpBadge: JumpBadgeCount?
    /// Fired on the reader's first drag after the opening scroll.
    let onUserScrollBegan: () -> Void
    /// Fired when a reaction pill is tapped: the row's stable id and the toggled emoji.
    let onReactionTap: (String, String) -> Void
    /// Fired when a reaction pill is long-pressed: the row's stable id and emoji, to open the
    /// reactors sheet scoped to it.
    let onReactionLongPress: (String, String) -> Void
    /// Fired when a row's trailing "+" reaction pill is tapped, with the row's stable id.
    let onReactionAdd: (String) -> Void
    /// Fired when a row's leading "$" is tapped, with the row's stable id.
    let onReactionBoost: (String) -> Void
    /// Supplies the long-press strip's content for a message — see
    /// `ChatScreenViewController.reactionStripEntries`.
    let reactionStripEntries: (ChatMessage) -> [ReactionStrip.Entry]
    /// Fired when the long-press strip's emoji is tapped: the row's stable id and the toggled emoji.
    let onReactionStripSelect: (String, String) -> Void
    /// Fired when the long-press strip's "+" is tapped, with the row's stable id.
    let onReactionStripAdd: (String) -> Void
    let showsSendCash: Bool
    let conversationID: ConversationID?
    let symbol: String
    let onSendCash: () -> Void
    let conversationController: ConversationController
    let barModel: ConversationBarModel
    let composer: ComposerModel
    /// The row an edit is open on, or nil. Passed in rather than read off `composer` inside the
    /// representable so that the owning view's body depends on it — which is what gets
    /// `updateUIViewController` called, and the edit backdrop taken down, when the edit ends.
    let editingStableID: String?
    /// Raise the keyboard when the screen first appears (post-tip open). The UIKit screen focuses
    /// the composer field in `viewDidAppear` — a hosted SwiftUI `@FocusState` never presents the
    /// keyboard across the hosting boundary.
    let focusOnAppear: Bool
    /// Whether the chat's participation rules leave this user anything to type, and whether they
    /// may read at all. Drives the gate panel in place of the bar and the blur over the transcript.
    let gate: ConversationGatePresentation
    /// Whether the gate's decorative shapes are drawn behind the blur — see
    /// ``GatePreviewPlaceholder``. Set for a chat the viewer cannot read and has no history of.
    let showsGatePlaceholder: Bool
    /// Display name of the mint the gate's requirement names, once resolved.
    let gateMintName: String?
    /// How much more the gate's minimum asks the user to hold, when there is a gap to state.
    let gateShortfall: FiatAmount?
    /// Restates the gate's USD amounts for the viewer.
    let gateDisplayCurrency: DisplayCurrency
    /// Opens the buy or add-cash flow from the gate panel's CTA.
    let onGateAddFunds: () -> Void
    /// Joins the chat from the gate panel's Join button.
    let onGateJoin: () -> Void
    /// Whether a join is in flight; the gate panel's button stops taking taps.
    let isJoiningChat: Bool
    /// The group's mention picker, or `nil` in a DM.
    let mentions: MentionPickerModel?
    /// Non-member mention invites docked above the composer, or `nil` in a DM.
    var mentionInvites: MentionInviteOffers? = nil
    /// Avatar bytes for the group's members, keyed by user id. Empty in a DM, and empty for a group
    /// until the pictures download — the rows fall back to a BlurHash, then a monogram.
    let authorAvatars: [UserID: Data]
    /// Whether the chat takes photos; false for an E2EE DM.
    var acceptsMedia: Bool = false
    /// Receives a photo taken with the camera card, which the representable opens over the composer
    /// and closes again once the photo is handed over.
    /// Returns the chip the photo was staged as, which the capture shrinks into.
    var onCameraCapture: (ChatCameraCapture) -> ComposerChip.ID? = { _ in nil }
    /// Receives the photos added from the attach menu's photo card, in the order they were
    /// selected, with the loader already reading them. Returns the chip the first was staged as,
    /// which the card shrinks into, when it could be staged at once.
    var onPhotosAdded: ([PhotosPickerItem], ChatPhotoPreloader<PhotosPickerItem>) -> ComposerChip.ID? = { _, _ in nil }
    /// Receives images dropped on the bar.
    var onImagesDropped: ([NSItemProvider]) -> Void = { _ in }
    /// Fired with a text message's words once it has sent.
    var onTextSent: (String) -> Void = { _ in }
    /// Receives images pasted into the composer's field.
    var onImagesPasted: ([NSItemProvider]) -> Void = { _ in }
    /// Mints a signed download URL for a photo in this chat. The transcript's resolver caches what it
    /// returns and never asks for a photo drawn only from its BlurHash.
    var mintMediaURL: (BlobID) async throws -> BlobDownloadLink? = { _ in nil }
    /// Decrypts the chat's end-to-end encrypted photo blobs, or nil while its key is unknown.
    var mediaBlobDecrypt: () async -> ChatMediaURLResolver.BlobDecrypt? = { nil }
    /// Fired when the user taps a photo the viewer may see. The owner opens the full-screen viewer.
    var onMediaTap: (ChatMediaViewerRequest) -> Void = { _ in }
    /// Room the transcript reserves under the navigation bar for the anchors above it.
    var transcriptTopInset: CGFloat = 0
    /// Fired as the reader scrolls, with how far in points they sit above the newest messages.
    var onDistanceFromNewestChange: (CGFloat) -> Void = { _ in }
    /// A band above the newest messages a released scroll settles out of, to either edge.
    var snapDistanceFromNewest: CGFloat? = nil
    /// The latest request to land on a message, from a message link; each new token scrolls once.
    var messageJump: MessageJump? = nil
    /// Draws the transcript alone, for the chat list's long-press preview: no bar, no jump button,
    /// no touches, opened at the newest message. Read reporting is the caller's to turn off, through
    /// `reportsReads` and `onMessagesSeen`, as it is for the screen.
    var isReadOnlyPreview = false
    /// Lets a received bill lower and restore this screen's keyboard.
    var keyboardHandle: ChatKeyboardHandle?
    /// Where a request sent from this chat's tray lands; see ``TicketFlight``.
    var ticketFlight: TicketFlight?

    func makeUIViewController(context: Context) -> ChatScreenViewController {
        if isReadOnlyPreview { return makePreviewController(context: context) }
        let jump = JumpToBottomModel()
        context.coordinator.jump = jump
        updateBarCallbacks(on: context.coordinator)
        let barHost = UIHostingController(rootView: bar(coordinator: context.coordinator))
        context.coordinator.lastBarKey = currentBarKey
        barHost.view.backgroundColor = .clear
        // The bar's content is pinned to the bottom of this view and overhangs the top while the
        // height constraint catches up, so the overhang has to be allowed to draw.
        barHost.view.clipsToBounds = false
        // The screen places the bar, clear of the keyboard and resting partway into the home
        // indicator's safe area. Left to respect that safe area, the bar pushes its content up by
        // however far it rests into it, past the clip's top edge.
        barHost.safeAreaRegions = []
        let jumpHost = UIHostingController(rootView: JumpToBottomOverlay(jump: jump, model: barModel))
        jumpHost.view.backgroundColor = .clear
        // The badge stands past the button's top edge.
        jumpHost.view.clipsToBounds = false
        jumpHost.safeAreaRegions = []
        let screen = ChatScreenViewController(bar: barHost.view, barController: barHost, jump: jump, jumpButtonController: jumpHost)
        keyboardHandle?.screen = screen
        screen.ticketFlight = ticketFlight
        screen.focusesComposerOnAppear = focusOnAppear
        screen.isTranscriptObscured = gate.obscuresTranscript
        screen.showsGatePlaceholder = showsGatePlaceholder
        screen.barRestingDrop = BarMetrics.compactDrop
        screen.authorAvatars = authorAvatars
        screen.transcriptTopInset = transcriptTopInset
        screen.onDistanceFromNewestChange = onDistanceFromNewestChange
        screen.snapDistanceFromNewest = snapDistanceFromNewest
        screen.onReachTop = onReachTop
        screen.onRetry = onRetry
        screen.onCashCardTap = onCashCardTap
        screen.onPaymentRequestTap = onPaymentRequestTap
        screen.onPaymentRequestPay = onPaymentRequestPay
        screen.onSendBack = onSendBack
        screen.onOpenURL = onOpenURL
        screen.onMentionTap = onMentionTap
        screen.onShareProfile = onShareProfile
        screen.ownProfile = ownProfile
        screen.onLinkCardTap = onLinkCardTap
        screen.linkCardSource = linkCardSource
        screen.updateAction = updateAction
        screen.onMediaTap = onMediaTap
        screen.acceptsPastedImages = acceptsMedia && editingStableID == nil
        screen.onImagesPasted = onImagesPasted
        context.coordinator.mintMediaURL = mintMediaURL
        context.coordinator.mediaBlobDecrypt = mediaBlobDecrypt
        screen.mediaURLResolver = context.coordinator.mediaURLResolver
        screen.pendingMediaImage = { [conversationController] id in
            conversationController.pendingMediaImage(forMessageID: id)
        }
        screen.pendingMediaProgress = { [conversationController] id in
            conversationController.pendingMediaProgress(forMessageID: id)
        }
        screen.onEncryptionMarkerTap = onEncryptionMarkerTap
        screen.onInviteCardTap = onInviteCardTap
        screen.onAuthorTap = onAuthorTap
        screen.onAuthorAvatarTap = onAuthorAvatarTap
        screen.onMessageAction = keyboardFollowing(onMessageAction, screen: screen)
        screen.onQuoteTap = { [weak screen] stableID in
            onQuoteTap(stableID)
            // The reveal may have to move the loader's anchor first, so the scroll records a
            // pending target when the row is not in the window yet.
            screen?.scrollToMessage(id: stableID)
        }
        screen.onReactionTap = onReactionTap
        screen.onReactionLongPress = onReactionLongPress
        screen.onReactionAdd = onReactionAdd
        screen.onReactionBoost = onReactionBoost
        screen.reactionStripEntries = reactionStripEntries
        screen.onReactionStripSelect = onReactionStripSelect
        screen.onReactionStripAdd = onReactionStripAdd
        screen.onCancelEdit = { [composer] in composer.endEditing() }
        screen.onMentionRoomChange = { [mentions] room in mentions?.room = room }
        screen.onMessagesSeen = onMessagesSeen
        screen.onUserScrollBegan = onUserScrollBegan
        screen.reportsReads = reportsReads
        perform(messageJump, on: screen, coordinator: context.coordinator)
        screen.update(items: items)
        context.coordinator.barHost = barHost
        context.coordinator.screen = screen
        context.coordinator.observe(jumpBadge)
        context.coordinator.lastMessageID = lastMessageID(of: items)
        return screen
    }

    /// The transcript with the same rows, cells and attribution as the screen, over a plain empty
    /// bar the clip closes to nothing. Nothing in it takes a touch.
    private func makePreviewController(context: Context) -> ChatScreenViewController {
        let screen = ChatScreenViewController(bar: UIView())
        screen.opensAtUnreadDivider = false
        screen.authorAvatars = authorAvatars
        screen.ownProfile = ownProfile
        screen.linkCardSource = linkCardSource
        screen.updateAction = updateAction
        context.coordinator.mintMediaURL = mintMediaURL
        context.coordinator.mediaBlobDecrypt = mediaBlobDecrypt
        screen.mediaURLResolver = context.coordinator.mediaURLResolver
        screen.reactionStripEntries = reactionStripEntries
        screen.onMessagesSeen = onMessagesSeen
        screen.reportsReads = reportsReads
        screen.loadViewIfNeeded()
        screen.view.isUserInteractionEnabled = false
        screen.setBarHeight(0, accessories: BarAccessories())
        screen.update(items: items)
        context.coordinator.screen = screen
        context.coordinator.lastMessageID = lastMessageID(of: items)
        return screen
    }

    func updateUIViewController(_ screen: ChatScreenViewController, context: Context) {
        if isReadOnlyPreview {
            screen.authorAvatars = authorAvatars
            screen.onMessagesSeen = onMessagesSeen
            screen.reportsReads = reportsReads
            screen.update(items: items)
            return
        }
        #if DEBUG
        ChatTypingBenchmarkProbe.representableDidUpdate(screen)
        #endif
        // Always refresh the bar's callbacks so closures never capture stale screen state, but
        // only replace `barHost.rootView` when one of the bar's rendered inputs actually changed.
        updateBarCallbacks(on: context.coordinator)
        let barKey = currentBarKey
        if barKey != context.coordinator.lastBarKey {
            context.coordinator.lastBarKey = barKey
            context.coordinator.barHost?.rootView = bar(coordinator: context.coordinator)
        }
        screen.isTranscriptObscured = gate.obscuresTranscript
        screen.showsGatePlaceholder = showsGatePlaceholder
        screen.barRestingDrop = BarMetrics.compactDrop
        screen.transcriptTopInset = transcriptTopInset
        screen.onDistanceFromNewestChange = onDistanceFromNewestChange
        screen.snapDistanceFromNewest = snapDistanceFromNewest
        screen.authorAvatars = authorAvatars
        screen.onReachTop = onReachTop
        screen.onRetry = onRetry
        screen.onCashCardTap = onCashCardTap
        screen.onPaymentRequestTap = onPaymentRequestTap
        screen.onPaymentRequestPay = onPaymentRequestPay
        screen.onSendBack = onSendBack
        screen.onOpenURL = onOpenURL
        screen.onMentionTap = onMentionTap
        screen.onShareProfile = onShareProfile
        screen.ownProfile = ownProfile
        screen.onLinkCardTap = onLinkCardTap
        screen.linkCardSource = linkCardSource
        screen.updateAction = updateAction
        screen.onMediaTap = onMediaTap
        screen.acceptsPastedImages = acceptsMedia && editingStableID == nil
        screen.onImagesPasted = onImagesPasted
        context.coordinator.mintMediaURL = mintMediaURL
        context.coordinator.mediaBlobDecrypt = mediaBlobDecrypt
        screen.onEncryptionMarkerTap = onEncryptionMarkerTap
        screen.onInviteCardTap = onInviteCardTap
        screen.onAuthorTap = onAuthorTap
        screen.onAuthorAvatarTap = onAuthorAvatarTap
        screen.onMessageAction = keyboardFollowing(onMessageAction, screen: screen)
        screen.onQuoteTap = { [weak screen] stableID in
            onQuoteTap(stableID)
            // The reveal may have to move the loader's anchor first, so the scroll records a
            // pending target when the row is not in the window yet.
            screen?.scrollToMessage(id: stableID)
        }
        screen.onReactionTap = onReactionTap
        screen.onReactionLongPress = onReactionLongPress
        screen.onReactionAdd = onReactionAdd
        screen.onReactionBoost = onReactionBoost
        screen.reactionStripEntries = reactionStripEntries
        screen.onReactionStripSelect = onReactionStripSelect
        screen.onReactionStripAdd = onReactionStripAdd
        screen.onCancelEdit = { [composer] in composer.endEditing() }
        screen.onMentionRoomChange = { [mentions] room in mentions?.room = room }
        screen.onMessagesSeen = onMessagesSeen
        context.coordinator.observe(jumpBadge)
        screen.onUserScrollBegan = onUserScrollBegan
        screen.reportsReads = reportsReads
        // The backdrop is raised from the menu action itself (see `keyboardFollowing`) because it
        // has to claim the menu's blur before the dismissal fades it; it comes down here, whichever
        // way the edit ended — cancelled, saved, or abandoned by a tap outside.
        if editingStableID == nil {
            screen.endEditSpotlight()
        }

        // Scroll only when the user's *own* message was just appended — a new trailing message id
        // (skipping any trailing receipt) that is from me — and the reader was scrolled up in
        // history. Received messages and prepended history leave the position alone. At the bottom,
        // ChatLayout's keep-at-bottom already follows the append on the batch's own spring, and a
        // second scroll on top of it fights that spring for the same offset.
        let newLastMessage = lastMessage(of: items)
        let newLastMessageID = newLastMessage?.id
        let lastIsOwnMessage = if case .message(let message) = newLastMessage { message.sender == .me } else { false }
        let appendedOwn = newLastMessageID != context.coordinator.lastMessageID && lastIsOwnMessage
        let wasAtBottom = screen.isTranscriptAtBottom
        // Before the items land, so a row still outside the window is recorded as the pending
        // target and the update that brings it in positions on it instead of at the bottom.
        perform(messageJump, on: screen, coordinator: context.coordinator)
        screen.update(items: items)
        if appendedOwn {
            // A send ends the walk back through reply quotes, wherever the reader was.
            screen.clearReplyReturns()
            if !wasAtBottom {
                screen.scrollToBottom(animated: true)
            }
        }
        context.coordinator.lastMessageID = newLastMessageID
    }

    /// Scrolls to `jump`'s message once per token.
    private func perform(_ jump: MessageJump?, on screen: ChatScreenViewController, coordinator: Coordinator) {
        guard let jump, jump.token != coordinator.lastJumpToken else { return }
        coordinator.lastJumpToken = jump.token
        // A link landing isn't a quote tap, so it leaves nothing to return to.
        screen.clearReplyReturns()
        screen.scrollToMessage(id: jump.stableID)
    }

    /// Wraps the action handler so the screen follows the action. The menu dismissed the keyboard
    /// to present itself and the composer can't drive it back on its own — a hosted SwiftUI
    /// `@FocusState` doesn't make the field first responder — so only the screen can raise it for an
    /// edit, or hold it down for a delete, whose confirmation sheet it would otherwise cover. Edit
    /// also claims the menu's blur here, while the menu is still up, so the two states share one
    /// backdrop instead of fading one out and another in.
    private func keyboardFollowing(
        _ handler: @escaping (String, MessageCapability) -> Void,
        screen: ChatScreenViewController
    ) -> (String, MessageCapability) -> Void {
        { [weak screen] stableID, action in
            handler(stableID, action)
            switch action {
            case .edit:
                screen?.beginEditSpotlight(for: stableID)
                screen?.focusComposer()
            case .reply:
                screen?.focusComposer()
            // Each raises a sheet over the transcript, so the keyboard goes down first.
            case .delete, .report, .forward, .silence, .remove: screen?.dismissKeyboard()
            case .copy, .savePhoto, .saveAllPhotos, .pin, .unpin: break
            }
        }
    }

    private func lastMessage(of items: [ChatItem]) -> ChatItem? {
        items.last { if case .message = $0 { true } else { false } }
    }

    private func lastMessageID(of items: [ChatItem]) -> String? {
        lastMessage(of: items)?.id
    }

    private var currentBarKey: BarKey {
        BarKey(
            showsSendCash: showsSendCash,
            conversationID: conversationID,
            symbol: symbol,
            gate: gate,
            gateMintName: gateMintName,
            gateShortfall: gateShortfall,
            gateDisplayCurrency: gateDisplayCurrency,
            isJoiningChat: isJoiningChat,
            acceptsMedia: acceptsMedia,
            barModelID: ObjectIdentifier(barModel),
            composerID: ObjectIdentifier(composer),
            mentionsID: mentions.map(ObjectIdentifier.init),
            mentionInvitesID: mentionInvites.map(ObjectIdentifier.init),
            controllerID: ObjectIdentifier(conversationController),
            toastsID: ObjectIdentifier(toasts)
        )
    }

    private func updateBarCallbacks(on coordinator: Coordinator) {
        coordinator.barCallbacks = BarCallbacks(
            onSendCash: onSendCash,
            onGateAddFunds: onGateAddFunds,
            onGateJoin: onGateJoin,
            onCameraCapture: onCameraCapture,
            onPhotosAdded: onPhotosAdded,
            onImagesDropped: onImagesDropped
        )
        coordinator.attachActions = makeAttachActions(coordinator: coordinator)
    }

    private func makeAttachActions(coordinator: Coordinator) -> AttachActions {
        AttachActions(
            onCash: { [weak coordinator] in coordinator?.barCallbacks.onSendCash() },
            onCamera: { [weak coordinator] in coordinator?.openCard(.camera) },
            onPhotos: { [weak coordinator] in coordinator?.openCard(.photos) },
            onCameraCapture: { [weak coordinator] capture in
                coordinator?.closeCard { coordinator?.barCallbacks.onCameraCapture(capture) }
            },
            // Back into the menu, with the keyboard left where it was.
            onCameraCancel: { [model = barModel] in model.returnToMenu() },
            onPhotosAdd: { [weak coordinator] items, preloader in
                coordinator?.closeCard { coordinator?.barCallbacks.onPhotosAdded(items, preloader) }
            },
            onPhotosBack: { [model = barModel] in model.returnToMenu() }
        )
    }

    private func bar(coordinator: Coordinator) -> AnyView {
        let attachActions = makeAttachActions(coordinator: coordinator)
        coordinator.attachActions = attachActions
        return AnyView(
            ConversationBottomBar(
                showsSendCash: showsSendCash,
                conversationID: conversationID,
                symbol: symbol,
                onSendCash: { [weak coordinator] in coordinator?.barCallbacks.onSendCash() },
                model: barModel,
                composer: composer,
                gate: gate,
                gateMintName: gateMintName,
                gateShortfall: gateShortfall,
                gateDisplayCurrency: gateDisplayCurrency,
                onGateAddFunds: { [weak coordinator] in coordinator?.barCallbacks.onGateAddFunds() },
                onGateJoin: { [weak coordinator] in coordinator?.barCallbacks.onGateJoin() },
                isJoiningChat: isJoiningChat,
                mentions: mentions,
                mentionInvites: mentionInvites,
                acceptsMedia: acceptsMedia,
                onAttachOpen: { [weak coordinator, acceptsMedia] in
                    coordinator?.openAttach(acceptsMedia: acceptsMedia)
                },
                onTextSent: onTextSent,
                attachActions: attachActions,
                onImagesDropped: { [weak coordinator] providers in
                    coordinator?.barCallbacks.onImagesDropped(providers)
                },
                // Only a member can aim a reply, so the viewer may see what it quotes.
                quoteThumbnailLocation: { [resolver = coordinator.mediaURLResolver] kind in
                    await resolver.thumbnailLocation(for: kind, canReact: true)
                }
            )
            .environment(conversationController)
            .toastClearance(toasts, horizontalInset: BarMetrics.compactInset, overlap: BarMetrics.toastOverlap)
            .modifier(
                MeasuredBarHeight { height, accessories in
                    // After the update that measured it, not inside it. Resized inside an animated
                    // update, the host's new size joins that transaction: SwiftUI springs the root
                    // toward it and centres it meanwhile, lifting the whole bar by half the change.
                    DispatchQueue.main.async {
                        coordinator.screen?.setBarHeight(height, accessories: accessories)
                    }
                }
            )
            // Behind the bar and over the transcript, which the bar's host covers while the panel is
            // up: a touch anywhere outside the panel takes it down.
            .background { AttachPanelBackdrop(panel: barModel.attachPanel) }
            .modifier(BarOverflowReporting(model: barModel) { [weak coordinator] in coordinator?.screen })
        )
    }

    fileprivate struct BarKey: Equatable {
        let showsSendCash: Bool
        let conversationID: ConversationID?
        let symbol: String
        let gate: ConversationGatePresentation
        let gateMintName: String?
        let gateShortfall: FiatAmount?
        let gateDisplayCurrency: DisplayCurrency
        let isJoiningChat: Bool
        let acceptsMedia: Bool
        let barModelID: ObjectIdentifier
        let composerID: ObjectIdentifier
        let mentionsID: ObjectIdentifier?
        let mentionInvitesID: ObjectIdentifier?
        let controllerID: ObjectIdentifier
        let toastsID: ObjectIdentifier
    }

    fileprivate struct BarCallbacks {
        var onSendCash: () -> Void = {}
        var onGateAddFunds: () -> Void = {}
        var onGateJoin: () -> Void = {}
        var onCameraCapture: (ChatCameraCapture) -> ComposerChip.ID? = { _ in nil }
        var onPhotosAdded: ([PhotosPickerItem], ChatPhotoPreloader<PhotosPickerItem>) -> ComposerChip.ID? = { _, _ in nil }
        var onImagesDropped: ([NSItemProvider]) -> Void = { _ in }
    }

    func makeCoordinator() -> Coordinator { Coordinator(model: barModel, composer: composer) }

    @MainActor final class Coordinator {
        var barHost: UIHostingController<AnyView>?
        /// What the jump-to-bottom button shows; handed to the screen that drives it.
        var jump: JumpToBottomModel?
        weak var screen: ChatScreenViewController?
        let model: ConversationBarModel
        let composer: ComposerModel
        /// Draws the attach panel and cards over the keyboard while the composer keeps focus.
        let overlay: AttachKeyboardOverlay
        /// What the attach menu and its cards hand back, as of the latest render.
        var attachActions = AttachActions()
        /// The bar's latest action closures, refreshed on every update without rebuilding `barHost`.
        fileprivate var barCallbacks = BarCallbacks()
        /// The bar inputs last rendered into `barHost.rootView`.
        fileprivate var lastBarKey: BarKey?
        /// The last message jump performed, so a re-render doesn't scroll again.
        var lastJumpToken: Int?
        /// The badge whose count is being pushed to the screen.
        private var jumpBadge: JumpBadgeCount?

        init(model: ConversationBarModel, composer: ComposerModel) {
            self.model = model
            self.composer = composer
            self.overlay = AttachKeyboardOverlay(model: model)
        }

        /// Pushes `badge`'s count to the screen now and on every change, until another badge replaces it.
        func observe(_ badge: JumpBadgeCount?) {
            guard badge !== jumpBadge else { return }
            jumpBadge = badge
            pushBadgeCount()
        }

        private func pushBadgeCount() {
            guard let badge = jumpBadge else {
                screen?.unreadBelowCount = 0
                return
            }
            let count = withObservationTracking {
                badge.count
            } onChange: { [weak self] in
                Task { @MainActor [weak self] in
                    // A badge replaced since this was armed has nothing left to push.
                    guard let self, jumpBadge === badge else { return }
                    pushBadgeCount()
                }
            }
            if screen?.unreadBelowCount != count {
                screen?.unreadBelowCount = count
            }
        }

        /// `+` is opening the panel: over the keyboard while it is up and its window or the field's
        /// input view can carry the panel, else with the keyboard taken down.
        func openAttach(acceptsMedia: Bool) {
            guard let screen else { return }
            // Sized now, so the card's content is laid out at its final size while the menu is up.
            model.attachCard.measure(screen: screen.view.window?.bounds ?? screen.view.bounds)
            let mode = overlay.begin(
                screen: screen,
                acceptsMedia: acceptsMedia,
                composer: composer,
                actions: { [weak self] in self?.attachActions ?? AttachActions() }
            )
            switch mode {
            case .keyboardWindow, .inputView:
                break
            case .dismissKeyboard:
                screen.dismissKeyboard()
            }
        }

        /// Puts the camera or photo card up from the panel, over the keyboard if the panel is.
        func openCard(_ content: AttachCard.Content) {
            if overlay.mode == nil {
                screen?.dismissKeyboard()
            }
            let bounds = screen.map { $0.view.window?.bounds ?? $0.view.bounds } ?? .zero
            model.attachCard.open(content, screen: bounds)
            attachLogger.info("Attach card opened", metadata: [
                "content": "\(content)",
                "host": "\(model.attachHost)",
                "mode": "\(overlay.mode?.rawValue ?? "none")",
                "frame": "\(model.attachCard.frame)",
                "screenIsZero": "\(bounds == .zero)",
                "screenFound": "\(screen != nil)",
            ])
        }

        /// Takes the card down into the chip `stage` returns, and puts focus back in the field so the
        /// photo can be captioned. The chip waits hidden while the bar lays it out, and the surface
        /// shrinks onto its frame once it has.
        func closeCard(handingOffTo stage: () -> ComposerChip.ID?) {
            let card = model.attachCard
            guard let chipID = stage() else {
                card.animate { card.close() }
                screen?.focusComposer()
                return
            }
            let chip = composer.chips.first { $0.id == chipID }
            card.beginLanding(on: chipID, image: chip.map { $0.preview ?? $0.image })
            screen?.focusComposer()
            // A chip the bar never lays out leaves nothing to land on, so the card goes anyway.
            DispatchQueue.main.asyncAfter(deadline: .now() + ChatMotion.attachCard.duration) {
                guard card.isOpen, card.landingChipID == chipID else { return }
                card.animate({ card.close() }, then: { card.endLanding() })
            }
        }

        var lastMessageID: String?
        /// The latest ``ChatScreenRepresentable/mintMediaURL``, read by the resolver.
        var mintMediaURL: (BlobID) async throws -> BlobDownloadLink? = { _ in nil }
        /// The one resolver the transcript and the composer's reply strip share, so a photo is minted
        /// once however many places draw it. Reads ``mintMediaURL`` at fetch time, so a chat created
        /// after this screen opened mints against its real id.
        /// The latest ``ChatScreenRepresentable/mediaBlobDecrypt``, read by the resolver.
        var mediaBlobDecrypt: () async -> ChatMediaURLResolver.BlobDecrypt? = { nil }
        lazy var mediaURLResolver = ChatMediaURLResolver(
            fetch: { [weak self] blobID in
                guard let self else { return nil }
                return try await self.mintMediaURL(blobID)
            },
            decrypt: { [weak self] in
                await self?.mediaBlobDecrypt()
            },
            caches: .shared,
            pushedPhotos: .chatPhotos
        )
    }
}

/// Reports a hosted bar's measured natural height to the UIKit screen, which drives its height
/// constraint. Take the natural height at the proposed width so the composer can grow to its full
/// multiline height — the hosting controller's intrinsic size mis-measures and lets the composer
/// overflow under the keyboard.
private struct MeasuredBarHeight: ViewModifier {
    /// Receives the height with the cards above the composer row. The clip decides what to do with
    /// a height from the two together, so they arrive as one value from the same layout pass: a card
    /// that opens changes both, and two separate reports would read as growth and then an opening
    /// with nothing left to travel.
    let report: (CGFloat, BarAccessories) -> Void

    func body(content: Content) -> some View {
        content
            .fixedSize(horizontal: false, vertical: true)
            .overlayPreferenceValue(BarAccessoriesKey.self) { accessories in
                // `onGeometryChange`, not a `GeometryReader`: under an animated layout change the
                // reader reports the height the animation starts from and then goes quiet, which
                // leaves the clip short of the content it settles at.
                Color.clear.onGeometryChange(
                    for: BarReport.self,
                    of: { BarReport(height: $0.size.height, accessories: accessories) }
                ) { new in
                    report(new.height, new.accessories)
                }
            }
            // Sit on the host's bottom edge rather than in the middle of it. The two heights are
            // never equal mid-change: SwiftUI ramps the content's own height on its spring while the
            // constraint above chases it on another, and centring turns every point of that gap into
            // half a point of vertical travel for the whole bar. Bottom-aligned, the gap goes
            // somewhere nobody looks — the bar grows and shrinks from the top, which is the edge the
            // reply strip arrives at.
            .frame(maxHeight: .infinity, alignment: .bottom)
    }
}

/// One measurement of the bar: its height and the cards that make it up.
private nonisolated struct BarReport: Equatable, Sendable {
    let height: CGFloat
    let accessories: BarAccessories
}

/// The tap-outside dismiss area, present only while the attach panel is open.
private struct AttachPanelBackdrop: View {
    let panel: AttachPanel

    var body: some View {
        if panel.isOpen {
            AttachPanelDismissArea(panel: panel)
        }
    }
}
