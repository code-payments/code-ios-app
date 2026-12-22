//
//  PaymentRequestCreateTray.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashCore
import FlipcashUI

/// A page of the Request tray.
enum PaymentRequestCreateStep: Hashable {
    /// Request Amount: the keypad.
    case amount
    /// What's It For?: the title, a group's only.
    case title
    /// New Request: the ticket preview and Swipe to Request.
    case review

    /// The tray's header for the page.
    var headerTitle: String {
        switch self {
        case .amount: "Request Amount"
        case .title:  "What's It For?"
        case .review: "New Request"
        }
    }

    /// The page the step shows: What's It For? and New Request share the ticket's, so the ticket
    /// unfolds in place under the same head instead of crossfading to a new one.
    var page: PaymentRequestCreateStep {
        self == .amount ? .amount : .review
    }

    /// Where the step shows the amount: typed large on Request Amount, then in the ticket's top
    /// row, which the amount flies to and back from as the page changes.
    var morphEnd: TrayTextMorphEnd {
        switch self {
        case .amount:          .entry
        case .title, .review:  .headline
        }
    }

    /// The page Next moves to: a group goes amount, title, review; a DM, which has no title, goes
    /// amount, review. Nil on the last page.
    func next(asksForTitle: Bool) -> PaymentRequestCreateStep? {
        switch self {
        case .amount: asksForTitle ? .title : .review
        case .title:  .review
        case .review: nil
        }
    }
}

/// What the Request tray shows for a create the swipe ran.
enum PaymentRequestCreateSwipe {

    /// The copy a failed create leaves on the review page, or nil when it went out. A failure is
    /// thrown on as ``SwipeControlFailure`` so the thumb plays its failure and comes back.
    static func errorCopy(for outcome: PaymentRequestCreateViewModel.Outcome) -> PaymentRequestCreateViewModel.DialogCopy? {
        switch outcome {
        case .sent:              nil
        case .failed(let copy):  copy
        }
    }
}

extension PaymentRequestTicket {

    /// The ticket the review page previews for a request not yet sent: ``sent(amount:title:audience:)``
    /// without its From line, which only the chat's ticket draws (node 15890:14997).
    static func draft(amount: FiatAmount, title: String?, audience: PaymentRequestAudience) -> PaymentRequestTicket {
        let sent = sent(amount: amount, title: title, audience: audience)
        return PaymentRequestTicket(
            audience: sent.audience,
            headline: sent.headline,
            title: sent.title,
            from: "",
            status: sent.status,
            action: sent.action
        )
    }

    /// The ticket its row draws once sent, which the ticket flight lands on: the requester's own
    /// reading with nobody paid, `amount` with two decimals ("each" in a group), in a group `title`,
    /// and the From line.
    static func sent(amount: FiatAmount, title: String?, audience: PaymentRequestAudience) -> PaymentRequestTicket {
        let amountText = amount.formatted(minimumFractionDigits: 2)
        switch audience {
        case .group:
            return PaymentRequestTicket(
                audience: .group,
                headline: .amount("\(amountText) each"),
                title: title,
                from: "From you · anyone in the group",
                status: .group(paidCount: 0, paidPayers: []),
                action: .collected(total: FiatAmount(value: 0, currency: amount.currency).formatted(minimumFractionDigits: 2))
            )
        case .counterpart:
            return PaymentRequestTicket(
                audience: .dm,
                headline: .amount(amountText),
                title: nil,
                from: "From you",
                status: .dm(isPaid: false),
                action: .none
            )
        }
    }
}

/// Request in a private group or a tip DM, as one tray: Request Amount, then What's It For? in a
/// group, then New Request with the ticket and Swipe to Request. X steps back a page, keeping what
/// was typed, and closes the tray from the amount.
struct PaymentRequestCreateTray: View {

    @Environment(SessionContainer.self) private var sessionContainer

    let conversationID: ConversationID
    let audience: PaymentRequestAudience

