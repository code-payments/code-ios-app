//
//  WithdrawV2ReviewScreens.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// How a review refreshes its quote: every `interval`, from `load`'s funds. Only the mixed card
/// refreshes, or any card whose fee changed until fresh terms land.
struct WithdrawQuoteRefresh {
    let interval: Duration
    let load: @MainActor () async throws -> WithdrawEntryFunds

    /// How often a live review refreshes. The packet leaves the cadence to the client.
    static let liveInterval: Duration = .seconds(15)

    /// Refreshes from the session's balances, fetched again, at the rates controller's live rates.
    /// While conversions are paused it holds only the Dollars.
    ///
    /// - Parameter calls: Where the fetches go, or nil for `session` itself.
    @MainActor
    static func live(
        session: Session,
        ratesController: RatesController,
        calls: (any WithdrawSessionCalls)? = nil
    ) -> WithdrawQuoteRefresh {
        WithdrawQuoteRefresh(interval: liveInterval) {
            try await WithdrawEntryFunds.refreshed(session: session, ratesController: ratesController, calls: calls)
                .spendable(under: (calls ?? session).withdrawConversions)
        }
    }
}

// MARK: - Review -

/// Withdraw v2 review (3.1–3.5c): the summary card with the address in full as its last row, the
/// refresh pill or the 3.5c callout 16 pt under it, and "Swipe to Withdraw", or "Accept New Amount"
/// after a drop of more than 1%.
struct WithdrawV2ReviewScreen: View {

    @Bindable var model: WithdrawReviewModel
    let submission: WithdrawSubmissionModel
    let refresh: WithdrawQuoteRefresh?
    let onBreakdown: () -> Void

    @Environment(\.accessibilityReduceMotion) private var reduceMotion
    @State private var isShowingFeesTray = false

    /// The card's opacity while a swipe submits (4.1).
    static let submittingOpacity = 0.7

    /// The smallest side of anything tappable on the card.
    static let minimumHitTarget: CGFloat = 44

