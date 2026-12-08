//
//  MentionInviteTray.swift
//  Flipcash
//

import SwiftUI
import FlipcashCore
import FlipcashUI

/// The invite trays for `presented`, one person at a time in one sheet (A1 node 15227:2244, B1
/// node 15231:2686).
struct MentionInviteTray: View {

    let offers: MentionInviteOffers
    let presented: MentionInviteOffers.Presented
    /// Opens `mint`'s deposit screen once the sheet is gone, for `Add More Cash`.
    let onDeposit: (PublicKey) -> Void

    private var flow: TrayFlow<MentionInviteOffer> { presented.flow }

    var body: some View {
        TrayStack(flow: flow, actions: actions) { offer in
            MentionInvitePage(offer: offer, onDeposit: deposit)
        }
    }

    private func actions(for offer: MentionInviteOffer) -> [TrayAction] {
        switch offer.phase {
        case .paymentUnknown, .paymentSent:
            return []
        case .ready, .sending, .sent:
            break
        }
        switch offer.route {
        case .existing, .freeStart:
            return [
                TrayAction("Not Now", role: .secondary, isEnabled: offer.phase == .ready) {
                    offers.finish(offer)
                },
                TrayAction("Send Invite", state: buttonState(offer.phase), failure: offer.failure) {
                    Task { await offers.sendFree(offer) }
                },
            ]
        case .paidStart:
            return [
                TrayAction(
                    swipe: "Swipe to Invite",
                    retry: SwipeControl.Retry(title: MentionInviteOffers.Copy.tryAgain, announcement: MentionInviteOffers.Copy.failure),
                    isEnabled: offer.payment?.amount != nil,
                    action: { try await offers.sendPaid(offer) },
                    completion: { offers.finish(offer) }
                ),
            ]
        }
    }

    private func buttonState(_ phase: MentionInviteOffer.Phase) -> ButtonState {
        switch phase {
        case .sending: .loading
        case .sent: .success
        case .ready, .paymentUnknown, .paymentSent: .normal
        }
    }

    private func deposit(_ mint: PublicKey) {
        offers.leave()
        onDeposit(mint)
    }

    /// The token chip's name: "Cash" for USDF, otherwise the currency's own name.
    static func tokenName(mint: PublicKey, name: String) -> String {
        mint == .usdf ? "Cash" : name
    }
}

/// One person's tray page: the question, and for a Paid start the fee line; or the static text a
/// payment with no clear end leaves (B5 node 15231:3188, B7 node 15263:4598).
private struct MentionInvitePage: View {

    let offer: MentionInviteOffer
    let onDeposit: (PublicKey) -> Void

    var body: some View {
        switch offer.phase {
        case .paymentUnknown:
            TrayPage(title: "Payment Status Unknown", message: "Check Activity for the result")
        case .paymentSent:
            TrayPage(title: "Payment Sent", message: "Check the chat for the invite")
        case .ready, .sending, .sent:
            TrayPage(title: "Send Invite to @\(offer.typedName)?", message: "They aren\u{2019}t in this group yet") {
                if let payment = offer.payment, let amount = payment.amount {
                    MentionInviteFeeLine(payment: payment, amount: amount, onDeposit: onDeposit)
                }
            }
        }
    }
}

/// `{fee} to start a chat`, with the token selector on the same line, held at 20% while a send is out.
private struct MentionInviteFeeLine: View {

    let payment: any MentionInvitePaying
    let amount: FiatAmount
    let onDeposit: (PublicKey) -> Void

    @State private var isShowingPicker = false

    @Environment(\.traySendInFlight) private var isSending

    var body: some View {
        // Large text stacks the chip under the fee rather than wrapping the token's name.
        ViewThatFits(in: .horizontal) {
            HStack {
                fee
                Spacer(minLength: 8)
                selector
            }
            VStack(alignment: .leading, spacing: 8) {
                fee
                selector
            }
            .frame(maxWidth: .infinity, alignment: .leading)
        }
        .task { await payment.prewarm() }
        // `Add More Cash` on the shortfall dialog asks for a deposit screen.
        .onChange(of: payment.depositMint) { _, mint in
            guard let mint else { return }
            payment.depositMint = nil
            onDeposit(mint)
        }
        .sheet(isPresented: $isShowingPicker) {
            let options = payment.paymentOptions
            CurrencyPickerSheet(
                options: options,
                selectedMint: payment.selectedBalance?.stored.mint ?? .usdf,
                onSelect: { mint in
                    if let balance = options.first(where: { $0.stored.mint == mint }) {
                        payment.select(balance)
                    }
                    isShowingPicker = false
                }
            )
        }
    }

    private var fee: some View {
        Text("\(amount.formatted()) to start a chat")
            .font(.appTextSmall)
            .foregroundStyle(Color.textSecondary)
    }

    private var selector: some View {
        TokenSelectorButton(
            selectedBalance: payment.selectedBalance,
            name: payment.selectedBalance.map { MentionInviteTray.tokenName(mint: $0.stored.mint, name: $0.stored.name) }
        ) {
            isShowingPicker = true
        }
        .buttonStyle(TokenChipStyle())
        .id(payment.selectedBalance?.stored.mint)
        .opacity(isSending ? 0.2 : 1)
        .disabled(isSending)
    }
}
