//
//  PendingDMScreen.swift
//  Flipcash
//

import SwiftUI
import PhotosUI
import FlipcashUI
import FlipcashCore

private let logger = Logger(label: "flipcash.pending-dm")

/// A DM that doesn't exist yet (3.3): the DM header, an empty transcript, and a composer holding
/// the draft with the keyboard up. Nothing starts the DM until the first content goes: a text send,
/// a send of staged photos, or the final confirmation of a Send Cash. Each one swaps this screen
/// for the DM itself. Photos stay on the device until that send.
struct PendingDMScreen: View {

    @Environment(Session.self) private var session
    @Environment(Container.self) private var container
    @Environment(SessionContainer.self) private var sessionContainer
    @Environment(ConversationController.self) private var conversationController
    @Environment(AppRouter.self) private var router
    @Environment(RatesController.self) private var ratesController

    @State private var start: PendingDMStart
    @State private var text: String
    @State private var navBarWidth: CGFloat = UIApplication.shared.firstWindowScene?.coordinateSpace.bounds.width ?? 0
    @FocusState private var isFocused: Bool
    /// False once the payer has left, so a late StartChat doesn't replace the screen now on top.
    @State private var isOnScreen = false
    /// How many sheets were up when this screen appeared; a swap waits until no more are.
    @State private var hostSheetDepth: Int?
    /// Set once this screen has been swapped for the DM, so the swap runs once.
    @State private var didSwap = false
    /// Photos staged for the first send, held here without uploading: nothing leaves the device
    /// until the DM exists and its photo policy is known.
    @State private var chips: [ComposerChip] = []
    @State private var pickedItems: [PhotosPickerItem] = []
    /// Picked photos still loading, iCloud downloads included; Send and Send Cash wait for them so
    /// a send can't go out without photos picked for it.
    @State private var loadingPhotos = 0
    @State private var showsLibrary = false
    @State private var showsCamera = false
    @State private var warmUp = AttachWarmUp()

    /// Creates the screen for `dm`, its composer holding `dm.draft`. `attempt` is the session's
    /// attempt for the recipient, so opening the entry again keeps a payment that already went.
    init(dm: PendingDM, attempt: PendingDMAttempt) {
        _start = State(initialValue: PendingDMStart(dm: dm, attempt: attempt))
        _text = State(initialValue: dm.draft)
    }

