//
//  PaymentRequestDraftTicketTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
import SwiftUI
@testable import FlipcashCore
@testable import FlipcashUI

/// The creation tray's draft ticket is one view across the title and review pages. Unfolded, it
/// must lay out as the ticket the send flight snapshots, or the flight jumps as it lifts off; folded,
/// it is the head alone.
@MainActor
@Suite("Payment requests: the draft ticket")
struct PaymentRequestDraftTicketTests {

    private static func draft(title: String?) -> PaymentRequestTicket {
        PaymentRequestTicket(
            audience: title == nil ? .dm : .group,
            headline: .amount(title == nil ? "$1.00" : "$1.00 each"),
            title: title,
            from: "",
            status: title == nil ? .dm(isPaid: false) : .group(paidCount: 0, paidPayers: []),
            action: title == nil ? .none : .collected(total: "$0.00")
        )
    }

    private static let width: CGFloat = 338

    /// Each tagged part's frame, and the whole view's size, as `content` lays out at the tray's width.
    private func layout(_ content: some View, size: DynamicTypeSize = .large) throws -> (size: CGSize, frames: [TicketElement: CGRect]) {
        let recorder = FrameRecorder()
        let renderer = ImageRenderer(content: content
            .frame(width: Self.width)
            .fixedSize(horizontal: false, vertical: true)
            .overlayPreferenceValue(TicketElementKey.self) { anchors in
                GeometryReader { proxy in
                    let _ = recorder.frames = anchors.mapValues { proxy[$0] }
                    Color.clear
                }
            }
            .environment(\.colorScheme, .light)
            .environment(\.dynamicTypeSize, size))
        renderer.scale = 3
        let image = try #require(renderer.cgImage)
        return (CGSize(width: CGFloat(image.width) / 3, height: CGFloat(image.height) / 3), recorder.frames)
    }

    @Test("At maximum text the draft and sent amount match and only a long amount scales",
          arguments: ["$10.00 each", "$123,456.78 each"])
    func stackedDraft(amount: String) throws {
        let ticket = PaymentRequestTicket(audience: .group, headline: .amount(amount), title: "Dinner",
            from: "", status: .group(paidCount: 0, paidPayers: []), action: .collected(total: "$0.00"))
        let sent = try layout(PaymentRequestTicketView(ticket: ticket), size: .accessibility5)
        let draft = try layout(PaymentRequestDraftTicketView(
            headline: ticket.headline, title: .constant("Dinner"), ticket: ticket, isUnfolded: true,
            fill: .paymentRequestRowFillForTests, prompt: "What's It For?"
        ), size: .accessibility5)
        let label = try #require(sent.frames[.label])
        let headline = try #require(sent.frames[.headline])
        #expect(draft.frames[.label] == label)
        #expect(draft.frames[.headline] == headline)
        #expect(label.maxY <= headline.minY)
        let font = AppFont.default(size: 17, weight: .semibold).uiFont(
            compatibleWith: UITraitCollection(preferredContentSizeCategory: .accessibilityExtraExtraExtraLarge))
        let natural = (amount as NSString).size(withAttributes: [.font: font])
        let available = Self.width - 2 * PaymentRequestTicketView.padding
        #expect(abs(headline.width - min(natural.width, available)) < 2)
        #expect(headline.height <= font.lineHeight.rounded(.up) + 1)
        if amount == "$10.00 each" {
            #expect(natural.width < available)
            #expect(abs(headline.height - font.lineHeight) < 2)
        } else {
            #expect(natural.width > available)
            #expect(available / natural.width > 0.5)
            #expect(headline.height >= font.lineHeight * 0.5)
        }
    }

    @Test("Unfolded, the draft lays out part for part as the ticket the flight snapshots", arguments: [
        "Motion check",
        "A title long enough to run onto a second line of the ticket",
        "  Motion check  ",
    ])
    func unfoldedMatchesTicket(entered: String) throws {
        let ticket = Self.draft(title: entered.trimmingCharacters(in: .whitespaces))
        let reference = try layout(PaymentRequestTicketView(ticket: ticket, fill: .paymentRequestRowFillForTests))
        let live = try layout(PaymentRequestDraftTicketView(
            headline: ticket.headline,
            title: .constant(entered),
            ticket: ticket,
            isUnfolded: true,
            fill: .paymentRequestRowFillForTests,
            prompt: "What's It For?"
        ))
        #expect(abs(live.size.height - reference.size.height) < 0.5, "draft is \(live.size), ticket \(reference.size)")
        #expect(Set(live.frames.keys) == Set(reference.frames.keys))
        for (element, frame) in reference.frames {
            let other = try #require(live.frames[element], "the draft has no \(element)")
            #expect(abs(other.minX - frame.minX) < 0.5 && abs(other.minY - frame.minY) < 0.5, "\(element) at \(other.origin), ticket at \(frame.origin)")
            #expect(abs(other.width - frame.width) < 0.5 && abs(other.height - frame.height) < 0.5, "\(element) is \(other.size), ticket \(frame.size)")
        }
    }

    @Test("A DM's draft, with no title, unfolds to the DM ticket")
    func dmMatchesTicket() throws {
        let ticket = Self.draft(title: nil)
        let reference = try layout(PaymentRequestTicketView(ticket: ticket, fill: .paymentRequestRowFillForTests))
        let live = try layout(PaymentRequestDraftTicketView(
            headline: ticket.headline,
            title: .constant(""),
            ticket: ticket,
            isUnfolded: true,
            fill: .paymentRequestRowFillForTests,
            prompt: "What's It For?"
        ))
        #expect(abs(live.size.height - reference.size.height) < 0.5)
        #expect(Set(live.frames.keys) == Set(reference.frames.keys))
    }

    @Test("Folded, the draft is its head alone, with the top row where the unfolded ticket draws it")
    func foldedIsHead() throws {
        let ticket = Self.draft(title: "Motion check")
        let unfolded = try layout(PaymentRequestTicketView(ticket: ticket, fill: .paymentRequestRowFillForTests))
        let folded = try layout(PaymentRequestDraftTicketView(
            headline: ticket.headline,
            title: .constant("Motion check"),
            ticket: ticket,
            isUnfolded: false,
            fill: .paymentRequestRowFillForTests,
            prompt: "What's It For?"
        ))
        let rule = try #require(unfolded.frames[.rule])
        // The head ends where the perforation's row starts, half its height above the line.
        let headHeight = rule.midY - PaymentRequestTicketView.perforationHeight / 2
        #expect(abs(folded.size.height - headHeight) < 0.5, "folded is \(folded.size.height), head \(headHeight)")
        for element in [TicketElement.label, .headline] {
            let a = try #require(folded.frames[element])
            let b = try #require(unfolded.frames[element])
            #expect(abs(a.minY - b.minY) < 0.5 && abs(a.minX - b.minX) < 0.5, "\(element) at \(a.origin), ticket at \(b.origin)")
        }
    }
}

@MainActor
private final class FrameRecorder {
    var frames: [TicketElement: CGRect] = [:]
}

private extension Color {
    static let paymentRequestRowFillForTests = Color.gray
}
