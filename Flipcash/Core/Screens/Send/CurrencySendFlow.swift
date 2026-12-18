//
//  CurrencySendFlow.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// Thrown to reset the SwipeControl knob without its success checkmark when a send doesn't complete.
private struct CurrencySendDismissed: Error {}

/// What the confirm sheet's dismissal means: a send that succeeded leaves Select Recipient for
/// Currency Info once the sheet is gone, and a sheet closed any other way just returns to the list.
nonisolated struct CurrencySendHandoff {
    private(set) var sent = false

    mutating func sendSucceeded() { sent = true }

    /// Whether to leave the flow now that the sheet has finished dismissing. Reads once.
    mutating func sheetDidDismiss() -> Bool {
        defer { sent = false }
        return sent
    }
}

/// Send one currency from its Currency Info page: the amount, then who gets it, then the swipe in a
/// sheet over that list. "Or Give As Cash" skips the person and shows the bill over the list. The
/// amount and the recipient list are pushed onto Currency Info's stack; only the swipe is a sheet.
struct CurrencySendAmountDestination: View {

    @Environment(SessionContainer.self) private var sessionContainer

    let mint: PublicKey

    var body: some View {
        CurrencySendAmountHost(sessionContainer: sessionContainer, mint: mint)
    }
}

private struct CurrencySendAmountHost: View {

    @Environment(AppRouter.self) private var router

    @State private var viewModel: CurrencySendViewModel

    private let mint: PublicKey

    init(sessionContainer: SessionContainer, mint: PublicKey) {
        self.mint = mint
        _viewModel = State(initialValue: CurrencySendViewModel(sessionContainer: sessionContainer, mint: mint))
    }

    var body: some View {
        CurrencySendAmountScreen(viewModel: viewModel) {
            router.push(.currencySendRecipient(mint, amount: viewModel.enteredAmount))
        }
    }
}

/// Select Recipient, pushed over the amount. It carries the typed amount in its route and rebuilds
/// the view model from it, so the two screens share nothing but the route.
struct CurrencySendRecipientDestination: View {

    @Environment(SessionContainer.self) private var sessionContainer
    @Environment(Container.self) private var container

    let mint: PublicKey
    let amount: String

    var body: some View {
        CurrencySendRecipientHost(sessionContainer: sessionContainer, container: container, mint: mint, amount: amount)
    }
}

private struct CurrencySendRecipientHost: View {

    @State private var viewModel: CurrencySendViewModel

    private let container: Container
    private let sessionContainer: SessionContainer

    init(sessionContainer: SessionContainer, container: Container, mint: PublicKey, amount: String) {
        self.container = container
        self.sessionContainer = sessionContainer
        let model = CurrencySendViewModel(sessionContainer: sessionContainer, mint: mint)
        model.enteredAmount = amount
        _viewModel = State(initialValue: model)
    }

    var body: some View {
        CurrencySelectRecipientScreen(viewModel: viewModel, container: container, sessionContainer: sessionContainer)
    }
}

// MARK: - Amount -

private struct CurrencySendAmountScreen: View {

    @Bindable var viewModel: CurrencySendViewModel
    let next: () -> Void

    var body: some View {
        Background(color: .backgroundMain) {
            EnterAmountView(
                mode: .currency,
                enteredAmount: $viewModel.enteredAmount,
                subtitle: .balanceWithLimit(viewModel.available),
                actionState: .constant(.normal),
                actionEnabled: { _ in viewModel.canContinue },
                action: next,
                actionTitle: "Next",
                header: AnyView(EnterAmountHeader(
                    enteredAmount: $viewModel.enteredAmount,
                    hint: .available(viewModel.available)
                ))
            )
            .foregroundStyle(.textMain)
            .padding(20)
        }
        .ignoresSafeArea(.keyboard)
        .navigationTitle("")
        .toolbar {
            // The currency is the page the user came from, so the label stands alone: no chevron,
            // and nothing to tap.
            ToolbarItem(placement: .principal) {
                CurrencyLabel(
                    imageURL: viewModel.selectedBalance?.stored.imageURL,
                    name: viewModel.selectedBalance?.stored.name ?? "",
                    amount: nil
                )
                .accessibilityIdentifier("currency-send-currency")
            }
        }
    }
}

// MARK: - Select Recipient -

private struct CurrencySelectRecipientScreen: View {

    @Environment(ConversationController.self) private var conversationController
    @Environment(AppRouter.self) private var router

    let viewModel: CurrencySendViewModel
    let container: Container
    let sessionContainer: SessionContainer

    @State private var query = ""
    @FocusState private var isSearchFocused: Bool
    @State private var confirming: ConfirmTarget?
    @State private var handoff = CurrencySendHandoff()
    /// Add More Cash tapped while the confirm sheet was up; routed once the sheet has dismissed.
    @State private var pendingDeposit: PublicKey?
    /// The last confirmed send's model; kept after the sheet goes so its Add More Cash can still route.
    @State private var lastModel: SendAmountViewModel?