    var body: some View {
        PendingDMContent(
            text: $text,
            isFocused: $isFocused,
            isComposing: isFocused,
            state: start.state,
            symbol: ratesController.balanceCurrency.compactSymbol,
            chips: chips,
            takesFirstContent: takesFirstContent,
            attachItems: takesFirstContent
                ? AttachMenuItem.items(showsCash: chips.isEmpty && loadingPhotos == 0, acceptsMedia: true, attachedCount: chips.count)
                : [],
            isLoadingPhotos: loadingPhotos > 0,
            send: send,
            sendCash: sendCash,
            attach: attach,
            removeChip: removeChip
        )
            .navigationBarTitleDisplayMode(.inline)
            .toolbar {
                ToolbarItem(placement: .principal) {
                    ConversationTitleLabel(
                        title: start.dm.recipientName,
                        subtitle: nil,
                        contact: nil,
                        conversationID: nil,
                        imageData: sessionContainer.profileAvatars.data(for: start.dm.recipient),
                        blurhash: nil,
                        width: max(navBarWidth - ConversationScreen.titleLeadingInset - ConversationScreen.titleTrailingInset, 0)
                    )
                }
            }
            .background {
                GeometryReader { proxy in
                    Color.clear
                        .onAppear { navBarWidth = proxy.size.width }
                        .onChange(of: proxy.size.width) { _, width in navBarWidth = width }
                }
            }
            .onAppear {
                isOnScreen = true
                if hostSheetDepth == nil { hostSheetDepth = router.presentedSheets.count }
                isFocused = true
                showStartedDMIfReady()
            }
            .onDisappear { isOnScreen = false }
            // A payment confirmed in the send amount sheet started the DM; the swap waits for the
            // sheet to close so it lands on this screen's stack, not the sheet's.
            .onChange(of: cashStartedDMID) { showStartedDMIfReady() }
            .onChange(of: router.presentedSheets.count) { showStartedDMIfReady() }
            // The field is disabled while the DM starts, which drops the keyboard; a failed start
            // brings it back so the payer can edit the draft or tap Retry without tapping the field.
            .onChange(of: start.state) { previous, state in
                if previous == .starting, state == .failed { isFocused = true }
            }
            // The regular picker, its selection capped at the composer's room for photos.
            .photosPicker(
                isPresented: $showsLibrary,
                selection: $pickedItems,
                maxSelectionCount: AttachMenuItem.photosSelectionLimit(attachedCount: chips.count),
                selectionBehavior: ChatPhotosCard.selectionBehavior,
                matching: .images,
                photoLibrary: .shared()
            )
            .onChange(of: pickedItems) { _, items in
                guard !items.isEmpty else { return }
                pickedItems = []
                loadingPhotos += items.count
                Task { await stagePicked(items) }
            }
            .fullScreenCover(isPresented: $showsCamera) {
                ChatCameraSheet(
                    camera: warmUp.camera,
                    onCapture: { capture in
                        stage(ComposerChip(image: capture.image, preview: capture.preview))
                        showsCamera = false
                    },
                    onCancel: { showsCamera = false }
                )
            }
            // The camera runs only while its sheet is up.
            .onChange(of: showsCamera) { _, shows in warmUp.update(wanted: shows) }
    }

    private var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSend: Bool {
        start.canSend(hasContent: !trimmedText.isEmpty || !chips.isEmpty, loadingPhotos: loadingPhotos)
    }

    // MARK: - Actions -

    private func send() {
        guard canSend else { return }
        guard chips.isEmpty else {
            sendPhotos()
            return
        }
        let message = trimmedText
        let owner = session.userID
        let recipient = start.dm.recipient
        let rosterProof = start.dm.rosterProof
        let opener = makeOpener()
        Task {
            guard let conversation = await opener.startForText(start, owner: owner) else { return }

            // Seated before the swap so the DM's screen reads it from the store, the way a created
            // group is.
            conversationController.seatCreatedGroup(conversation)
            Task {
                // Checked again where the text goes, with no await in between.
                guard opener.textMayGo(into: conversation.id, recipient: recipient, rosterProof: rosterProof, owner: owner) else {
                    logger.info("Pending DM text stopped: the DM is no longer ready", metadata: [
                        "chatID": "\(conversation.id)",
                    ])
                    // Kept as the DM's draft, so the words aren't lost with this screen.
                    if sessionContainer.chatDrafts.draft(for: conversation.id) == nil {
                        sessionContainer.chatDrafts.save(ChatDraft(text: message), for: conversation.id)
                    }
                    return
                }
                // The same check runs again inside the send after its seal wait, and on every retry.
                // The controller keeps it on a failed row, so it holds nothing strongly.
                await conversationController.send(
                    message,
                    to: conversation.id,
                    restoringOnFailure: ChatDraft(text: message),
                    mayGo: opener.textSendGate(
                        into: conversation.id, recipient: recipient, rosterProof: rosterProof, owner: owner
                    )
                )
            }
            showStartedDM(conversation.id)
        }
    }

    /// Opens the regular send amount sheet for the recipient, behind the same balance gate as the
    /// DM's `$`. The sheet starts the DM only on its final confirmation, with this screen's key.
    /// Offered once per payment: after one has gone out, sure or not, the DM shows it instead.
    private func sendCash() {
        guard let target = start.cashTarget(owner: session.userID, loadingPhotos: loadingPhotos) else { return }
        let rate = ratesController.rateForBalanceCurrency()
        if let dialog = giveCashGate(session: session, rate: rate).blockingDialog(router: router, addMoneySource: .chat, context: .sendTips) {
            session.dialogItem = dialog
            return
        }
        router.presentSendAmount(target)
    }

