//
//  WithdrawV2EntryScreens.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

// MARK: - Amount -

/// Withdraw v2 amount entry (5.1): the shipped amount screen with the v2 title, hint and dialog.
struct WithdrawV2AmountScreen: View {

    @Bindable var model: WithdrawAmountEntryModel

    var body: some View {
        WithdrawAmountScreen(
            title: WithdrawAmountEntryModel.title,
            enteredAmount: $model.enteredAmount,
            subtitle: model.subtitle,
            displayOverride: model.displayOverride,
            canProceed: model.canProceed,
            onProceed: model.next
        )
        // Keypad digits land without the amount field's spring.
        .transaction { transaction in
            transaction.disablesAnimations = true
            transaction.animation = nil
        }
        .dialog(item: $model.dialogItem)
    }
}

// MARK: - Address -

/// Withdraw v2 address entry (5.2): one Solana address, checked on paste or when the field loses
/// focus, with Next above the keyboard.
struct WithdrawV2AddressScreen: View {

    @Bindable var model: WithdrawAddressEntryModel
    /// Whether Next is fetching the funds review opens with.
    var isOpeningReview = false

    @FocusState private var isFocused: Bool

    private var addressBinding: Binding<String> {
        Binding(get: { model.address }, set: { model.edit($0) })
    }

    var body: some View {
        Background(color: .backgroundMain) {
            VStack(alignment: .leading, spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        VStack(alignment: .leading, spacing: 8) {
                            Text("You’ll receive USDC on Solana")
                                .font(.appTextLarge)
                                .foregroundStyle(Color.textMain)
                            Text("In your wallet or exchange, choose Receive or Deposit. Copy your address for USDC on Solana.")
                                .font(.appTextBody)
                                .foregroundStyle(Color.textSecondary)
                                .fixedSize(horizontal: false, vertical: true)
                        }

                        VStack(alignment: .leading, spacing: 16) {
                            VStack(alignment: .leading, spacing: 8) {
                                Text("Solana address")
                                    .font(.appTextSmall)
                                    .foregroundStyle(Color.textSecondary)
                                VStack(alignment: .leading, spacing: 10) {
                                    field
                                    statusRow
                                }
                            }

                            Button("I Don’t Have a Wallet", action: model.showWalletTray)
                                .buttonStyle(.textLink)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)

                Button(action: model.next) {
                    ButtonStateLabel("Next", state: isOpeningReview ? .loading : .normal)
                }
                .disabled(!model.canProceed || isOpeningReview)
                .buttonStyle(.filled)
                .accessibilityIdentifier("withdraw-address-next")
                .padding(.top, 12)
            }
            .padding([.horizontal, .top], 20)
            .bottomEdgePadding()
        }
        .navigationTitle("Withdraw to Wallet")
        .toolbarTitleDisplayMode(.inline)
        .onChange(of: isFocused) { _, focused in
            if !focused { model.fieldLostFocus() }
        }
        .tray(isPresented: $model.isShowingWalletTray) {
            Tray(
                title: "You’ll Need a Wallet",
                message: "To withdraw, you’ll need a wallet or exchange that accepts USDC on Solana. You can keep your money in Flipcash until you’re ready.",
                actions: [
                    TrayAction("OK") { model.isShowingWalletTray = false },
                ]
            )
        }
        .tray(isPresented: $model.isShowingFeeTray, isDismissable: false) {
            Tray(
                title: "Enter a Larger Amount",
                message: model.feeTrayMessage,
                actions: [
                    TrayAction("Cancel", role: .secondary) { model.cancelFeeTray() },
                    TrayAction("Change Amount") { model.changeAmount() },
                ]
            )
        }
    }

    private var field: some View {
        InputContainer(size: .regular, growsWithContent: true) {
            HStack(spacing: 8) {
                TextField("Enter address", text: addressBinding)
                    .accessibilityIdentifier("withdraw-address-field")
                    .font(.appTextMedium)
                    .focused($isFocused)
                    .hardwareKeyboardFocus($isFocused)
                    .textInputAutocapitalization(.never)
                    .autocorrectionDisabled()
                    .truncationMode(.middle)
                    .submitLabel(.done)
                    .onSubmit { isFocused = false }
                    .frame(maxWidth: .infinity, maxHeight: .infinity)

                Button(model.isEmpty ? "Paste" : "Clear") {
                    if model.isEmpty {
                        model.paste(UIPasteboard.general.string ?? "")
                    } else {
                        model.clear()
                    }
                }
                .font(.appTextSmall)
                .foregroundStyle(Color.textMain)
                .frame(minWidth: 44, minHeight: 44)
            }
            .padding(.leading, 15)
            .padding(.trailing, 8)
            // What the 44 pt button leaves at 56 pt, kept as the text grows.
            .padding(.vertical, 6)
        }
        .overlay {
            RoundedRectangle(cornerRadius: Metrics.buttonRadius)
                .strokeBorder(Color.textError, lineWidth: 1)
                .opacity(model.showsErrorBorder ? 1 : 0)
                .allowsHitTesting(false)
        }
    }

