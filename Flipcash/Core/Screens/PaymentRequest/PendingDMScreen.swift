//
//  PendingDMScreen.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// A DM with a request's creator that doesn't exist yet (3.3): the DM header, an empty transcript,
/// and a composer holding the Pay Another Way draft with the keyboard up. The first send starts the
/// DM, sends the text in it, and swaps this screen for the DM itself.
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

    /// Creates the screen for `dm`, its composer holding `dm.draft`.
    init(dm: PendingDM) {
        _start = State(initialValue: PendingDMStart(dm: dm))
        _text = State(initialValue: dm.draft)
    }

    var body: some View {
        PendingDMContent(
            text: $text,
            isFocused: $isFocused,
            isComposing: isFocused,
            state: start.state,
            symbol: ratesController.balanceCurrency.compactSymbol,
            send: send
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
                isFocused = true
            }
            .onDisappear { isOnScreen = false }
            // The field is disabled while the DM starts, which drops the keyboard; a failed start
            // brings it back so the payer can edit the draft or tap Retry without tapping the field.
            .onChange(of: start.state) { previous, state in
                if previous == .starting, state == .failed { isFocused = true }
            }
    }

    private var trimmedText: String {
        text.trimmingCharacters(in: .whitespacesAndNewlines)
    }

    private var canSend: Bool {
        !trimmedText.isEmpty && start.state != .starting
    }

    // MARK: - Actions -

    private func send() {
        guard canSend else { return }
        let message = trimmedText
        let starter = SessionDMStarter(session: session, flipClient: container.flipClient)
        Task {
            guard let conversation = await start.start(using: starter) else { return }

            // Seated before the swap so the DM's screen reads it from the store, the way a created
            // group is.
            conversationController.seatCreatedGroup(conversation)
            Task {
                await conversationController.send(
                    message,
                    to: conversation.id,
                    restoringOnFailure: ChatDraft(text: message)
                )
            }
            guard isOnScreen else { return }
            router.replaceTopmostAny(AppRouter.Destination.tipConversationWithKeyboard(conversation.id))
        }
    }
}

/// The pending DM below its header: an empty transcript, the failure row once a start fails, and
/// the composer. The composer is drawn like the DM's own in `ConversationBottomBar`, from its metrics
/// and stacking rule, because that one needs a conversation's bar and composer models that don't
/// exist until the DM starts. `+` and `$` keep their places but stay disabled: photos and Send Cash
/// both need the chat.
private struct PendingDMContent: View {

    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding
    /// Whether the field has focus, read by the parent so the bar's width follows it.
    let isComposing: Bool
    let state: PendingDMStart.State
    /// The round `$`'s symbol, as the DM's composer shows it.
    let symbol: String
    let send: () -> Void

    @Namespace private var glassNamespace
    /// Whether the text spans the field with the controls in a row under it.
    @State private var isStacked = false
    /// The field row's width, which stacking does not change.
    @State private var rowWidth: CGFloat = 0
    /// The draft's width laid out on one line.
    @State private var draftLineWidth: CGFloat = 0
    /// Whether `$` shows: while the draft is empty. Set in its own transaction after the text update.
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
                ComposerCashButton(symbol: symbol, action: {})
                    .disabled(true)
                    .opacity(Self.unavailableOpacity)
                    .transition(ConversationBottomBar.cashGlyphTravel.combined(with: .opacity))
            }
        }
        .onAppear { cashIsShown = text.isEmpty }
        .onChange(of: text.isEmpty) { _, isEmpty in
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

    /// The text with `+` and send in the field's row, or under the text once it wraps.
    private var field: some View {
        let shape = RoundedRectangle(cornerRadius: BarMetrics.fieldCornerRadius, style: .continuous)
        return ZStack(alignment: .bottomLeading) {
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
                .padding(.top, isStacked ? ConversationComposer.stackedTopInset - BarMetrics.fieldPadding : 0)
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
        .padding(BarMetrics.fieldPadding)
        .background {
            Color.clear
                .composerGlass(in: shape, id: "field", namespace: glassNamespace)
        }
        .composerRim(in: shape)
    }

    /// `+` where the DM's composer has it, disabled: a photo is sealed for a chat that doesn't exist yet.
    private var attachButton: some View {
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

    /// `+` and `$` while the DM doesn't exist yet.
    private static let unavailableOpacity: Double = 0.5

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

    private var canSend: Bool {
        !trimmedText.isEmpty && !isStarting
    }

    /// Send is up while there is something to send and while the start it began is running.
    private var showsSend: Bool {
        canSend || isStarting
    }
}

// MARK: - Previews -

private struct PendingDMPreview: View {

    let state: PendingDMStart.State

    @State private var text = "Hey, can I send you the $10.00 another way?"
    @FocusState private var isFocused: Bool

    var body: some View {
        NavigationStack {
            PendingDMContent(text: $text, isFocused: $isFocused, isComposing: isFocused, state: state, symbol: "$", send: {})
                .navigationTitle("Ted")
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}

#Preview("Draft") { PendingDMPreview(state: .idle) }
#Preview("Starting") { PendingDMPreview(state: .starting) }
#Preview("Not delivered") { PendingDMPreview(state: .failed) }
#Preview("Not delivered, AX3") { PendingDMPreview(state: .failed).dynamicTypeSize(.accessibility3) }