    /// The DM a Send Cash payment went into, once it is in the store and visible; nil until a
    /// payment went out, so a cancelled sheet or another arrival leaves this screen as it is. Read by
    /// its derived ID, so a started DM whose member list hasn't loaded still counts.
    private var cashStartedDMID: ConversationID? {
        guard start.attempt.cashOutcome != nil else { return nil }
        let id = ConversationID.tipDm(between: session.userID, and: start.dm.recipient)
        guard let dm = conversationController.conversation(withID: id), !dm.isHidden else { return nil }
        return id
    }

    private func showStartedDMIfReady() {
        guard let id = cashStartedDMID,
              !didSwap, isOnScreen, router.presentedSheets.count == hostSheetDepth else { return }
        carryDraft(into: id)
        showStartedDM(id)
    }

    /// Swaps this screen for the DM, once, while it is on top of its own stack with no sheet over it.
    private func showStartedDM(_ id: ConversationID) {
        guard !didSwap, isOnScreen, router.presentedSheets.count == hostSheetDepth else { return }
        didSwap = true
        router.replaceTopmostAny(AppRouter.Destination.tipConversationWithKeyboard(id))
    }

    /// Hands words still in the field, left there by a cash send, to the DM's composer, unless the
    /// DM already holds a draft of its own.
    private func carryDraft(into id: ConversationID) {
        guard !trimmedText.isEmpty, sessionContainer.chatDrafts.draft(for: id) == nil else { return }
        sessionContainer.chatDrafts.save(ChatDraft(text: text), for: id)
    }

    private func makeOpener() -> PendingDMOpener {
        PendingDMOpener(
            session: session,
            conversationController: conversationController,
            blocklist: sessionContainer.blocklistController,
            rosters: sessionContainer.groupRosters,
            starter: SessionDMStarter(session: session, flipClient: container.flipClient)
        )
    }

    // MARK: - Photos -

    /// Whether cash or photos may be the first content: only from a member's tray. Pay Another Way
    /// keeps its text draft as the only first send.
    private var takesFirstContent: Bool {
        start.takesFirstContent
    }

    /// Opens what the attach menu's `item` leads to: Send Cash, the photo picker or the camera.
    private func attach(_ item: AttachMenuItem) {
        guard takesFirstContent, start.state != .starting, loadingPhotos == 0 else { return }
        switch item {
        case .cash:     sendCash()
        case .photos:   showsLibrary = true
        case .camera:   showsCamera = true
        }
    }

    private func removeChip(_ id: ComposerChip.ID) {
        guard start.state != .starting else { return }
        chips.removeAll { $0.id == id }
    }

    /// Stages `chip` while the composer has room and no send is running.
    private func stage(_ chip: ComposerChip) {
        guard takesFirstContent, start.state != .starting, chips.count < ComposerModel.maxAttachments else { return }
        chips.append(chip)
    }

    /// Loads the picked photos in pick order and stages each one that loads, counting each off
    /// `loadingPhotos` once it settles, loaded or not.
    private func stagePicked(_ items: [PhotosPickerItem]) async {
        for item in items {
            let image = await ChatPhotoStaging.loadImage(item)
            loadingPhotos -= 1
            guard let image else { continue }
            stage(ComposerChip(image: image))
        }
    }