    @ViewBuilder private var statusRow: some View {
        if let text = model.statusText {
            HStack(alignment: model.status == .failed ? .center : .top, spacing: 6) {
                switch model.status {
                case .checking:
                    ProgressView()
                        .controlSize(.small)
                        .tint(Color.textSecondary)
                case .valid:
                    Image.system(.circleCheck)
                case .invalid, .tokenAccount, .failed:
                    Image.system(.xmark)
                case .idle:
                    EmptyView()
                }
                Text(text)
                    .fixedSize(horizontal: false, vertical: true)
                if model.status == .failed {
                    Spacer(minLength: 8)
                    Button(action: model.retry) {
                        Text("Retry")
                            .foregroundStyle(Color.textMain)
                            .fixedSize()
                            .frame(minWidth: 75, minHeight: 44, alignment: .trailing)
                            .contentShape(Rectangle())
                    }
                }
            }
            .frame(minHeight: model.status == .failed ? 44 : nil)
            .font(.appTextSmall)
            .foregroundStyle(statusColor)
            .frame(maxWidth: .infinity, alignment: .leading)
        }
    }

    private var statusColor: Color {
        switch model.status {
        case .valid: .textSuccess
        case .invalid, .tokenAccount, .failed: .textError
        case .idle, .checking: .textSecondary
        }
    }
}

// MARK: - Flow -

/// Withdraw v2 from amount entry to the receipt: amount, address, review with its Breakdown, then
/// what the swipe led to. Close on amount entry returns to the opening page.
struct WithdrawV2EntryFlow: View {

    @State private var model: WithdrawV2FlowModel
    @Environment(\.scenePhase) private var scenePhase

    /// Shows `model`, which the caller keeps for as long as the flow is up.
    init(model: WithdrawV2FlowModel) {
        _model = State(initialValue: model)
    }

    /// A flow that submits nothing: a finished swipe goes to `onSubmit`.
    ///
    /// - Parameters:
    ///   - refresh: How review refreshes its quote, or nil for no refresh.
    ///   - onSubmit: Gets the reviewed terms and the address when a swipe completes on review.
    init(
        funds: WithdrawEntryFunds,
        checker: @escaping WithdrawAddressChecker,
        refresh: WithdrawQuoteRefresh?,
        onSubmit: @escaping @MainActor (WithdrawReviewedTerms, PublicKey) async throws -> Void
    ) {
        self.init(model: WithdrawV2FlowModel(
            funds: funds,
            checker: checker,
            refresh: refresh,
            submission: WithdrawSubmissionModel(coordinator: nil),
            onSubmit: onSubmit,
            onExit: {}
        ))
    }

    var body: some View {
        NavigationStack(path: $model.path) {
            WithdrawV2AmountScreen(model: model.amountModel)
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        CloseButton(action: model.submission.done)
                    }
                }
                .navigationDestination(for: WithdrawV2FlowModel.Step.self, destination: destination)
        }
        .withdrawSubmissionTray(model.submission, feeMessage: model.feeMessage(refusedFee:))
        .onChange(of: scenePhase) { _, phase in
            switch phase {
            case .background:
                model.submission.enterBackground()
            case .active:
                Task { await model.submission.enterForeground() }
            case .inactive:
                break
            @unknown default:
                break
            }
        }
    }

    @ViewBuilder
    private func destination(_ step: WithdrawV2FlowModel.Step) -> some View {
        switch step {
        case .address:
            if let addressModel = model.addressModel {
                WithdrawV2AddressScreen(model: addressModel, isOpeningReview: model.isOpeningReview)
            }
        case .review:
            if let reviewModel = model.reviewModel {
                WithdrawV2ReviewScreen(
                    model: reviewModel,
                    submission: model.submission,
                    refresh: model.refresh,
                    onBreakdown: model.showBreakdown
                )
            }
        case .breakdown:
            if let reviewModel = model.reviewModel {
                WithdrawV2BreakdownScreen(model: reviewModel)
            }
        case .receipt:
            if let receipt = model.submission.receipt {
                WithdrawV2ReceiptScreen(receipt: receipt, onDone: model.submission.done)
            }
        }
    }
}