    var body: some View {
        Background(color: .backgroundMain) {
            VStack(spacing: 0) {
                ScrollView {
                    VStack(spacing: 16) {
                        card
                            .opacity(submission.isBusy ? Self.submittingOpacity : 1)
                            .allowsHitTesting(!submission.isBusy)
                            .animation(.easeOut(duration: 0.2), value: submission.isBusy)
                        status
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
        // Hiding the button also stops the swipe back.
        .navigationBarBackButtonHidden(submission.isBusy)
        .sensoryFeedback(.success, trigger: submission.confirmations)
        .dialog(item: Bindable(submission).dialogItem)
        .tray(isPresented: $isShowingFeesTray) {
            Tray(
                title: "Conversion Fees",
                message: "A \(model.conversionRateText) conversion fee applies when you convert currencies to Dollars",
                actions: [TrayAction("OK") { isShowingFeesTray = false }]
            )
        }
        .task(id: refresh == nil) {
            guard let refresh else { return }
            while !Task.isCancelled {
                do {
                    try await Task.sleep(for: refresh.interval)
                } catch {
                    return
                }
                // A swipe or a tray depends on the quote it was made from.
                guard !submission.holdsRefresh else { continue }
                await model.refresh(load: refresh.load)
            }
        }
    }

    // MARK: - Card -

    private var card: some View {
        BorderedContainer {
            VStack(spacing: 0) {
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
                            .frame(minHeight: Self.minimumHitTarget)
                            .contentShape(Rectangle())
                        }
                        .buttonStyle(.plain)
                        .accessibilityValue(model.conversionFeesText)
                        .accessibilityIdentifier("withdraw-review-conversion-fees")
                        Spacer()
                        Text(model.conversionFeesText)
                            .font(.appTextMedium)
                            .foregroundStyle(Color.textMain)
                            .monospacedDigit()
                            .contentTransition(digitTransition)
                            // The button reads it as its value.
                            .accessibilityHidden(true)
                    }
                    .frame(minHeight: Self.minimumHitTarget)
                } else {
                    row(title: "Withdrawal amount", value: model.amountText) { EmptyView() }
                }

                row(title: "Less fee", value: model.feeText) { EmptyView() }

                separator
                    .padding(.vertical, 6)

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
                .frame(minHeight: Self.minimumHitTarget)

                separator
                    .padding(.vertical, 6)

                // Last row in every state, so the pill or the callout under the card never moves it.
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
                .frame(maxWidth: .infinity, alignment: .leading)
                .padding(.vertical, 10)
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 8)
            .animation(Self.valueAnimation(reduceMotion: reduceMotion), value: model.receiveText)
        }
    }

    private var separator: some View {
        Rectangle()
            .fill(Color.rowSeparator)
            .frame(height: 1)
    }

    /// Only the changed digits roll, with the decimal point fixed; Reduce Motion swaps at once.
    private var digitTransition: ContentTransition {
        Self.digitTransition(reduceMotion: reduceMotion)
    }

    /// How a changed figure on the card redraws: rolling digits, or with Reduce Motion an instant
    /// swap (Q45).
    static func digitTransition(reduceMotion: Bool) -> ContentTransition {
        reduceMotion ? .identity : .numericText()
    }

    /// The animation a new estimate lands with: the 180 ms roll, or none with Reduce Motion.
    static func valueAnimation(reduceMotion: Bool) -> Animation? {
        reduceMotion ? nil : .easeOut(duration: WithdrawReviewModel.digitRollDuration / .seconds(1))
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
        .frame(minHeight: Self.minimumHitTarget)
        .contentShape(Rectangle())
    }

    // MARK: - Status -

    /// The one slot under the card: the refresh pill, centred, or the 3.5c callout.
    @ViewBuilder
    private var status: some View {
        if let message = model.dropMessage {
            callout(message)
        } else {
            switch model.pill {
            case .updating:
                pillLabel("Updating quote…", success: false)
            case .updated:
                pillLabel("Updated", success: true)
            case nil:
                EmptyView()
            }
        }
    }

    private func pillLabel(_ text: String, success: Bool) -> some View {
        HStack(spacing: 6) {
            if success {
                Image.system(.circleCheck)
                    .foregroundStyle(Color.textSuccess)
            } else {
                ProgressView()
                    .controlSize(.mini)
            }
            Text(text)
                .foregroundStyle(Color.textSecondary)
        }
        .font(.appTextSmall)
        .padding(.horizontal, 12)
        .padding(.vertical, 6)
        .background(Capsule().fill(Color.backgroundRow))
        .frame(maxWidth: .infinity)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier("withdraw-review-pill")
    }

    private func callout(_ message: String) -> some View {
        HStack(alignment: .top, spacing: 10) {
            Image.icon(.exclamationTriangle)
                .iconSize(18)
                .foregroundStyle(Color.warning)
            VStack(alignment: .leading, spacing: 4) {
                Text("Receive amount changed")
                    .font(.appTextMedium)
                    .foregroundStyle(Color.textMain)
                Text(Self.calloutBody(message))
                    .font(.appTextSmall)
                    .foregroundStyle(Color.textSecondary)
                    .monospacedDigit()
                    .fixedSize(horizontal: false, vertical: true)
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .padding(16)
        .background(
            RoundedRectangle(cornerRadius: 12)
                .strokeBorder(Color.warning, lineWidth: 1)
        )
        .accessibilityElement(children: .ignore)
        .accessibilityLabel("Receive amount changed. \(message)")
        .accessibilityIdentifier("withdraw-review-callout")
    }

    /// The 3.5c body as drawn: the copy's ASCII text, joined so a line never breaks inside
    /// "(-$0.23)", between a figure and "USDC", or before a lone last word.
    static func calloutBody(_ message: String) -> String {
        var text = message
            .replacingOccurrences(of: "(-", with: "(-\u{2060}")
            .replacingOccurrences(of: " USDC", with: "\u{00A0}USDC")
        if let space = text.range(of: " ", options: .backwards) {
            text.replaceSubrange(space, with: "\u{00A0}")
        }
        return text
    }

    // MARK: - Footer -

    @ViewBuilder
    private var footer: some View {
        if model.requiresAccept {
            Button("Accept New Amount", action: model.acceptNewAmount)
                .buttonStyle(.filled)
                .accessibilityIdentifier("withdraw-review-accept")
        } else {
            VStack(spacing: 16) {
                caption
                    .font(.appTextSmall)
                    .foregroundStyle(Color.textSecondary)
                    .multilineTextAlignment(.center)
                let arm = model.swipeArm
                SwipeControl(text: "Swipe to Withdraw") {
                    try await model.commitSwipe(arm: arm)
                } completion: {
                    submission.finishConfirmation()
                }
                // A new arm rebuilds the control at rest, cancelling any drag in progress.
                .id(arm)
                .swipeSuccessTint(.textSuccess)
                .swipeLoadsStill()
                .disabled(!model.canSwipe)
            }
        }
    }

    /// The line over the swipe: the warning, under 3.6's notice after a swipe that didn't go
    /// through, or 4.1's status while one submits.
    @ViewBuilder
    private var caption: some View {
        if submission.isBusy {
            Text("Submitting withdrawal…")
                .accessibilityIdentifier("withdraw-submitting")
        } else {
            VStack(spacing: 8) {
                if submission.showsRetryNotice {
                    Text("Swipe didn't go through. Swipe again to retry.")
                        .foregroundStyle(Color.textError)
                        .accessibilityIdentifier("withdraw-retry-notice")
                }
                Text("Withdrawals are irreversible once sent")
                    .accessibilityIdentifier("withdraw-warning")
            }
        }
    }
}

// MARK: - Breakdown -

/// Withdraw v2 Breakdown (3.7): the withdrawal amount over what each currency gives, Dollars first,
/// then the smallest balance up. Only the last row can be partial.
struct WithdrawV2BreakdownScreen: View {

    let model: WithdrawReviewModel

    var body: some View {
        Background(color: .backgroundMain) {
            ScrollView {
                VStack(alignment: .leading, spacing: 0) {
                    // The amount entered: the rows below add up to it (Q50, B5).
                    Text(model.amountText)
                        .font(.appDisplayExtraLarge)
                        .foregroundStyle(Color.textMain)
                        .lineLimit(1)
                        .minimumScaleFactor(0.5)
                        .padding(.horizontal, ListRowMetrics.margin)
                        .accessibilityIdentifier("withdraw-breakdown-total")
                    Text("Your Dollars are used first, then your other currencies from smallest balance to largest")
                        .font(.appTextBody)
                        .foregroundStyle(Color.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                        .padding(.horizontal, ListRowMetrics.margin)
                        .padding(.top, 16)
                        .padding(.bottom, 28)
                    LazyVStack(spacing: 0) {
                        ForEach(Array(model.breakdownRows.enumerated()), id: \.element.id) { index, row in
                            WithdrawV2BreakdownRow(row: row)
                                .accessibilityIdentifier("withdraw-breakdown-row-\(index)")
                        }
                    }
                }
                .padding(.top, 10)
            }
        }
        .navigationTitle("Withdrawal Amount")
        .toolbarTitleDisplayMode(.inline)
    }
}

/// One Breakdown row at the list-row metrics: the currency's icon, its name over the part used of a
/// partly used balance, and what is taken on the right. The row draws no divider and takes no taps.
struct WithdrawV2BreakdownRow: View {

    let row: WithdrawReviewModel.BreakdownRow

    var body: some View {
        HStack(spacing: ListRowMetrics.gap) {
            // Decorative: the row reads as the name, then the amounts.
            TokenIcon(url: row.imageURL, monogramID: row.id, size: ListRowMetrics.leadingSlot)
                .accessibilityHidden(true)
            VStack(alignment: .leading, spacing: ListRowMetrics.subtitleGap) {
                Text(row.name)
                    .font(.default(size: 16, weight: .medium))
                    .foregroundStyle(Color.textMain)
                    .lineLimit(2)
                if let detail = row.partialDetail {
                    // Wraps at the largest text sizes instead of cutting "of $20.88" off.
                    Text(detail)
                        .font(.appTextSmall)
                        .foregroundStyle(Color.textSecondary)
                        .fixedSize(horizontal: false, vertical: true)
                }
            }
            // The padding sits on the text, not the row: the 30pt icon is taller than a
            // line of text, so padding the row would make a one-line row 70pt, not 62.
            .padding(.vertical, ListRowMetrics.verticalPadding)
            .frame(maxWidth: .infinity, alignment: .leading)
            Text(row.amount)
                .font(.appTextBody)
                .foregroundStyle(Color.textMain)
                .monospacedDigit()
                .lineLimit(1)
                .fixedSize()
        }
        .padding(.horizontal, ListRowMetrics.margin)
        .frame(minHeight: Self.minHeight)
        .accessibilityElement(children: .combine)
    }

    /// A one-line row's height in the frame.
    private static let minHeight: CGFloat = 62
}