    /// Sends the staged photos, with the field's text as their caption, as the DM's first content:
    /// opens the DM through the same checks as Send Cash, then posts them the way the DM's own
    /// composer does. A failure keeps the photos and text here for Retry.
    private func sendPhotos() {
        let staged = chips
        let caption = trimmedText.isEmpty ? nil : trimmedText
        let owner = session.userID
        let recipient = start.dm.recipient
        let rosterProof = start.dm.rosterProof
        let idempotencyKey = start.idempotencyKey
        let attempt = start.attempt
        let opener = makeOpener()
        Task {
            let posted = await start.run {
                guard let opened = await opener.open(
                    recipient: recipient,
                    rosterProof: rosterProof,
                    owner: owner,
                    idempotencyKey: idempotencyKey,
                    attempt: attempt
                ) else { return nil }
                return await post(staged, caption: caption, into: opened, opener: opener, recipient: recipient, owner: owner) ? opened.id : nil
            }
            guard let posted else { return }
            chips = []
            text = ""
            showStartedDM(posted)
        }
    }

    /// Posts `photos` into the DM once its seal is confirmed: the DM is ready, its record names
    /// exactly the payer and the recipient, its policy encrypts, and the seal builds. Uploads start
    /// only then, through an uploader that requires the same seal for every upload and retry, so a
    /// photo never goes up in plaintext, and runs the DM's checks again before every store attempt.
    private func post(
        _ photos: [ComposerChip],
        caption: String?,
        into dm: PendingDMOpener.Opened,
        opener: PendingDMOpener,
        recipient: UserID,
        owner: UserID
    ) async -> Bool {
        let chatID = dm.id
        do {
            _ = try await opener.requiredPhotoSeal(for: dm, recipient: recipient, owner: owner)
        } catch let error as PendingDMOpener.PhotoSealUnavailable {
            logger.info("Pending DM photos stopped: the DM's photo seal isn't confirmed", metadata: [
                "chatID": "\(chatID)",
                "reason": "\(error)",
            ])
            return false
        } catch {
            logger.warning("Pending DM photos stopped: the DM's photo seal failed", metadata: [
                "chatID": "\(chatID)",
                "error": "\(error)",
            ])
            ErrorReporting.captureError(error, reason: "Failed to read a started DM's photo seal")
            return false
        }
        let uploader = opener.photoUploader(
            blob: SessionChatMediaBlobStore(session: session, flipClient: container.flipClient),
            for: dm, recipient: recipient, owner: owner
        )
        for photo in photos {
            photo.startUpload(using: uploader)
        }
        // A photo that fails stays in the DM's transcript, and a retry there reuses this uploader.
        // Each photo is checked again where it posts, and one restored after the app was killed
        // keeps who it goes to, so it never uploads plain or posts once the DM stops passing.
        let sealed = ConversationController.SealedDMSend(recipient: recipient, startedWith: dm.startedWith)
        Task {
            _ = await conversationController.sendMedia(photos, caption: caption, to: chatID, sealedFor: sealed)
        }
        return true
    }
}

extension PendingDMStart {
    /// Whether this entry accepts cash or photos as its first content.
    fileprivate var takesFirstContent: Bool {
        switch dm.source {
        case .memberTray:       true
        case .paymentRequest:   false
        }
    }

    /// Whether the composer may dispatch while the picker settles.
    func canSend(hasContent: Bool, loadingPhotos: Int) -> Bool {
        hasContent && state != .starting && loadingPhotos == 0
    }

    /// The sheet's recipient and shared attempt, or nil when another swipe isn't available: while a
    /// payment from any entry for the recipient runs, or after one may have moved money.
    func cashTarget(owner: UserID, loadingPhotos: Int) -> SendTarget? {
        guard takesFirstContent, state != .starting, loadingPhotos == 0, !attempt.holdsCash else { return nil }
        return .tip(TipRecipient(
            userID: dm.recipient,
            displayName: dm.recipientName,
            origin: .chat,
            pendingStart: PendingDMPaymentStart(
                rosterProof: dm.rosterProof, idempotencyKey: idempotencyKey, ownerUserID: owner, attempt: attempt
            )
        ))
    }
}

