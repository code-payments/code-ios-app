//
//  WithdrawV2ReviewScreens.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// How a review refreshes its quote: every `interval`, from `load`'s funds. Only the mixed card
/// refreshes.
struct WithdrawQuoteRefresh {
    let interval: Duration
    let load: @MainActor () async throws -> WithdrawEntryFunds

    /// How often a live review refreshes. The packet leaves the cadence to the client.
    static let liveInterval: Duration = .seconds(15)

    /// Refreshes from the session's balances, fetched again, at the rates controller's live rates.
    @MainActor
    static func live(session: Session, ratesController: RatesController) -> WithdrawQuoteRefresh {
        WithdrawQuoteRefresh(interval: liveInterval) {
            try await WithdrawEntryFunds.refreshed(session: session, ratesController: ratesController)
        }
    }
}

// MARK: - Review -

/// Withdraw v2 review (3.1–3.5c): the summary card, the address in full, and "Swipe to Withdraw",
/// or "Accept New Amount" after a drop of more than 1%.
struct WithdrawV2ReviewScreen: View {

    @Bindable var model: WithdrawReviewModel
    let refresh: WithdrawQuoteRefresh?
    let onBreakdown: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isShowingFeesTray = false

    var body: some View {
        Background(color: .backgroundMain) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(alignment: .leading, spacing: 16) {
                        card
                        pill
                            .frame(maxWidth: .infinity)
                        VStack(alignment: .leading, spacing: 6) {
                            Text("To Solana address")
                                .font(.appTextSmall)
                                .foregroundStyle(Color.textSecondary)
                            Text(model.addressText)
                                .font(.appTextMedium)
                                .foregroundStyle(Color.textMain)
                                .fixedSize(horizontal: false, vertical: true)
                                .textSelection(.enabled)
                                .accessibilityIdentifier("withdraw-review-address")
                        }
                        .padding(.top, 8)
                    }
                    .padding(20)
                }
                footer
                    .padding(.horizontal, 20)
                    .bottomEdgePadding()
            }
        }
        .navigationTitle("Review Withdrawal")
        .toolbarTitleDisplayMode(.inline)
        .tray(isPresented: $isShowingFeesTray) {
            Tray(
                title: "Conversion Fees",
                message: "A \(model.conversionRateText) conversion fee applies when you convert currencies to Dollars",
                actions: [TrayAction("OK") { isShowingFeesTray = false }]
            )
        }
        .task(id: refresh == nil) {
            guard let refresh, model.isRefreshable else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: refresh.interval)
                } catch {
                    return
                }
                await model.refresh(load: refresh.load)
            }
        }
    }

    // MARK: - Card -

    private var card: some View {
        BorderedContainer {
            VStack(spacing: 14) {
                if model.card == .mixed {
                    Button(action: onBreakdown) {
                        row(title: "Withdrawal amount", value: model.amountText) {
                            Image.system(.chevronRight)
                                .font(.appTextSmall)
                                .foregroundStyle(Color.textSecondary)
                        }
                    }
                    .buttonStyle(.plain)
                    .accessibilityIdentifier("withdraw-review-amount")

                    HStack {
                        Button {
                            isShowingFeesTray = true
                        } label: {
                            HStack(spacing: 4) {
                                Text("Conversion fees")
                                Image.system(.info)
                            }
                            .font(.appTextSmall)
                            .foregroundStyle(Color.textSecondary)
                        }
                        .buttonStyle(.plain)
                        .accessibilityIdentifier("withdraw-review-conversion-fees")
                        Spacer()
                        Text(model.conversionFeesText)
                            .font(.appTextMedium)
                            .foregroundStyle(Color.textMain)
                            .contentTransition(digitTransition)
                    }
                } else {
                    row(title: "Withdrawal amount", value: model.amountText) { EmptyView() }
                }

                row(title: "Less fee", value: model.feeText) { EmptyView() }

                Rectangle()
                    .fill(Color.rowSeparator)
                    .frame(height: 1)

                HStack {
                    Text(model.receiveLabel)
                        .font(.appTextMedium)
                        .foregroundStyle(Color.textMain)
                    Spacer()
                    Text(model.receiveText)
                        .font(.appTextMedium)
                        .foregroundStyle(Color.textMain)
                        .monospacedDigit()
                        .contentTransition(digitTransition)
                        .accessibilityIdentifier("withdraw-review-receive")
                }
            }
            .padding(20)
            .animation(reduceMotion ? nil : .easeOut(duration: 0.18), value: model.receiveText)
        }
    }

    /// Only the changed digits roll, with the decimal point fixed; Reduce Motion swaps at once.
    private var digitTransition: ContentTransition {
        reduceMotion ? .identity : .numericText()
    }

    private func row<Trailing: View>(title: String, value: String, @ViewBuilder trailing: () -> Trailing) -> some View {
        HStack(spacing: 6) {
            Text(title)
                .font(.appTextSmall)
                .foregroundStyle(Color.textSecondary)
            Spacer()
            Text(value)
                .font(.appTextMedium)
                .foregroundStyle(Color.textMain)
                .monospacedDigit()
                .contentTransition(digitTransition)
            trailing()
        }
        .contentShape(Rectangle())
    }

    // MARK: - Pill -

    @ViewBuilder
    private var pill: some View {
        switch model.pill {
        case .updating:
            pillLabel("Updating quote…", success: false)
        case .updated:
            pillLabel("Updated", success: true)
        case nil:
            EmptyView()
        }
    }

    private func pillLabel(_ text: String, success: Bool) -> some View {
        HStack(spacing: 6) {
            if success {
                Image.system(.circleCheck)
            } else {
                ProgressView()
                    .controlSize(.mini)
            }
            Text(text)
        }
        .font(.appTextSmall)
        .foregroundStyle(success ? Color.textSuccess : Color.textSecondary)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Capsule().fill(Color.backgroundRow))
        .accessibilityIdentifier("withdraw-review-pill")
    }

    // MARK: - Footer -

    @ViewBuilder
    private var footer: some View {
        if let message = model.dropMessage {
            VStack(spacing: 16) {
                VStack(alignment: .leading, spacing: 4) {
                    Text("Receive amount changed")
                        .font(.appTextMedium)
                        .foregroundStyle(Color.textMain)
                    Text(message)
                        .font(.appTextSmall)
                        .foregroundStyle(Color.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(16)
                .background(RoundedRectangle(cornerRadius: 12).fill(Color.backgroundRow))

                Button("Accept New Amount", action: model.acceptNewAmount)
                    .buttonStyle(.filled)
            }
        } else {
            VStack(spacing: 16) {
                Text("Withdrawals are irreversible once sent")
                    .font(.appTextSmall)
                    .foregroundStyle(Color.textSecondary)
                    .multilineTextAlignment(.center)
                let arm = model.swipeArm
                SwipeControl(text: "Swipe to Withdraw") {
                    try await model.commitSwipe(arm: arm)
                }
                // A new arm rebuilds the control at rest, cancelling any drag in progress.
                .id(arm)
                .disabled(!model.canSwipe)
            }
        }
    }
}

// MARK: - Breakdown -

/// Withdraw v2 Breakdown (3.7): what each currency gives, Dollars first, then the smallest balance
/// up. Only the last row can be partial.
struct WithdrawV2BreakdownScreen: View {

    let model: WithdrawReviewModel

    var body: some View {
        Background(color: .backgroundMain) {
            ScrollView {
                VStack(alignment: .leading, spacing: 20) {
                    Text("Your Dollars are used first, then your other currencies from smallest balance to largest")
                        .font(.appTextBody)
                        .foregroundStyle(Color.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                    BorderedContainer {
                        LazyVStack(spacing: 0) {
                            ForEach(Array(model.breakdownRows.enumerated()), id: \.element.id) { index, row in
                                if index > 0 {
                                    Rectangle()
                                        .fill(Color.rowSeparator)
                                        .frame(height: 1)
                                }
                                HStack {
                                    Text(row.name)
                                        .font(.appTextMedium)
                                        .foregroundStyle(Color.textMain)
                                    Spacer()
                                    Text(row.amount)
                                        .font(.appTextMedium)
                                        .foregroundStyle(Color.textMain)
                                        .monospacedDigit()
                                }
                                .padding(.horizontal, 20)
                                .padding(.vertical, 14)
                                .accessibilityElement(children: .combine)
                                .accessibilityIdentifier("withdraw-breakdown-row-\(index)")
                            }
                        }
                    }
                }
                .padding(20)
            }
        }
        .navigationTitle("Withdrawal Amount")
        .toolbarTitleDisplayMode(.inline)
    }
}
