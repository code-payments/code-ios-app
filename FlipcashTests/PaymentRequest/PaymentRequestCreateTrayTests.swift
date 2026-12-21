//
//  PaymentRequestCreateTrayTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
import FlipcashCore
import FlipcashUI
@testable import Flipcash

@MainActor
@Suite("Payment requests: the Request tray")
struct PaymentRequestCreateTrayTests {

    // MARK: - Pages -

    @Test("A group's tray runs Request Amount, What's It For?, New Request; a DM's skips the title")
    func pageOrder() {
        #expect(PaymentRequestCreateStep.amount.next(asksForTitle: true) == .title)
        #expect(PaymentRequestCreateStep.title.next(asksForTitle: true) == .review)
        #expect(PaymentRequestCreateStep.review.next(asksForTitle: true) == nil)

        #expect(PaymentRequestCreateStep.amount.next(asksForTitle: false) == .review)
        #expect(PaymentRequestCreateStep.review.next(asksForTitle: false) == nil)
    }

    @Test("Each page's header reads as the spec writes it")
    func headers() {
        #expect(PaymentRequestCreateStep.amount.headerTitle == "Request Amount")
        #expect(PaymentRequestCreateStep.title.headerTitle == "What's It For?")
        #expect(PaymentRequestCreateStep.review.headerTitle == "New Request")
    }

    @Test("What's It For? and New Request share one page, so the ticket unfolds in place; Request Amount has its own")
    func sharedTicketPage() {
        #expect(PaymentRequestCreateStep.title.page == PaymentRequestCreateStep.review.page)
        #expect(PaymentRequestCreateStep.amount.page != PaymentRequestCreateStep.title.page)
    }

    @Test("The amount flies between Request Amount and the ticket, and stays put from What's It For? to New Request")
    func morphEnds() {
        #expect(PaymentRequestCreateStep.amount.morphEnd == .entry)
        #expect(PaymentRequestCreateStep.title.morphEnd == .headline)
        #expect(PaymentRequestCreateStep.review.morphEnd == .headline)
        // A move flies only when the end changes: amount to title (group) or review (DM), and back.
        #expect(PaymentRequestCreateStep.amount.morphEnd != PaymentRequestCreateStep.amount.next(asksForTitle: true)?.morphEnd)
        #expect(PaymentRequestCreateStep.amount.morphEnd != PaymentRequestCreateStep.amount.next(asksForTitle: false)?.morphEnd)
        #expect(PaymentRequestCreateStep.title.morphEnd == PaymentRequestCreateStep.title.next(asksForTitle: true)?.morphEnd)
    }

    // MARK: - Title -

    @Test("Next on the title page stays off for an empty or whitespace title and turns on for a real one")
    func titleGatesNext() throws {
        let model = try createModel(audience: .group)
        model.enteredAmount = "46.60"

        #expect(model.canContinueFromTitle == false)
        model.enteredTitle = "   \n "
        #expect(model.canContinueFromTitle == false)
        model.enteredTitle = "Lift tickets"
        #expect(model.canContinueFromTitle == true)
        #expect(model.title == "Lift tickets")
    }

    @Test("The title field drops line breaks and stops at 100 scalars, so the capped title still validates")
    func titleInputIsCapped() {
        #expect(PaymentRequestTitleInput.capped("Lift\ntickets") == "Lifttickets")

        let long = String(repeating: "a", count: 140)
        let capped = PaymentRequestTitleInput.capped(long)
        #expect(capped.unicodeScalars.count == PaymentRequestTitleValidator.maxScalars)
        #expect(PaymentRequestTitleValidator().validate(capped) != nil)

        let short = "Dinner"
        #expect(PaymentRequestTitleInput.capped(short) == short)
    }

    // MARK: - Ticket preview -

