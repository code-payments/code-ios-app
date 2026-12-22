//
//  TicketSnapshotTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
import SwiftUI
@testable import FlipcashCore
@testable import FlipcashUI

/// A snapshot measures each part of the ticket where its layout puts it, and cuts each part's
/// pixels out on whole device pixels, so the flight can carry every text on its own.
@MainActor
@Suite("Ticket snapshot parts")
struct TicketSnapshotTests {

    private static let sent = PaymentRequestTicket(
        audience: .group,
        headline: .amount("$1.00 each"),
        title: "Motion check",
        from: "From you · anyone in the group",
        status: .group(paidCount: 0, paidPayers: []),
        action: .collected(total: "$0.00")
    )

    private static var draft: PaymentRequestTicket {
        PaymentRequestTicket(
            audience: sent.audience,
            headline: sent.headline,
            title: sent.title,
            from: "",
            status: sent.status,
            action: sent.action
        )
    }

    private let traits = UITraitCollection(traitsFrom: [
        UITraitCollection(userInterfaceStyle: .light),
        UITraitCollection(preferredContentSizeCategory: .large),
    ])

    private func snapshot(_ ticket: PaymentRequestTicket, width: CGFloat) throws -> TicketSnapshot {
        try #require(TicketSnapshot(ticket: ticket, width: width, traits: traits, scale: 3))
    }

    @Test("At the largest size Request and the amount each get a full line")
    func stackedAmount() throws {
        let traits = UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge)
        let snapshot = try #require(TicketSnapshot(ticket: Self.sent, width: ChatStyle.ticketWidth, traits: traits, scale: 3))
        let label = try #require(snapshot.parts[.label]).frame
        let headline = try #require(snapshot.parts[.headline]).frame
        #expect(label.maxY <= headline.minY)
        #expect(headline.height <= AppFont.default(size: 17, weight: .semibold).lineHeight(at: .accessibility5).rounded(.up) + 1)
        #expect(headline.maxX <= ChatStyle.ticketWidth - 15)
    }

    @Test("Waiting for group faces keeps Pay visible at the final position")
    func waitingPay() throws {
        let ticket = PaymentRequestTicket(audience: .group, headline: .amount("$10.00 each"),
            title: nil, from: "From Sam", status: .group(paidCount: 1, paidPayers: []), action: .pay(label: "Pay $10.00"))
        let loaded = PaymentRequestTicket(audience: .group, headline: ticket.headline,
            title: nil, from: ticket.from, status: .group(paidCount: 1, paidPayers: [UUID()]), action: ticket.action)
        let waiting = try snapshot(ticket, width: ChatStyle.ticketWidth)
        let ready = try snapshot(loaded, width: ChatStyle.ticketWidth)
        #expect(waiting.parts[.action]?.frame == ready.parts[.action]?.frame)
        #expect(waiting.parts[.status]?.frame == ready.parts[.status]?.frame)
        let image = try #require(waiting.images[.action])
        let data = try #require(image.dataProvider?.data)
        let bytes = try #require(CFDataGetBytePtr(data))
        #expect((0..<CFDataGetLength(data)).contains { bytes[$0] != 0 })
    }

    @Test("A paid ticket reserves the same foot before its first payer page arrives")
    func waitingForFaces() throws {
        func draw(_ ids: [UserID], action: PaymentRequestTicket.Action) throws -> TicketSnapshot {
            try snapshot(PaymentRequestTicket(
                audience: .group, headline: .amount("$10.00 each"), title: "Lift tickets", from: "From Sam",
                status: .group(paidCount: 3, paidPayers: ids), action: action
            ), width: ChatStyle.ticketWidth)
        }
        let waiting = try draw([], action: .none)
        let loaded = try draw([UUID(), UUID(), UUID()], action: .paid(amount: "$10.00", paidOn: nil))
        #expect(waiting.size == loaded.size)
        #expect(waiting.perforation == loaded.perforation)
    }

    @Test("The draft at the tray's width has every part but the From line, inset 16 from each edge")
    func draftParts() throws {
        let draft = try snapshot(Self.draft, width: 338)
        let present = Set(draft.parts.keys)
        #expect(present == [.label, .headline, .title, .rule, .status, .collectedLabel, .collectedTotal])
        let parts = draft.parts
        #expect(abs(try #require(parts[.label]).frame.minX - 16) < 0.5)
        #expect(abs(try #require(parts[.title]).frame.minX - 16) < 0.5)
        #expect(abs(try #require(parts[.headline]).frame.maxX - 322) < 0.5)
        #expect(abs(try #require(parts[.collectedTotal]).frame.maxX - 322) < 0.5)
        let rule = try #require(parts[.rule]).frame
        #expect(abs(rule.minX - 16) < 0.5 && abs(rule.maxX - 322) < 0.5)
        #expect(abs(rule.midY - draft.perforation) < 0.5)
    }

    @Test("The sent ticket at the thread's width adds the From line under the title")
    func sentParts() throws {
        let sent = try snapshot(Self.sent, width: ChatStyle.ticketWidth)
        let parts = sent.parts
        let from = try #require(parts[.from]).frame
        let title = try #require(parts[.title]).frame
        #expect(from.minY > title.maxY)
        #expect(abs(try #require(parts[.headline]).frame.maxX - (ChatStyle.ticketWidth - 16)) < 0.5)
        #expect(abs(try #require(parts[.rule]).frame.midY - sent.perforation) < 0.5)
    }

    @Test("Each part's pixels are cut on whole device pixels around its frame")
    func cropsArePixelAligned() throws {
        let draft = try snapshot(Self.draft, width: 338)
        for (element, part) in draft.parts {
            let image = try #require(draft.images[element], "no pixels for \(element)")
            #expect(part.crop.contains(part.frame), "\(element)'s crop cuts its frame")
            for edge in [part.crop.minX, part.crop.minY, part.crop.maxX, part.crop.maxY] {
                #expect(abs(edge * 3 - (edge * 3).rounded()) < 0.001, "\(element)'s crop is off the pixel grid")
            }
            #expect(CGFloat(image.width) == (part.crop.width * 3).rounded())
            #expect(CGFloat(image.height) == (part.crop.height * 3).rounded())
        }
    }

    @Test("A text both tickets draw the same comes out the same size at either width")
    func sharedTextKeepsSize() throws {
        let draft = try snapshot(Self.draft, width: 338).parts
        let sent = try snapshot(Self.sent, width: ChatStyle.ticketWidth).parts
        for element in [TicketElement.label, .headline, .title, .status, .collectedLabel, .collectedTotal] {
            let a = try #require(draft[element]).frame.size
            let b = try #require(sent[element]).frame.size
            #expect(abs(a.width - b.width) < 0.5 && abs(a.height - b.height) < 0.5, "\(element) is \(a) then \(b)")
        }
    }
}