    var body: some View {
        PaymentRequestCreateTrayContent(sessionContainer: sessionContainer, conversationID: conversationID, audience: audience)
    }
}

private struct PaymentRequestCreateTrayContent: View {

    @Environment(\.dismiss) private var dismiss
    @Environment(\.trayExit) private var trayExit
    @Environment(\.ticketFlight) private var ticketFlight
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var viewModel: PaymentRequestCreateViewModel
    @State private var flow = TrayFlow(root: PaymentRequestCreateStep.amount)
    /// The last create's failure, shown on the review page until the next swipe or a step back.
    @State private var error: PaymentRequestCreateViewModel.DialogCopy?
    /// The review ticket's frame on screen, where the sent ticket takes off from.
    @State private var ticketFrame: CGRect = .zero
    /// Set once the flier draws the sent ticket, which hides the tray's own.
    @State private var isTicketLifted = false

    private let currency: CurrencyCode

    init(sessionContainer: SessionContainer, conversationID: ConversationID, audience: PaymentRequestAudience) {
        _viewModel = State(initialValue: PaymentRequestCreateViewModel(
            sessionContainer: sessionContainer,
            conversationID: conversationID,
            audience: audience
        ))
        currency = sessionContainer.ratesController.balanceCurrency
    }

    var body: some View {
        TrayStack(
            flow: flow,
            icon: { _ in nil },
            headerTitle: { $0.headerTitle },
            expectsKeyboard: { $0 == .title },
            pageIdentity: { $0.page },
            actions: actions(for:)
        ) { step in
            page(for: step)
        }
        // Reduce Motion keeps each page's plain fade; nothing flies.
        .trayTextMorph(active: flow.current.morphEnd, isEnabled: !reduceMotion)
        .interactiveDismissDisabled(viewModel.isSending)
        .swipeLeavesOnSuccess()
        // A tray closed mid-send never lands, so whatever the chat held goes through as it is.
        .onDisappear { ticketFlight?.disarm() }
        .onChange(of: flow.current) {
            if flow.current != .review { error = nil }
        }
    }

    // MARK: - Actions -

    private func actions(for step: PaymentRequestCreateStep) -> [TrayAction] {
        switch step {
        case .amount:
            return [TrayAction("Next", isEnabled: viewModel.canContinue) { advance(from: .amount) }]
        case .title:
            return [TrayAction("Next", isEnabled: viewModel.canContinueFromTitle) { advance(from: .title) }]
        case .review:
            return [
                TrayAction(
                    swipe: "Swipe to Request",
                    isEnabled: viewModel.canContinue && viewModel.canContinueFromTitle,
                    action: send,
                    completion: finish
                ),
            ]
        }
    }

    /// Carries the tray off on its own spring, then dismisses with no animation of its own, so the
    /// sheet's stock slide doesn't play over a tray that has already left.
    private func finish() async {
        guard flow.upcoming.isEmpty else {
            // No ticket flies here, so the chat's hold ends now rather than at its safety limit.
            ticketFlight?.disarm()
            flow.finish { dismiss() }
            return
        }
        let dismissQuietly: @MainActor () -> Void = {
            var transaction = Transaction()
            transaction.disablesAnimations = true
            withTransaction(transaction) { dismiss() }
        }
        guard let ticketFlight, let ticket, let sentTicket else {
            self.ticketFlight?.disarm()
            await trayExit(reduceMotion: reduceMotion)
            dismissQuietly()
            return
        }
        await ticketFlight.land(
            ticket: ticket,
            as: sentTicket,
            from: ticketFrame,
            fill: .paymentRequestRowFill,
            reduceMotion: reduceMotion,
            lift: { isTicketLifted = true },
            exit: { await trayExit(reduceMotion: reduceMotion) },
            dismiss: dismissQuietly
        )
    }

