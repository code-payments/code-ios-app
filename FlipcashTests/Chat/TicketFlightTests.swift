//
//  TicketFlightTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
import DifferenceKit
import FlipcashCore
@testable import FlipcashUI

/// A sent request's ticket flies from the creation tray to its row: the chat picks the row it lands
/// on, opens room for it on the delivered spring, and the flier starts on the tray's opaque fill.
@MainActor
@Suite("Ticket flight")
struct TicketFlightTests {

    private func request(_ id: String, sender: ChatMessage.Sender = .me) -> ChatItem {
        .message(ChatMessage(
            id: id,
            content: .paymentRequest(ChatPaymentRequestContent(requestID: Data([1]), card: nil)),
            sender: sender
        ))
    }

    private func text(_ id: String, sender: ChatMessage.Sender = .me) -> ChatItem {
        .message(ChatMessage(id: id, text: "text-\(id)", sender: sender))
    }

    @Test("The landing row is the newest request this user sent that the chat isn't showing yet")
    func picksNewestOwnRequest() {
        let shown = [text("a"), request("r1")]
        let new = shown + [text("b", sender: .other), request("r2"), text("c")]
        #expect(ChatViewController.landingRow(in: new, shown: shown) == request("r2").id)
    }

    @Test("A request someone else sent never takes the landing")
    func ignoresOthersRequests() {
        let shown = [text("a")]
        let new = shown + [request("r1", sender: .other)]
        #expect(ChatViewController.landingRow(in: new, shown: shown) == nil)
    }

    @Test("A request already on screen is updated in place, not landed on")
    func ignoresShownRequest() {
        let shown = [text("a"), request("r1")]
        let new = [text("a"), request("r1"), text("b")]
        #expect(ChatViewController.landingRow(in: new, shown: shown) == nil)
    }

    @Test("The batch that opens the landing row rides the delivered spring")
    func landingBatchRidesDelivered() {
        let before = [text("a")]
        let after = before + [request("r1")]
        let changeset = StagedChangeset(source: before, target: after)
        #expect(ChatViewController.batchSpring(for: changeset, from: before, landing: true) == ChatMotion.delivered)
        #expect(ChatViewController.batchSpring(for: changeset, from: before) == ChatMotion.insertion)
    }

    @Test("A translucent fill flattens over an opaque ground by its own alpha")
    func compositesOverOpaque() {
        let flat = TicketFlight.RGBA(red: 1, green: 1, blue: 1, alpha: 0.8)
            .composited(over: TicketFlight.RGBA(red: 0, green: 0, blue: 0, alpha: 1))
        #expect(abs(flat.red - 0.8) < 0.0001)
        #expect(abs(flat.blue - 0.8) < 0.0001)
        #expect(flat.alpha == 1)
    }

    @Test("An opaque fill hides its ground")
    func opaqueTopWins() {
        let top = TicketFlight.RGBA(red: 0.2, green: 0.3, blue: 0.4, alpha: 1)
        #expect(top.composited(over: TicketFlight.RGBA(red: 1, green: 0, blue: 0, alpha: 1)) == top)
    }
}