    @Test("A group's preview reads Request, $46.60 each, the title, Nobody's paid yet, Collected $0.00, and no From line")
    func groupDraftTicket() {
        let ticket = PaymentRequestTicket.draft(
            amount: FiatAmount(value: Decimal(string: "46.6")!, currency: .usd),
            title: "Lift tickets",
            audience: .group
        )

        #expect(ticket.audience == .group)
        #expect(ticket.headline == .amount("$46.60 each"))
        #expect(ticket.title == "Lift tickets")
        #expect(ticket.from.isEmpty)
        #expect(ticket.status.text == "Nobody's paid yet")
        #expect(ticket.action == .collected(total: "$0.00"))
        #expect(ticket.spokenText == "Request, $46.60 each, Lift tickets, Nobody's paid yet, Collected $0.00")
    }

    @Test("A DM's preview reads Request, $46.60 with no each, no title, Not paid yet, no action, and no From line")
    func dmDraftTicket() {
        let ticket = PaymentRequestTicket.draft(
            amount: FiatAmount(value: Decimal(string: "46.6")!, currency: .usd),
            title: "ignored",
            audience: .counterpart(firstName: "Sam")
        )

        #expect(ticket.audience == .dm)
        #expect(ticket.headline == .amount("$46.60"))
        #expect(ticket.title == nil)
        #expect(ticket.from.isEmpty)
        #expect(ticket.status.text == "Not paid yet")
        #expect(ticket.action == PaymentRequestTicket.Action.none)
    }

    @Test("The sent ticket the flight lands on is the preview with its From line", arguments: [
        (PaymentRequestAudience.group, "From you · anyone in the group"),
        (PaymentRequestAudience.counterpart(firstName: "Sam"), "From you"),
    ])
    func sentTicketAddsFrom(audience: PaymentRequestAudience, from: String) {
        let amount = FiatAmount(value: Decimal(string: "46.6")!, currency: .usd)
        let draft = PaymentRequestTicket.draft(amount: amount, title: "Lift tickets", audience: audience)
        let sent = PaymentRequestTicket.sent(amount: amount, title: "Lift tickets", audience: audience)

        #expect(sent.from == from)
        #expect(sent == PaymentRequestTicket(
            audience: draft.audience,
            headline: draft.headline,
            title: draft.title,
            from: from,
            status: draft.status,
            action: draft.action
        ))
    }

    // MARK: - Swipe -

    @Test("A sent create leaves no error; a failed one keeps its copy for the page")
    func swipeOutcome() {
        #expect(PaymentRequestCreateSwipe.errorCopy(for: .sent) == nil)
        #expect(PaymentRequestCreateSwipe.errorCopy(for: .failed(PaymentRequestCreateViewModel.networkError)) == PaymentRequestCreateViewModel.networkError)
    }

    @Test("A DM's swipe makes one create with no text; a failure keeps the amount for the next swipe")
    func dmSwipeCreatesOnceWithNoText() async throws {
        let server = CreateServer()
        let model = try createModel(audience: .counterpart(firstName: "Sam"), server: server)
        model.enteredAmount = "46.60"
        model.prepareConfirm()

        #expect(await model.sendCollection() == .failed(PaymentRequestCreateViewModel.networkError))

        #expect(server.collections.count == 1)
        #expect(server.collections.first?.text == nil)
        #expect(model.enteredAmount == "46.60")
    }

    // MARK: - Helpers -

    @MainActor
    private final class CreateServer {
        var collections: [GroupPaymentRequest.Collection] = []
    }

    private func createModel(audience: PaymentRequestAudience, server: CreateServer = CreateServer()) throws -> PaymentRequestCreateViewModel {
        let container = try SessionContainer.makeTest(holdings: [])
        let store = PaymentRequests(
            getChatPage: { _, _, _ in [] },
            getRequest: { _ in throw ErrorGetPaymentRequest.unknown },
            createCollection: { _, _, _, collection in
                server.collections.append(collection)
                throw ErrorCreatePaymentRequest.transportFailure
            }
        )
        return PaymentRequestCreateViewModel(
            ratesController: container.ratesController,
            conversationController: container.conversationController,
            requests: store,
            conversationID: .test(2),
            audience: audience
        )
    }
}