    /// What the confirm sheet is open for: the recipient, and the send view model built for them.
    private struct ConfirmTarget: Identifiable {
        let id: ConversationID
        let model: SendAmountViewModel
        let name: String
        let username: Username?
        let userID: UserID?
        let picture: ProfilePicture?
    }

    private var recipients: [Conversation] {
        CurrencySendRecipients.recipients(
            in: conversationController.chatListConversations,
            query: query,
            selfUserID: conversationController.selfUserID,
            name: conversationController.displayName(for:)
        )
    }

    var body: some View {
        Background(color: .backgroundMain) {
            List {
                ForEach(recipients) { chat in
                    row(chat)
                        .rowPressHighlight()
                        .listRowSeparatorTint(.rowSeparator)
                        // The divider sits under each row; the first row has none above it.
                        .listRowSeparator(.hidden, edges: .top)
                        .listRowInsets(EdgeInsets(top: 0, leading: 20, bottom: 0, trailing: 20))
                }
            }
            .listStyle(.plain)
            .scrollContentBackground(.hidden)
            .scrollDismissesKeyboard(.interactively)
            .safeAreaInset(edge: .top, spacing: 0) {
                searchField
            }
            // Always on screen, empty list or not. A scroll edge bar, so the rows fade out under
            // the button as they do under the Invite People list's composer.
            .scrollEdgeBar(.bottom) {
                Button("Or Give As Cash") {
                    giveAsCash()
                }
                // iOS 18 has no edge effect, so the material blurs the rows under the translucent fill.
                .buttonStyle(.subtle.backed(by: .ultraThinMaterial))
                .padding([.horizontal, .top], 20)
                .bottomEdgePadding()
            }
        }
        .navigationTitle("Select Recipient")
        .navigationBarTitleDisplayMode(.inline)
        .onChange(of: lastModel?.depositMint) { _, mint in
            guard let mint else { return }
            lastModel?.depositMint = nil
            if confirming != nil {
                // The router can't dismiss this local sheet, so close it and navigate after.
                pendingDeposit = mint
                confirming = nil
            } else {
                router.navigate(to: .currencyInfoForDeposit(mint))
            }
        }
        .sheet(item: $confirming, onDismiss: {
            // After the dismiss animation: nothing on the stack moves while the sheet is up.
            if handoff.sheetDidDismiss() { leaveFlow() }
            if let mint = pendingDeposit {
                pendingDeposit = nil
                router.navigate(to: .currencyInfoForDeposit(mint))
            }
        }) { target in
            CurrencySendConfirmSheet(target: target.model, amount: viewModel.enteredTotal, name: target.name, username: target.username, userID: target.userID, picture: target.picture) {
                handoff.sendSucceeded()
                confirming = nil
            }
        }
    }

    /// 46pt tall, as drawn; the system search field sits at 44 and can't be sized.
    private var searchField: some View {
        HStack(spacing: 10) {
            Image(systemName: "magnifyingglass")
                .font(.system(size: 18))
                .foregroundStyle(Color.sendSearchPrompt)
            TextField(
                "",
                text: $query,
                prompt: Text("Search")
                    .foregroundStyle(Color.sendSearchPrompt)
            )
            .font(.appTextBody)
            .foregroundStyle(Color.textMain)
            .textInputAutocapitalization(.never)
            .autocorrectionDisabled()
            .submitLabel(.search)
            .focused($isSearchFocused)
            .hardwareKeyboardFocus($isSearchFocused)
        }
        .padding(.horizontal, 14)
        .frame(height: 46)
        .background(RoundedRectangle(cornerRadius: 10, style: .continuous).fill(Color.fillSubtle))
        .padding(.horizontal, 20)
        .padding(.bottom, 8)
        .accessibilityIdentifier("currency-send-search")
    }