/// The pending DM below its header: an empty transcript, the failure row once a start fails, and
/// the composer. The composer is drawn like the DM's own in `ConversationBottomBar`, from its metrics
/// and stacking rule, because that one needs a conversation's bar and composer models that don't
/// exist until the DM starts.
private struct PendingDMContent: View {

    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding
    /// Whether the field has focus, read by the parent so the bar's width follows it.
    let isComposing: Bool
    let state: PendingDMStart.State
    /// The round `$`'s symbol, as the DM's composer shows it.
    let symbol: String
    /// Photos staged for the first send.
    let chips: [ComposerChip]
    /// Whether `+` and `$` work. When not, they keep their places, disabled.
    let takesFirstContent: Bool
    /// The rows `+` offers.
    let attachItems: [AttachMenuItem]
    /// Whether picked photos are still loading, which holds Send, `$` and `+` until they settle.
    let isLoadingPhotos: Bool
    let send: () -> Void
    let sendCash: () -> Void
    let attach: (AttachMenuItem) -> Void
    let removeChip: (ComposerChip.ID) -> Void

    @Namespace private var glassNamespace
    /// Whether the text spans the field with the controls in a row under it.
    @State private var isStacked = false
    /// The field row's width, which stacking does not change.
    @State private var rowWidth: CGFloat = 0
    /// The draft's width laid out on one line.
    @State private var draftLineWidth: CGFloat = 0
    /// Whether `$` shows: while the draft is empty and no photos are staged, as in the DM's composer.
    /// Set in its own transaction after the text update.
    @State private var cashIsShown = false
    /// Whether send is up; follows `showsSend` in its own transaction so the pop animates.
    @State private var sendIsShown = false

    var body: some View {
        Background(color: .backgroundMain) {
            VStack(spacing: 0) {
                Spacer(minLength: 0)
                if state == .failed {
                    failure
                        .transition(.opacity)
                }
                composer
            }
            .animation(.smooth(duration: 0.3), value: state)
        }
    }

    // MARK: - Parts -

    private var composer: some View {
        HStack(alignment: .bottom, spacing: ConversationBottomBar.leadingSpacing) {
            field
            if cashIsShown {
                ComposerCashButton(symbol: symbol, action: sendCash)
                    .disabled(isStarting || isLoadingPhotos || !takesFirstContent)
                    .opacity(takesFirstContent ? 1 : Self.unavailableOpacity)
                    .transition(ConversationBottomBar.cashGlyphTravel.combined(with: .opacity))
            }
        }
        .onAppear { cashIsShown = cashFitsComposer }
        .onChange(of: cashFitsComposer) { _, isEmpty in
            withAnimation(isEmpty ? ConversationBottomBar.cashSpring.delay(ConversationBottomBar.cashBudDelay) : ConversationBottomBar.cashSpring) {
                cashIsShown = isEmpty
            }
        }
        .padding(.horizontal, BarMetrics.controlInset(isCompact: !isComposing))
        .animation(ConversationBottomBar.widthSpring, value: isComposing)
        .padding(.vertical, BarMetrics.contentPadding)
        // The DM's bar rests this far into the home indicator's area while the keyboard is down.
        .padding(.bottom, isComposing ? 0 : -BarMetrics.compactDrop)
    }

