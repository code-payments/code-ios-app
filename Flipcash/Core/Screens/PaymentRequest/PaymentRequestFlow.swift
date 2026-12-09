//
//  PaymentRequestFlow.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashUI
import FlipcashCore

// MARK: - Money actions -

/// The sheet the send-cash button opens in a private group or an encrypting contact DM: request
/// money, listed first, or send it. The row subtitles follow ``audience``.
///
/// Two cards like the Add Money sheet's and nothing else, matching Android. Request Money comes
/// first, reversing the order in design frame 02 (node 12243:1009) by product decision.
struct MoneyActionsSheet: View {

    @Environment(\.dismiss) private var dismiss

    var audience: PaymentRequestAudience = .group
    let sendMoney: () -> Void
    let requestMoney: () -> Void

    var body: some View {
        PartialSheet {
            VStack(spacing: 12) {
                row(icon: .deposit, title: "Request Money", subtitle: audience.requestRowSubtitle, identifier: "money-action-request") {
                    dismiss()
                    requestMoney()
                }
                row(icon: .withdraw, title: "Send Money", subtitle: audience.sendRowSubtitle, identifier: "money-action-send") {
                    dismiss()
                    sendMoney()
                }
            }
            .padding(.horizontal)
            .padding(.vertical, 20)
        }
    }

    private func row(icon: Asset, title: String, subtitle: String, identifier: String, action: @escaping () -> Void) -> some View {
        ActionCardRow(icon: Image.asset(icon), title: title, subtitle: subtitle, identifier: identifier, action: action)
    }
}

/// One card of a money-actions sheet: title and subtitle on the left, a 32pt template glyph on the
/// right. Shared by the group Send/Request sheet and Currency Info's More sheet.
struct ActionCardRow: View {

    let icon: Image
    let title: String
    let subtitle: String
    let identifier: String
    var fill: Color = Color.fillControl
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            HStack(spacing: 12) {
                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.appTextMedium)
                        .foregroundStyle(Color.textMain)
                    Text(subtitle)
                        .font(.appTextSmall)
                        .foregroundStyle(Color.textSecondary)
                }
                .multilineTextAlignment(.leading)

                Spacer(minLength: 12)

                icon
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: 32, height: 32)
                    .foregroundStyle(Color.textMain)
            }
            .padding(20)
            .frame(maxWidth: .infinity)
            .background(fill)
            .clipShape(RoundedRectangle(cornerRadius: 16, style: .continuous))
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .combine)
        .accessibilityIdentifier(identifier)
    }
}

// MARK: - Flow -

/// Request Money in a private group or a contact DM: a collection's amount keypad and a confirm.
struct PaymentRequestFlow: View {

    @Environment(SessionContainer.self) private var sessionContainer

    let conversationID: ConversationID
    var audience: PaymentRequestAudience = .group

    var body: some View {
        PaymentRequestCollectionFlowContent(sessionContainer: sessionContainer, conversationID: conversationID, audience: audience)
    }
}

/// A collection's Request Money: the amount keypad, then the confirm and Send Request. There is no
/// history, no people and no deadline.
private struct PaymentRequestCollectionFlowContent: View {

    @Environment(\.dismiss) private var dismiss

    @State private var viewModel: PaymentRequestCreateViewModel
    @State private var dialogItem: DialogItem?

    init(sessionContainer: SessionContainer, conversationID: ConversationID, audience: PaymentRequestAudience) {
        _viewModel = State(initialValue: PaymentRequestCreateViewModel(
            sessionContainer: sessionContainer,
            conversationID: conversationID,
            audience: audience
        ))
    }

    var body: some View {
        NavigationStack {
            PaymentRequestAmountScreen(viewModel: viewModel) {
                viewModel.prepareConfirm()
                dialogItem = confirm()
            }
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    CloseButton(action: { dismiss() })
                }
            }
            .dialog(item: $dialogItem)
        }
    }

    private func confirm() -> DialogItem {
        let amount = viewModel.amount?.formattedDroppingZeroFraction() ?? ""
        let audience = viewModel.audience
        return .info(title: audience.confirmTitle(amount: amount), subtitle: audience.confirmSubtitle) {
            DialogAction.standard("Send Request") {
                Task { await send() }
            }
            DialogAction.cancel()
        }
    }

    private func send() async {
        switch await viewModel.sendCollection() {
        case .sent:
            dismiss()
        case .failed(let copy):
            dialogItem = .alert(title: copy.title, subtitle: copy.subtitle) {
                DialogAction.okay(kind: .standard)
            }
        }
    }
}

// MARK: - Amount -

private struct PaymentRequestAmountScreen: View {

    @Bindable var viewModel: PaymentRequestCreateViewModel
    let next: () -> Void

    var body: some View {
        Background(color: .backgroundMain) {
            EnterAmountView(
                mode: .currency,
                enteredAmount: $viewModel.enteredAmount,
                subtitle: .hidden,
                actionState: .constant(viewModel.isSending ? .loading : .normal),
                actionEnabled: { _ in viewModel.canContinue && !viewModel.isSending },
                action: next,
                actionTitle: "Next"
            )
            .foregroundStyle(.textMain)
            .padding(20)
        }
        .ignoresSafeArea(.keyboard)
        .navigationTitle(viewModel.audience.amountTitle)
        .navigationBarTitleDisplayMode(.inline)
    }
}

extension Color {
    /// The fill of a payment-request row card on the page: white 6% in dark, Apple's quaternary fill in light.
    static let paymentRequestRowFill = Color(light: Color(r: 116, g: 116, b: 128, o: 0.08), dark: .white.opacity(0.06))
}
