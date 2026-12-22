//
//  PaymentRequestTicketStateTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
import FlipcashStore
import SwiftUI
@testable import FlipcashUI
@testable import Flipcash

/// The ticket a payer sees through the store, as the reads that feed it land.
@MainActor
@Suite("Request ticket: a group payer's ticket through the store")
struct PaymentRequestTicketStateTests {

    private let requestID = PaymentRequestID(data: Data([4]))
    private let chat = ConversationID(data: Data(repeating: 0x0E, count: 32))
    private let now = Date(timeIntervalSince1970: 1_800_000_000)
    private let creator = UUID()
    private let viewer = UUID()
    private let copy = PaymentRequestCopy(displayCurrency: .usd, rates: [:])

    @MainActor
    private final class Server {
        var isPaid = false
        var paidCount = 0
        var version: UInt64 = 1
    }

    private func collection(_ server: Server, text: GroupPaymentRequest.Text? = nil) -> GroupPaymentRequest {
        GroupPaymentRequest(
            id: requestID,
            creator: creator,
            createdAt: now.addingTimeInterval(-60),
            status: .open,
            closedAt: nil,
            version: server.version,
            chatID: chat,
            split: nil,
            collection: .init(text: text, currency: "usd", endsAt: nil, paymentAmount: .fixed(.init(nativeAmount: 46.60))),
            payerSummary: .init(payerCount: 3, paidCount: server.paidCount, nativeAmountDue: 0, nativeAmountPaid: 46.60 * Double(server.paidCount))
        )
    }

    private func paidRow() -> GroupPaymentRequest.Payer {
        .init(userID: viewer, nativeAmountDue: 0, nativeAmountPaid: 46.60, status: .paid(paidAt: now, settlement: .intent(Data(repeating: 9, count: 32))))
    }

    private func store(_ server: Server, database: Database? = nil) -> PaymentRequests {
        PaymentRequests(
            getChatPage: { _, _, _ in [] },
            getRequest: { _ in (self.collection(server), nil, server.isPaid ? self.paidRow() : nil) },
            getPaidPayers: { _, _ in (server.isPaid ? [self.paidRow()] : [], server.version) },
            database: database
        )
    }

    private func ticket(_ store: PaymentRequests) throws -> PaymentRequestTicket {
        guard case .card(let card) = store.cardState(for: requestID, in: chat, sentBy: creator, copy: copy, now: now,
                                                     viewer: viewer, requesterFirstName: "Sam") else {
            Issue.record("expected a card")
            throw CancellationError()
        }
        return try #require(card.ticket)
    }

    @Test("Logout through the authenticator clears the signed-in ticket preview")
    func logoutClearsTicketPreview() throws {
        let session = SessionContainer.mock
        let server = Server()
        server.paidCount = 1
        let payment = try #require(PaymentRequestTicket.Payment(paidRow()))
        try session.database.upsertPaymentRequests([collection(server)])
        try session.database.storeTicketPayers([payment], for: requestID, version: server.version)
        try #require(session.database.paymentRequestTickets(in: chat).first?.payers == [payment])

        let priorEmail = CoinbaseOrderEmail.unverifiedEmail
        defer { CoinbaseOrderEmail.unverifiedEmail = priorEmail }
        SessionAuthenticator(container: .mock, loggedIn: session).logout()

        #expect(try session.database.paymentRequestTickets(in: chat).first?.payers == [])
    }