    /// The staged photos above the text, with `+` and send in the text's row, or under the text once
    /// it wraps.
    private var field: some View {
        let shape = RoundedRectangle(cornerRadius: BarMetrics.fieldCornerRadius, style: .continuous)
        let row = ZStack(alignment: .bottomLeading) {
            TextField("Message", text: $text, axis: .vertical)
                .font(ConversationComposer.draftFont)
                .foregroundStyle(Color.textMain)
                .tint(Color.textMain)
                .lineLimit(1...7)
                .focused(isFocused)
                .disabled(isStarting)
                .transaction { $0.animation = nil }
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(minHeight: BarMetrics.fieldMinHeight)
                .accessibilityIdentifier("pending-dm-message-field")
                .background(alignment: .leading) {
                    // The draft's width on one line, to tell when the inline field would wrap.
                    Text(text.isEmpty ? " " : text)
                        .font(ConversationComposer.draftFont)
                        .lineLimit(1)
                        .fixedSize()
                        .hidden()
                        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
                            draftLineWidth = width
                            updateStacking()
                        }
                }
                .padding(.leading, isStacked ? ConversationComposer.stackedHorizontalInset - BarMetrics.fieldPadding : Self.inlinePadding)
                .padding(.trailing, isStacked ? ConversationComposer.stackedHorizontalInset - BarMetrics.fieldPadding : Self.inlinePadding)
                // Chips above stand in for the top inset.
                .padding(.top, isStacked && chips.isEmpty ? ConversationComposer.stackedTopInset - BarMetrics.fieldPadding : 0)
                .padding(.bottom, isStacked ? BarMetrics.accessorySize + BarMetrics.fieldVerticalPadding : 0)

            HStack(alignment: .bottom, spacing: 0) {
                attachButton
                Spacer(minLength: 0)
                sendButton
            }
        }
        .onGeometryChange(for: CGFloat.self, of: { $0.size.width }) { width in
            rowWidth = width
            updateStacking()
        }
        .onChange(of: text) { updateStacking() }

