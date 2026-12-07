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
        PendingDMContent(text: $text, isFocused: $isFocused, state: start.state, send: send)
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
/// the composer. A copy of the composer in `ConversationBottomBar`, which needs a conversation's
/// bar and composer models that don't exist until the DM starts.
private struct PendingDMContent: View {

    @Binding var text: String
    var isFocused: FocusState<Bool>.Binding
    let state: PendingDMStart.State
    let send: () -> Void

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
        HStack(alignment: .bottom, spacing: BarMetrics.controlSpacing) {
            TextField("Message", text: $text, axis: .vertical)
                .font(ConversationComposer.draftFont)
                .foregroundStyle(Color.textMain)
                .tint(Color.textMain)
                .lineLimit(1...7)
                .focused(isFocused)
                .disabled(isStarting)
                .frame(maxWidth: .infinity, alignment: .leading)
                .frame(minHeight: BarMetrics.fieldMinHeight)
                .padding(.vertical, BarMetrics.fieldVerticalPadding)
                .padding(.leading, BarMetrics.fieldPadding * 2)
                .padding(.trailing, BarMetrics.fieldPadding)
                .background(
                    Color.backgroundRow,
                    in: RoundedRectangle(cornerRadius: BarMetrics.fieldCornerRadius, style: .continuous)
                )
                .accessibilityIdentifier("pending-dm-message-field")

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
            .padding(.bottom, BarMetrics.fieldVerticalPadding)
            .disabled(!canSend)
            .opacity(canSend || isStarting ? 1 : 0.5)
            .accessibilityLabel("Send")
            .accessibilityIdentifier("pending-dm-send-button")
        }
        .padding(.horizontal, BarMetrics.edgeInset)
        .padding(.vertical, BarMetrics.contentPadding)
    }

    private var failure: some View {
        NotDeliveredRow(retry: send)
            .frame(maxWidth: .infinity, alignment: .trailing)
        .padding(.horizontal, BarMetrics.edgeInset)
        .accessibilityIdentifier("pending-dm-retry")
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
}

// MARK: - Previews -

private struct PendingDMPreview: View {

    let state: PendingDMStart.State

    @State private var text = "Hey, can I send you the $10.00 another way?"
    @FocusState private var isFocused: Bool

    var body: some View {
        NavigationStack {
            PendingDMContent(text: $text, isFocused: $isFocused, state: state, send: {})
                .navigationTitle("Ted")
                .navigationBarTitleDisplayMode(.inline)
        }
    }
}

#Preview("Draft") { PendingDMPreview(state: .idle) }
#Preview("Starting") { PendingDMPreview(state: .starting) }
#Preview("Not delivered") { PendingDMPreview(state: .failed) }
#Preview("Not delivered, AX3") { PendingDMPreview(state: .failed).dynamicTypeSize(.accessibility3) }
