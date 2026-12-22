//
//  PaymentRequestTicketTests.swift
//  FlipcashCoreTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import Foundation
@testable import FlipcashCore

@Suite("Request ticket: copy for the six thread states, group and DM")
struct PaymentRequestTicketTests {

    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let copy = PaymentRequestCopy(displayCurrency: .usd, rates: [:])
    private let me = UUID()
    private let sam = UUID()
    private let alex = UUID()

    private func request(
        kind: GroupPaymentRequest.Kind,
        creator: UserID,
        status: GroupPaymentRequest.Status = .open,
        endsAt: Date? = nil,
        paidCount: Int = 0,
        nativeAmountPaid: Double = 0,
        summary: Bool = true
    ) -> GroupPaymentRequest {
        GroupPaymentRequest(
            id: PaymentRequestID(data: Data(repeating: 7, count: 32)),
            creator: creator,
            createdAt: now.addingTimeInterval(-60),
            status: status,
            closedAt: status == .closed ? now : nil,
            version: 1,
            kind: kind,
            chatID: ConversationID(data: Data(repeating: 1, count: 32)),
            split: nil,
            collection: .init(text: nil, currency: "usd", endsAt: endsAt, paymentAmount: .fixed(.init(nativeAmount: 46.60))),
            payerSummary: summary ? .init(payerCount: 3, paidCount: paidCount, nativeAmountDue: 0, nativeAmountPaid: nativeAmountPaid) : nil
        )
    }

    private func paid(_ id: UserID) -> GroupPaymentRequest.Payer {
        .init(userID: id, nativeAmountDue: 0, nativeAmountPaid: 46.60, status: .paid(paidAt: nil, settlement: .intent(Data([1]))))
    }

    private func unpaid(_ id: UserID) -> GroupPaymentRequest.Payer {
        .init(userID: id, nativeAmountDue: 0, nativeAmountPaid: 0, status: .unpaid)
    }