        // As in the DM's composer, the photos ride inside the field so it reads as one message.
        return VStack(alignment: .leading, spacing: BarMetrics.fieldVerticalPadding) {
            if !chips.isEmpty {
                ComposerChipStrip(
                    chips: chips,
                    onRemove: removeChip,
                    // Nothing uploads before the send, so no chip fails here.
                    onRetry: { _ in },
                    edgeInset: ConversationComposer.leadingInset
                )
                .padding(.leading, -BarMetrics.fieldPadding)
                .padding(.trailing, -BarMetrics.fieldPadding)
                .padding(.top, BarMetrics.fieldVerticalPadding / 2)
                .allowsHitTesting(!isStarting)
            }
            row
        }
        .padding(BarMetrics.fieldPadding)
        .background {
            Color.clear
                .composerGlass(in: shape, id: "field", namespace: glassNamespace)
        }
        .composerRim(in: shape)
    }

    /// `+` where the DM's composer has it, opening the same rows as a plain menu: Cash while no
    /// photos are staged, then Photos and Camera while there is room for another photo. Disabled
    /// where the pending DM takes no first content.
    @ViewBuilder
    private var attachButton: some View {
        if takesFirstContent {
            attachMenu
        } else {
            Image.icon(.plusLarge)
                .iconSize(22)
                .foregroundStyle(Color.textMain)
                .frame(width: BarMetrics.accessorySize, height: BarMetrics.accessorySize)
                .background(AttachSurfaceLayout.plusFill, in: Circle())
                .opacity(Self.unavailableOpacity)
                .accessibilityElement(children: .ignore)
                .accessibilityLabel("Attach")
                .accessibilityAddTraits(.isButton)
                .accessibilityRemoveTraits(.isImage)
                .accessibilityValue("Unavailable")
                .accessibilityIdentifier("pending-dm-attach-button")
        }
    }

    private var attachMenu: some View {
        Menu {
            ForEach(attachItems, id: \.self) { item in
                Button {
                    attach(item)
                } label: {
                    Label {
                        Text(item.title)
                    } icon: {
                        Image.icon(item.icon)
                    }
                }
            }
        } label: {
            Image.icon(.plusLarge)
                .iconSize(22)
                .foregroundStyle(Color.textMain)
                .frame(width: BarMetrics.accessorySize, height: BarMetrics.accessorySize)
                .background(AttachSurfaceLayout.plusFill, in: Circle())
                // 44pt to hit, around the 34pt circle.
                .contentShape(Circle().inset(by: -5))
        }
        .disabled(isStarting || isLoadingPhotos || attachItems.isEmpty)
        .accessibilityLabel("Attach")
        .accessibilityIdentifier("pending-dm-attach-button")
    }

    /// `+` and `$` where the pending DM takes no first content.
    private static let unavailableOpacity: Double = 0.5

    private var sendButton: some View {
        ZStack {
            if sendIsShown {
                Button(action: send) {
                    Group {
                        if isStarting {
                            ProgressView()
                                .tint(Color.textAction)
                        } else {
                            Image.icon(.arrowUp)
                                .iconSize(20)
                                .foregroundStyle(Color.textAction)
                        }
                    }
                    .frame(width: BarMetrics.accessorySize, height: BarMetrics.accessorySize)
                    .background(Color.action, in: Circle())
                    // 44pt to hit, around the 34pt circle.
                    .contentShape(Circle().inset(by: -5))
                }
                .buttonStyle(.plain)
                .disabled(!canSend)
                .accessibilityLabel("Send")
                .accessibilityIdentifier("pending-dm-send-button")
                .transition(.scale(scale: 0.6).combined(with: .opacity))
            }
        }
        // The slot stays, so the text does not reflow as the button comes and goes.
        .frame(width: BarMetrics.accessorySize, height: BarMetrics.accessorySize)
        .onAppear { sendIsShown = showsSend }
        .onChange(of: showsSend) { _, shows in
            let spring = ConversationComposer.sendButtonSpring
            withAnimation(shows ? spring.delay(ConversationComposer.cashJoinDelay) : spring) {
                sendIsShown = shows
            }
        }
    }

    private var failure: some View {
        NotDeliveredRow(retry: send)
            .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, BarMetrics.edgeInset)
        .accessibilityIdentifier("pending-dm-retry")
    }

    // MARK: - State -

    /// How far the text stands in from `+` and from send while it sits between them.
    private static let inlinePadding: CGFloat = BarMetrics.accessorySize + ConversationComposer.controlSpacing

    private func updateStacking() {
        let stacked = ConversationComposer.stacks(
            draft: text,
            wasStacked: isStacked,
            draftLineWidth: draftLineWidth,
            inlineWidth: rowWidth > 0 ? rowWidth - Self.inlinePadding * 2 : 0
        )
        guard stacked != isStacked else { return }
        var snap = Transaction()
        snap.disablesAnimations = true
        withTransaction(snap) { isStacked = stacked }
    }

    private var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var isStarting: Bool {
        state == .starting
    }

    private var hasContent: Bool {
        !trimmedText.isEmpty || !chips.isEmpty
    }

    private var canSend: Bool {
        hasContent && !isStarting && !isLoadingPhotos
    }

    private var cashFitsComposer: Bool {
        text.isEmpty && chips.isEmpty
    }

    /// Send is up while there is something to send and while the start it began is running.
    private var showsSend: Bool {
        hasContent || isStarting
    }
}

// MARK: - Previews -

private struct PendingDMPreview: View {

    let state: PendingDMStart.State

    @State private var text = "Hey, can I send you the $10.00 another way?"
    @FocusState private var isFocused: Bool

    var body: some View {
        NavigationStack {
            PendingDMContent(
                text: $text,
                isFocused: $isFocused,
                isComposing: isFocused,
                state: state,
                symbol: "$",
                chips: [],
                takesFirstContent: true,
                attachItems: AttachMenuItem.items(showsCash: true, acceptsMedia: true, attachedCount: 0),
                isLoadingPhotos: false,
                send: {},
                sendCash: {},
                attach: { _ in },
                removeChip: { _ in }
            )
                .navigationTitle("Ted")
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}

#Preview("Draft") { PendingDMPreview(state: .idle) }
#Preview("Starting") { PendingDMPreview(state: .starting) }
#Preview("Not delivered") { PendingDMPreview(state: .failed) }
#Preview("Not delivered, AX3") { PendingDMPreview(state: .failed).dynamicTypeSize(.accessibility3) }