    private func advance(from step: PaymentRequestCreateStep) {
        guard let next = step.next(asksForTitle: viewModel.asksForTitle) else { return }
        if next == .review {
            viewModel.prepareConfirm()
        }
        flow.push(next)
    }

    /// Runs the create once per completed swipe; a failure leaves its copy on the page and plays the
    /// swipe's failure, keeping the tray, the amount and the title.
    private func send() async throws {
        error = nil
        // The row this send inserts waits for the ticket to fly to it.
        // Its settling is also when the one-time notification ask may appear: after the ticket has
        // landed, not over its flight.
        // A flight still landing an earlier request refuses the arming and will report nothing, so
        // this send asks on acceptance like any other.
        let armed = ticketFlight?.arm(settled: { [viewModel] in viewModel.landingDidSettle() }) ?? false
        let outcome = await viewModel.sendCollection(awaitsLanding: armed)
        if let copy = PaymentRequestCreateSwipe.errorCopy(for: outcome) {
            ticketFlight?.disarm()
            error = copy
            throw SwipeControlFailure()
        }
    }

    // MARK: - Pages -

    @ViewBuilder
    private func page(for step: PaymentRequestCreateStep) -> some View {
        switch step {
        case .amount:
            TrayPage {
                TrayAmountEntry(
                    amount: $viewModel.enteredAmount,
                    currency: currency,
                    caption: viewModel.asksForTitle ? "Per person" : nil
                )
            }
        case .title, .review:
            // One page for both steps (see ``PaymentRequestCreateStep/page``): the ticket's head
            // stays where it is while its foot unfolds under it.
            TrayPage {
                VStack(alignment: .leading, spacing: 12) {
                    PaymentRequestDraftTicketView(
                        headline: ticket?.headline ?? .amount(""),
                        title: $viewModel.enteredTitle,
                        ticket: ticket,
                        isUnfolded: step == .review,
                        fill: .paymentRequestRowFill,
                        prompt: PaymentRequestCreateStep.title.headerTitle
                    )
                    .onChange(of: viewModel.enteredTitle) { _, newValue in
                        viewModel.enteredTitle = PaymentRequestTitleInput.capped(newValue)
                    }
                    .opacity(isTicketLifted ? 0 : 1)
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .global) } action: { ticketFrame = $0 }
                    if step == .review, let error {
                        PaymentRequestCreateErrorText(copy: error)
                    }
                }
            }
        }
    }

    private var ticket: PaymentRequestTicket? {
        viewModel.amount.map { .draft(amount: $0, title: viewModel.title, audience: viewModel.audience) }
    }

    private var sentTicket: PaymentRequestTicket? {
        viewModel.amount.map { .sent(amount: $0, title: viewModel.title, audience: viewModel.audience) }
    }
}

// MARK: - Title -

/// What the title field lets through.
enum PaymentRequestTitleInput {

    /// `input` with no line breaks, cut to the title's limit of Unicode scalars, so typing past it
    /// does nothing rather than turning Next off.
    static func capped(_ input: String) -> String {
        let singleLine = input.replacingOccurrences(of: "\n", with: "")
        let limit = PaymentRequestTitleValidator.maxScalars
        guard singleLine.unicodeScalars.count > limit else { return singleLine }
        var scalars = String.UnicodeScalarView()
        scalars.append(contentsOf: singleLine.unicodeScalars.prefix(limit))
        return String(scalars)
    }
}

// MARK: - Error -

/// A failed create's copy under the ticket, in place of today's alert, which would stack a tray on
/// this one.
private struct PaymentRequestCreateErrorText: View {

    let copy: PaymentRequestCreateViewModel.DialogCopy

    var body: some View {
        VStack(alignment: .leading, spacing: 2) {
            Text(copy.title)
                .font(.appTextMedium)
            Text(copy.subtitle)
                .font(.appTextSmall)
        }
        .foregroundStyle(Color.textError)
        .frame(maxWidth: .infinity, alignment: .leading)
        .accessibilityElement(children: .combine)
    }
}