    @Test("A poll advancing the summary keeps the known payments on relaunch")
    func pollBeforeRelaunch() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let server = Server()
        server.isPaid = true
        server.paidCount = 1
        let first = store(server, database: database)
        try await first.refreshDetails(requestID)
        server.version = 2
        first.ingest([collection(server)])
        let reopened = store(server, database: database)
        await reopened.hydrate(chat)
        #expect(try ticket(reopened) == ticket(first))
        #expect(reopened.payers.hasPaid(requestID, viewer: viewer) == nil)
    }

    @Test("Failed payer lookup leaves the count and Pay visible")
    func payerFailure() async throws {
        let server = Server()
        server.paidCount = 1
        let store = PaymentRequests(
            getChatPage: { _, _, _ in [] },
            getRequest: { _ in (self.collection(server), nil, nil) },
            getPaidPayers: { _, _ in throw URLError(.timedOut) }
        )
        try await store.refreshDetails(requestID)
        let card = try ticket(store)
        #expect(card.status.text == "1 paid")
        #expect(card.action == .pay(label: "Pay $46.60"))
        let rendered = try #require(TicketSnapshot(ticket: card, width: ChatStyle.ticketWidth,
            traits: UITraitCollection(userInterfaceStyle: .light), scale: 1))
        for element in [TicketElement.status, .action] {
            let image = try #require(rendered.images[element])
            let pixels = try #require(image.dataProvider?.data)
            let bytes = try #require(CFDataGetBytePtr(pixels))
            #expect((0..<CFDataGetLength(pixels)).contains { bytes[$0] != 0 }, "Missing \(element)")
        }
    }

    @Test("A relaunch draws the complete paid ticket before the next read")
    func paidOnRelaunch() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let server = Server()
        server.isPaid = true
        server.paidCount = 1
        let first = store(server, database: database)
        try await first.refreshDetails(requestID)

        let reopened = store(server, database: database)
        await reopened.hydrate(chat)
        #expect(try ticket(reopened) == ticket(first))
        #expect(reopened.payers.hasPaid(requestID, viewer: viewer) == nil)

        server.version = 2
        server.isPaid = false
        server.paidCount = 0
        try await reopened.refreshDetails(requestID)
        #expect(try ticket(reopened).action == .pay(label: "Pay $46.60"))
        #expect(try ticket(reopened).status == .group(paidCount: 0, paidPayers: []))
    }

    @Test("A stale page cannot replace new ticket rows, and logout removes the preview")
    func previewLifetime() async throws {
        let (database, url) = try Database.makeTemp()
        defer { Database.removeTemp(at: url) }
        let server = Server()
        server.isPaid = true
        server.paidCount = 1
        server.version = 2
        let active = store(server, database: database)
        try await active.refreshDetails(requestID)
        try database.storeTicketPayers([], for: requestID, version: 1)
        let preview = try #require(database.paymentRequestTickets(in: chat).first)
        #expect(preview.payers.map(\.userID) == [viewer])

        let other = store(server, database: database)
        await other.hydrate(chat)
        other.payers.record(page: [], version: 3, for: requestID)
        #expect(try ticket(other).status == .group(paidCount: 1, paidPayers: []))
        #expect(try ticket(other).action == .none)

        active.prepareForLogout()
        try await active.refreshDetails(requestID)
        let cleared = try #require(database.paymentRequestTickets(in: chat).first)
        #expect(cleared.payers.isEmpty)
    }

    @Test("A stored copy offers no Pay until a read says the viewer hasn't paid, then offers Pay")
    func payAppearsAfterRead() async throws {
        let server = Server()
        let store = store(server)
        store.ingest([collection(server)])
        #expect(try ticket(store).action == .none)

        try await store.refreshDetails(requestID)
        #expect(try ticket(store).action == .pay(label: "Pay $46.60"))
    }

    @Test("A viewer the read says has paid reads You paid, with their face in the paid list")
    func paidAfterRead() async throws {
        let server = Server()
        server.isPaid = true
        server.paidCount = 1
        let store = store(server)

        try await store.refreshDetails(requestID)
        let ticket = try ticket(store)
        #expect(ticket.action == .paid(amount: "$46.60", paidOn: nil))
        #expect(ticket.status == .group(paidCount: 1, paidPayers: [viewer]))
    }

    @Test("A newer copy of the request raises the count without another payers read")
    func countFollowsNewerCopy() async throws {
        let server = Server()
        let store = store(server)
        try await store.refreshDetails(requestID)

        server.version = 2
        server.paidCount = 2
        store.ingest([collection(server)])
        #expect(try ticket(store).status.text == "2 paid")
    }

    @Test("R26: a sealed group ticket draws its title redacted, sized to the ciphertext, until the chat's seal opens")
    func sealedTitleAwaitsSeal() throws {
        let server = Server()
        let store = store(server)
        let sealed = collection(server, text: .encrypted(scheme: 1, nonce: Data(repeating: 1, count: 24), ciphertext: Data(repeating: 2, count: 40)))
        store.ingest([sealed])
        guard case .awaitingSeal(let card, let placeholderTitle) = store.cardState(
            for: requestID, in: chat, sentBy: creator, copy: copy, now: now, viewer: viewer, requesterFirstName: "Sam"
        ) else {
            Issue.record("expected the ticket to wait for the seal")
            return
        }
        #expect(card.ticket?.title == nil)
        #expect(placeholderTitle == PaymentRequestText.placeholderTitle(for: sealed))
    }

    @Test("R26: an opened group title reads on the ticket and as the details' title")
    func openedTitleReadsOnTicketAndDetails() throws {
        let server = Server()
        let store = store(server)
        let titled = collection(server, text: .plaintext(title: "Lift tickets", description: ""))
        store.ingest([titled])
        #expect(try ticket(store).title == "Lift tickets")
        let details = try #require(PaymentRequestDetailsContent.reading(
            titled, in: store, viewer: viewer, hasPaymentIntent: false, copy: copy, now: now
        ) { _ in "Sam" })
        #expect(details.title == "Lift tickets")
    }
}
