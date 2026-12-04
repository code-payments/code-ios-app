//
//  UsdcDepositScreen.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// What a Deposit USDC screen is for, which sets its card and its way back.
enum UsdcDepositPurpose: Equatable {
    /// Paying a request the balances can't cover: the card shows the suggested deposit and the way
    /// back returns to the request (1.3).
    case request(UsdcDepositSuggestion, currency: CurrencyCode)
    /// Adding money from the Money tab: no card, and the way back returns to Money (5.2).
    case money
}

/// Deposit USDC on the group-money redesign: how to send USDC on Solana to the owner's deposit
/// address, and, once the address is copied, that the app is waiting for it (1.3, 1.4, 5.2, 5.3).
struct UsdcDepositScreen: View {

    @Environment(\.dismiss) private var dismiss

    private let address: String
    private let purpose: UsdcDepositPurpose
    private let onCopy: () -> Void
    private let poll: (() -> Void)?

    @State private var copyState: ButtonState = .normal
    @State private var hasCopied: Bool

    /// How often the screen checks for the deposit while it is open.
    static let pollInterval: Duration = .seconds(5)

    /// Creates the screen for `address`; `onCopy` runs on every copy of it, and `poll` every
    /// ``pollInterval`` while the screen is open. `isWaiting` opens it on the waiting state, for a
    /// deposit already on its way from an earlier copy.
    init(address: String, purpose: UsdcDepositPurpose, isWaiting: Bool = false, onCopy: @escaping () -> Void = {}, poll: (() -> Void)? = nil) {
        self.address = address
        self.purpose = purpose
        self.onCopy = onCopy
        self.poll = poll
        _hasCopied = State(initialValue: isWaiting)
    }

    var body: some View {
        Background(color: .backgroundMain) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 24) {
                        if case .request(let suggestion, let currency) = purpose {
                            card(suggestion, currency: currency)
                        }

                        Text("In your wallet or exchange, choose Send, select USDC on Solana, and paste this address")
                            .font(.appTextMedium)
                            .foregroundStyle(Color.textSecondary)
                            .fixedSize(horizontal: false, vertical: true)

                        VStack(alignment: .leading, spacing: 8) {
                            Text("Solana deposit address")
                                .font(.appTextSmall)
                                .foregroundStyle(Color.textSecondary)
                            Button(action: copyAddress) {
                                ImmutableField(address, leadingIcon: Image(.Icons.solana).renderingMode(.template))
                            }
                            // The template mark takes the label's tint.
                            .tint(Color.textMain)
                            .accessibilityHint("Copies the address")
                        }

                        if hasCopied {
                            waiting
                                .transition(.opacity)
                        }
                    }
                    .frame(maxWidth: .infinity, alignment: .leading)
                    .padding(20)
                }
                .softScrollEdge(for: [.top, .bottom])

                VStack(spacing: Metrics.buttonGap) {
                    Button(action: copyAddress) {
                        ButtonStateLabel("Copy Deposit Address", state: copyState)
                    }
                    .buttonStyle(.filled)
                    .disabled(!copyState.isNormal)
                    .accessibilityIdentifier("usdc-deposit-copy-button")

                    Button(backTitle) { dismiss() }
                        .buttonStyle(.textLink)
                        .accessibilityIdentifier("usdc-deposit-back-button")
                }
                .padding(.horizontal, 20)
                .bottomEdgePaddingUnderTextLink()
            }
        }
        .navigationTitle("Deposit USDC")
        .toolbarTitleDisplayMode(.inline)
        .task {
            guard let poll else { return }
            while !Task.isCancelled {
                poll()
                try? await Task.sleep(for: Self.pollInterval)
            }
        }
    }

    // MARK: - Parts -

    private func card(_ suggestion: UsdcDepositSuggestion, currency: CurrencyCode) -> some View {
        VStack(alignment: .leading, spacing: 4) {
            Text(suggestion.cardLabel)
                .font(.appTextSmall)
                .foregroundStyle(Color.textSecondary)
            Text(suggestion.cardAmount)
                .font(.appDisplaySmall)
                .foregroundStyle(Color.textMain)
            if let includes = suggestion.includesLine(currency: currency) {
                Text(includes)
                    .font(.appTextCaption)
                    .foregroundStyle(Color.textSecondary)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .frame(maxWidth: .infinity, alignment: .leading)
        .padding(16)
        .background(Color.backgroundRow, in: RoundedRectangle(cornerRadius: Metrics.boxRadius, style: .continuous))
        .accessibilityElement(children: .combine)
    }

    private var waiting: some View {
        VStack(alignment: .leading, spacing: 4) {
            Badge(decoration: .circle(.textWarning), text: "Waiting for Your Deposit")
            // No push arrives for raw USDC, and the swap that credits it runs only in the
            // foreground, so the copy can't promise a notification.
            Text("Keep Flipcash open. Your deposit will show up here once it arrives.")
                .font(.appTextCaption)
                .foregroundStyle(Color.textSecondary)
                .padding(.leading, 14)
        }
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("usdc-deposit-waiting")
    }

    private var backTitle: String {
        switch purpose {
        case .request: "Back to Request"
        case .money: "Back to Money"
        }
    }

    // MARK: - Actions -

    private func copyAddress() {
        UIPasteboard.general.string = address
        Analytics.addMoneyAddressCopied(mint: .usdc)
        onCopy()
        withAnimation(.smooth(duration: 0.3)) {
            hasCopied = true
        }
        copyState = .successText("Address Copied")
        Task {
            try? await Task.sleep(for: .seconds(1.5))
            copyState = .normal
        }
    }
}

extension UsdcDepositScreen {

    /// The screen for the owner's USDC deposit address: the authority key, never the derived ATA
    /// (see ``DepositScreen/usdcDeposit(session:)``). A copy arms the container's deposit wait, whose
    /// bill restates the deposit in `billCurrency` at `usdRate`; the screen sweeps while open.
    static func owner(
        _ container: SessionContainer,
        purpose: UsdcDepositPurpose,
        billCurrency: CurrencyCode,
        usdRate: Decimal
    ) -> some View {
        UsdcDepositScreen(
            address: container.session.owner.authorityPublicKey.base58,
            purpose: purpose,
            isWaiting: container.depositWait.armed != nil,
            onCopy: { container.depositWait.arm(currency: billCurrency, usdRate: usdRate) },
            poll: { container.usdcSweepOperation.start() }
        )
        .depositReceiptHost(container.depositWait)
        .modifier(LeavesAfterReceipt(wait: container.depositWait))
    }
}

/// Closes the deposit screen once its "You deposited" bill is put in the wallet, so the payer is
/// back on the request (1.6) or on Money (5.5) rather than on a wait that has ended.
private struct LeavesAfterReceipt: ViewModifier {

    let wait: DepositWait

    @Environment(\.dismiss) private var dismiss

    func body(content: Content) -> some View {
        content
            .onChange(of: wait.receipt) { old, new in
                if old != nil, new == nil { dismiss() }
            }
    }
}