    private func ticket(
        _ request: GroupPaymentRequest,
        title: String? = "Dinner",
        paidPayers: [GroupPaymentRequest.Payer] = [],
        viewerPayer: GroupPaymentRequest.Payer? = nil
    ) throws -> PaymentRequestTicket {
        try #require(copy.ticket(request, viewer: me, requesterFirstName: "Sam", title: title,
                                 paidPayers: paidPayers, viewerPayer: viewerPayer, now: now,
                                 locale: Locale(identifier: "en_US"), timeZone: TimeZone(secondsFromGMT: -5 * 3600)!))
    }

    // MARK: - Owe -

    @Test("Owe, group: amount each, title, From Sam to the group, Pay button")
    func oweGroup() throws {
        let t = try ticket(request(kind: .groupChat, creator: sam), viewerPayer: unpaid(me))
        #expect(t.audience == .group)
        #expect(t.headline == .amount("$46.60 each"))
        #expect(t.title == "Dinner")
        #expect(t.from == "From Sam · anyone in the group")
        #expect(t.status.text == "Nobody's paid yet")
        #expect(t.action == .pay(label: "Pay $46.60"))
        #expect(t.spokenText == "Request, $46.60 each, Dinner, From Sam · anyone in the group, Nobody's paid yet, Pay $46.60")
    }

    @Test("Owe, DM: bare amount, no title, From Sam, Not paid yet, Pay button")
    func oweDm() throws {
        let t = try ticket(request(kind: .dm, creator: sam))
        #expect(t.audience == .dm)
        #expect(t.headline == .amount("$46.60"))
        #expect(t.title == nil)
        #expect(t.from == "From Sam")
        #expect(t.status == .dm(isPaid: false))
        #expect(t.status.text == "Not paid yet")
        #expect(t.action == .pay(label: "Pay $46.60"))
    }

    @Test("A group viewer whose payer row hasn't been read yet is offered no Pay button")
    func unknownViewerHasNoPay() throws {
        let t = try ticket(request(kind: .groupChat, creator: sam), viewerPayer: nil)
        #expect(t.action == .none)
    }

    @Test("A DM with no payer summary yet offers no Pay button")
    func dmWithoutSummaryHasNoPay() throws {
        let t = try ticket(request(kind: .dm, creator: sam, summary: false))
        #expect(t.action == .none)
    }

    // MARK: - Paid -

    @Test("Paid, group: You paid, the count and the payers' faces")
    func paidGroup() throws {
        let t = try ticket(request(kind: .groupChat, creator: sam, paidCount: 2, nativeAmountPaid: 93.20),
                           paidPayers: [paid(me), paid(alex)], viewerPayer: paid(me))
        #expect(t.headline == .amount("$46.60 each"))
        #expect(t.status == .group(paidCount: 2, paidPayers: [me, alex]))
        #expect(t.status.text == "2 paid")
        #expect(t.action == .paid(amount: "$46.60", paidOn: nil))
    }

    @Test("Paid, DM: the paid summary is enough to read You paid")
    func paidDm() throws {
        let t = try ticket(request(kind: .dm, creator: sam, paidCount: 1, nativeAmountPaid: 46.60))
        #expect(t.status.text == "Paid")
        #expect(t.action == .paid(amount: "$46.60", paidOn: nil))
    }

    // MARK: - Own -

    @Test("Own, group: From you, Collected over the running total")
    func ownGroup() throws {
        let t = try ticket(request(kind: .groupChat, creator: me, paidCount: 1, nativeAmountPaid: 46.60), paidPayers: [paid(alex)])
        #expect(t.from == "From you · anyone in the group")
        #expect(t.status.text == "1 paid")
        #expect(t.action == .collected(total: "$46.60"))
    }

    @Test("Own, DM: From you, the status, and no action")
    func ownDm() throws {
        let t = try ticket(request(kind: .dm, creator: me, paidCount: 1, nativeAmountPaid: 46.60))
        #expect(t.from == "From you")
        #expect(t.status.text == "Paid")
        #expect(t.action == .none)
    }

    // MARK: - Landed (nobody has paid yet) -

    @Test("Just landed, group: Nobody's paid yet and the requester has collected nothing")
    func landedGroup() throws {
        let t = try ticket(request(kind: .groupChat, creator: me))
        #expect(t.status == .group(paidCount: 0, paidPayers: []))
        #expect(t.status.text == "Nobody's paid yet")
        #expect(t.action == .collected(total: "$0.00"))
    }

    @Test("Just landed, DM: Not paid yet")
    func landedDm() throws {
        let t = try ticket(request(kind: .dm, creator: me))
        #expect(t.status.text == "Not paid yet")
        #expect(t.action == .none)
    }

    @Test("Only a closed ticket dates the viewer's own payment", arguments: [GroupPaymentRequest.Kind.groupChat, .dm])
    func closedPaymentDate(kind: GroupPaymentRequest.Kind) throws {
        // Nov 22 in UTC, still Nov 21 in the viewer's time zone.
        let date = try #require(ISO8601DateFormatter().date(from: "2026-11-22T02:00:00Z"))
        let row = GroupPaymentRequest.Payer(userID: me, nativeAmountDue: 0, nativeAmountPaid: 46.60,
                                            status: .paid(paidAt: date, settlement: .manual))
        let closed = request(kind: kind, creator: sam, status: .closed, paidCount: 1)
        let expected = "Nov 21"
        let expired = request(kind: kind, creator: sam, endsAt: now.addingTimeInterval(-1), paidCount: 1)
        #expect(try ticket(expired, viewerPayer: row).action == .paid(amount: "$46.60", paidOn: expected))
        #expect(try ticket(closed, viewerPayer: row).action == .paid(amount: "$46.60", paidOn: expected))
        #expect(try ticket(closed, paidPayers: [paid(alex), row], viewerPayer: paid(me)).action == .paid(amount: "$46.60", paidOn: expected))
        #expect(try ticket(closed, paidPayers: [paid(alex)], viewerPayer: paid(me)).action == .paid(amount: "$46.60", paidOn: nil))
        #expect(try ticket(request(kind: kind, creator: sam, paidCount: 1), viewerPayer: row).action == .paid(amount: "$46.60", paidOn: nil))
    }

    // MARK: - Closed -

    @Test("Closed, group: Closed headline, a payer who didn't pay gets no action", arguments: [
        GroupPaymentRequest.Status.closed, .open,
    ])
    func closedGroup(status: GroupPaymentRequest.Status) throws {
        // An open request past its end reads as Closed too.
        let endsAt: Date? = status == .open ? now.addingTimeInterval(-1) : nil
        let t = try ticket(request(kind: .groupChat, creator: sam, status: status, endsAt: endsAt, paidCount: 1),
                           paidPayers: [paid(alex)], viewerPayer: unpaid(me))
        #expect(t.headline == .closed)
        #expect(t.headline.text == "Closed")
        #expect(t.status.text == "1 paid")
        #expect(t.action == .none)
    }

    @Test("Closed, group: a payer who paid still reads You paid")
    func closedGroupPaid() throws {
        let t = try ticket(request(kind: .groupChat, creator: sam, status: .closed, paidCount: 1),
                           paidPayers: [paid(me)], viewerPayer: paid(me))
        #expect(t.headline == .closed)
        #expect(t.action == .paid(amount: "$46.60", paidOn: nil))
    }

    @Test("Closed, DM: unpaid reads Not paid yet with no action; paid reads You paid")
    func closedDm() throws {
        let unpaidTicket = try ticket(request(kind: .dm, creator: sam, status: .closed))
        #expect(unpaidTicket.headline == .closed)
        #expect(unpaidTicket.status.text == "Not paid yet")
        #expect(unpaidTicket.action == .none)

        let paidTicket = try ticket(request(kind: .dm, creator: sam, status: .closed, paidCount: 1))
        #expect(paidTicket.headline == .closed)
        #expect(paidTicket.action == .paid(amount: "$46.60", paidOn: nil))
    }

    // MARK: - Untitled -

    @Test("Untitled, group: no title line, for nil, empty and blank titles", arguments: [nil, "", "   "] as [String?])
    func untitledGroup(title: String?) throws {
        let t = try ticket(request(kind: .groupChat, creator: sam), title: title, viewerPayer: unpaid(me))
        #expect(t.title == nil)
        #expect(t.spokenText == "Request, $46.60 each, From Sam · anyone in the group, Nobody's paid yet, Pay $46.60")
    }

    @Test("Untitled, DM: a DM never shows a title, even when one is given")
    func untitledDm() throws {
        let t = try ticket(request(kind: .dm, creator: sam), title: "Dinner")
        #expect(t.title == nil)
    }

    @Test("With no viewer the ticket offers no action, so a requester is never asked to pay", arguments: [
        GroupPaymentRequest.Kind.groupChat, .dm,
    ])
    func noViewerHasNoAction(kind: GroupPaymentRequest.Kind) throws {
        let t = try #require(copy.ticket(request(kind: kind, creator: me, paidCount: 1), viewer: nil, requesterFirstName: "Sam",
                                         title: nil, paidPayers: [], viewerPayer: unpaid(me), now: now))
        #expect(t.action == .none)
    }

    // MARK: - Not a ticket -

    @Test("A split has no ticket")
    func splitHasNoTicket() {
        let split = GroupPaymentRequest(
            id: PaymentRequestID(data: Data(repeating: 7, count: 32)),
            creator: sam, createdAt: now, status: .open, closedAt: nil, version: 1,
            chatID: nil, split: .init(text: nil, currency: "usd", endsAt: nil, shares: []), collection: nil
        )
        #expect(copy.ticket(split, viewer: me, requesterFirstName: "Sam", title: nil, paidPayers: [], viewerPayer: nil, now: now) == nil)
    }
}
