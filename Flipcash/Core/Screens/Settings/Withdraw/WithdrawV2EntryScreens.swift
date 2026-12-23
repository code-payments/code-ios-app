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

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Solana address")
                                .font(.appTextSmall)
                                .foregroundStyle(Color.textSecondary)
                            field
                            statusRow
                        }

                        Button("I Don’t Have a Wallet", action: model.showWalletTray)
                            .buttonStyle(.textLink)
                            .frame(minHeight: 44)
                            .contentShape(Rectangle())
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                }
                .scrollBounceBehavior(.basedOnSize)

                Button("Next", action: model.next)
                    .disabled(!model.canProceed)
                    .buttonStyle(.filled)
                    .padding(.top, 12)
            }
            .padding([.horizontal, .top], 20)
            .padding(.bottom, 12)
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
        InputContainer(size: .regular, highlighted: isFocused) {
            HStack(spacing: 8) {
                TextField("Enter address", text: addressBinding)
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
            HStack(alignment: .top, spacing: 6) {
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
                    Button("Retry", action: model.retry)
                        .foregroundStyle(Color.textMain)
                        .frame(minHeight: 44)
                }
            }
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

/// Withdraw v2 entry: amount, then address, ending at `onReview`. Not reachable from Money until
/// review lands.
struct WithdrawV2EntryFlow: View {

    @State private var coordinator: Coordinator

    init(funds: WithdrawEntryFunds, checker: @escaping WithdrawAddressChecker, onReview: @escaping (Int64, PublicKey) -> Void) {
        _coordinator = State(initialValue: Coordinator(funds: funds, checker: checker, onReview: onReview))
    }

    var body: some View {
        NavigationStack(path: $coordinator.path) {
            WithdrawV2AmountScreen(model: coordinator.amountModel)
                .navigationDestination(for: Step.self) { step in
                    switch step {
                    case .address:
                        if let addressModel = coordinator.addressModel {
                            WithdrawV2AddressScreen(model: addressModel)
                        }
                    }
                }
        }
    }

    fileprivate enum Step: Hashable {
        case address
    }

    /// Owns both screens' models and the stack's path, so the amount screen exists from the first
    /// frame and Next can push the address screen.
    @MainActor
    @Observable
    fileprivate final class Coordinator {

        var path: [Step] = []
        private(set) var addressModel: WithdrawAddressEntryModel?

        @ObservationIgnored private(set) var amountModel: WithdrawAmountEntryModel!

        init(funds: WithdrawEntryFunds, checker: @escaping WithdrawAddressChecker, onReview: @escaping (Int64, PublicKey) -> Void) {
            amountModel = WithdrawAmountEntryModel(funds: funds) { [weak self] amount in
                guard let self else { return }
                addressModel = WithdrawAddressEntryModel(
                    amountMicros: amount,
                    funds: funds,
                    checker: checker,
                    onReview: onReview,
                    onChangeAmount: { [weak self] in self?.path.removeAll() }
                )
                path.append(.address)
            }
        }
    }
}