    @ViewBuilder
    private func row(_ chat: Conversation) -> some View {
        let counterpart = chat.counterpart(excluding: conversationController.selfUserID)
        let name = conversationController.displayName(for: chat)
        let subject: ProfileAvatarStore.AvatarSubject = counterpart?.userID.map { .user($0) } ?? .chat(chat.id)

        // Compact, per the design: a 24pt avatar and a 17pt demi-bold name, 52pt tall. The chat list's
        // row is 44pt of avatar and a bold 16pt title, which reads as twice the size here.
        RowPressButton {
            select(chat, name: name, counterpart: counterpart)
        } label: {
            HStack(spacing: 16) {
                ContactAvatarView(
                    id: counterpart?.userID?.uuidString ?? chat.id.description,
                    displayName: name,
                    imageData: sessionContainer.profileAvatars.data(for: subject),
                    blurhash: counterpart?.profilePicture?.thumbnailBlurhash,
                    size: 24
                )
                Text(name)
                    .font(.default(size: 17, weight: .bold))
                    .foregroundStyle(Color.textMain)
                    .lineLimit(1)
                Spacer(minLength: 0)
            }
            .frame(height: 52)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // The divider starts under the name, not under the avatar.
        .alignmentGuide(.listRowSeparatorLeading) { _ in 40 }
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(Text(name))
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("currency-send-recipient-row")
        .task(id: subject) {
            await sessionContainer.profileAvatars.load(subject, picture: counterpart?.profilePicture)
        }
    }

    /// Back to Currency Info: pops the recipient list and the amount beneath it.
    private func leaveFlow() {
        router.popTopmost(2)
    }

    private func select(_ chat: Conversation, name: String, counterpart: ConversationMember?) {
        guard let target = SendTarget(
            conversation: chat,
            dmChatID: chat.id.data,
            selfUserID: conversationController.selfUserID ?? UUID()
        ) else { return }
        let model = SendAmountViewModel(sessionContainer: sessionContainer, target: target, mint: viewModel.mint)
        model.enteredAmount = viewModel.enteredAmount
        lastModel = model
        confirming = ConfirmTarget(
            id: chat.id,
            model: model,
            name: name,
            username: counterpart?.username,
            userID: counterpart?.userID,
            picture: counterpart?.profilePicture
        )
    }

    /// The bill for the entered amount and this currency, skipping the Give screen's own entry. It shows
    /// over this list and leaves the list in place, so dismissing or giving it returns here.
    private func giveAsCash() {
        let give = GiveViewModel(container: container, sessionContainer: sessionContainer, mint: viewModel.mint)
        give.enteredAmount = viewModel.enteredAmount
        give.giveAction()
    }
}

// MARK: - Confirm -

/// The swipe to send, in a sheet sized to its content over Select Recipient.
private struct CurrencySendConfirmSheet: View {

    @Environment(AppRouter.self) private var router
    @Environment(SessionContainer.self) private var sessionContainer

    let target: SendAmountViewModel
    let amount: FiatAmount?
    let name: String
    let username: Username?
    let userID: UserID?
    let picture: ProfilePicture?
    /// Called once the success state has been held; the presenter dismisses the sheet and then leaves.
    let onSent: () -> Void

    @State private var didSucceed = false
    /// From the swipe's start until it fails: the sheet stays put while the send is in flight.
    @State private var isSending = false

    var body: some View {
        PartialSheet(background: .clear, canDismiss: !isSending && !didSucceed) {
            VStack(spacing: 40) {
                VStack(spacing: 0) {
                    ContactAvatarView(
                        id: userID?.uuidString ?? name,
                        displayName: name,
                        imageData: userID.flatMap { sessionContainer.profileAvatars.data(for: .user($0)) },
                        blurhash: picture?.thumbnailBlurhash,
                        size: 56
                    )
                    .padding(.bottom, 14)
                    Text(name)
                        .font(.default(size: 19, weight: .bold))
                        .foregroundStyle(Color.textMain)
                        .lineLimit(1)
                    if let username {
                        Text("@\(username.value)")
                            .font(.appTextSmall)
                            .foregroundStyle(Color.walletTextMuted)
                            .padding(.top, 3)
                    }
                }
                VStack(spacing: 8) {
                    Text(amount?.formatted() ?? "")
                        .font(.default(size: 44, weight: .bold))
                        .tracking(-1)
                        .foregroundStyle(Color.textMain)
                        .lineLimit(1)
                        .minimumScaleFactor(0.4)
                    // The currency is locked here, so the chip has no chevron.
                    HStack(spacing: 8) {
                        if let imageURL = target.selectedBalance?.stored.imageURL {
                            RemoteImage(url: imageURL)
                                .frame(width: 20, height: 20)
                                .clipShape(Circle())
                        }
                        Text(target.selectedBalance?.stored.name ?? "")
                            .font(.default(size: 17, weight: .bold))
                            .foregroundStyle(Color.textMain)
                    }
                    .padding(.horizontal, 12)
                    .frame(height: 36)
                    .background(Capsule().fill(Color.backgroundRow))
                    .padding(.top, 4)
                }
                SwipeControl(text: target.swipeLabel) {
                    isSending = true
                    switch await target.sendAction() {
                    case .success:
                        didSucceed = true
                    case .recipientNotFound, .failed, .unconfirmed:
                        isSending = false
                        throw CurrencySendDismissed()
                    }
                }
            }
            .padding(.horizontal, 20)
            .padding(.top, 30)
            .padding(.bottom, bottomPadding)
        }
        .task { await target.prewarmVerifiedRate() }
        // Hold the success checkmark briefly, then hand off to the presenter to dismiss.
        .task(id: didSucceed) {
            guard didSucceed else { return }
            await PaymentSuccess.release { onSent() }
        }
    }

    private var bottomPadding: CGFloat {
        let reserved = UIApplication.shared.currentKeyWindow?.safeAreaInsets.bottom ?? 0
        return max(0, 20 - reserved)
    }
}

private extension Color {
    /// The send search field's glyph and prompt: white 50% in dark, a grey that holds 4.87:1 on the field in light.
    static let sendSearchPrompt = Color(light: Color(r: 103, g: 103, b: 107), dark: .white.opacity(0.5))
}
