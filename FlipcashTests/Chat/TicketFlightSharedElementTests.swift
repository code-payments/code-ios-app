//
//  TicketFlightSharedElementTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
import SwiftUI
@testable import FlipcashCore
@testable import FlipcashUI

/// On a real landing each text of the ticket is drawn once, frame by frame, on the straight line
/// from its place in the tray's ticket to its place in the thread's, in step with the card.
@MainActor
@Suite("Ticket flight shared elements")
struct TicketFlightSharedElementTests {

    private let above: [ChatItem] = (0..<30).map { i in
        .message(ChatMessage(id: "msg-\(i)", text: "message \(i)", sender: i.isMultiple(of: 2) ? .me : .other))
    }

    private var request: ChatItem {
        .message(ChatMessage(
            id: "request",
            content: .paymentRequest(ChatPaymentRequestContent(requestID: Data([1]), card: nil, placeholderTitle: "Motion check")),
            sender: .me,
            receipt: nil,
            reservesReceipt: true
        ))
    }

    private let sent = PaymentRequestTicket(
        audience: .group,
        headline: .amount("$1.00 each"),
        title: "Motion check",
        from: "From you · anyone in the group",
        status: .group(paidCount: 0, paidPayers: []),
        action: .collected(total: "$0.00")
    )

    private var draft: PaymentRequestTicket {
        PaymentRequestTicket(
            audience: sent.audience,
            headline: sent.headline,
            title: sent.title,
            from: "",
            status: sent.status,
            action: sent.action
        )
    }

    private struct Sample {
        let t: Duration
        /// How far the card has narrowed, from the fill's drawn width.
        let progress: CGFloat
        let origins: [TicketElement: CGPoint]
        /// How many copies of each element are drawn at all.
        let copies: [TicketElement: Int]
    }

    @MainActor private final class Landed {
        var done = false
    }

    private func settle(_ controller: ChatViewController, for duration: Duration = .milliseconds(800)) async {
        let end = ContinuousClock.now + duration
        while ContinuousClock.now < end {
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    private func sample(_ overlay: TicketFlightOverlay, timeline: TicketFlightTimeline, at t: Duration) -> Sample? {
        guard let fill = overlay.layer(for: .fill) else { return nil }
        let width = (fill.presentation() ?? fill).bounds.width
        let progress = (width - timeline.source.width) / (timeline.target.width - timeline.source.width)
        var origins: [TicketElement: CGPoint] = [:]
        var copies: [TicketElement: Int] = [:]
        for element in TicketElement.allCases {
            var drawn = 0
            for layer in [TicketFlightLayer.draft(element), .landed(element)] {
                guard let model = overlay.layer(for: layer) else { continue }
                let shown = model.presentation() ?? model
                if shown.opacity > 0.01 { drawn += 1 }
                if layer == .draft(element), timeline.carry(of: element) == .shared {
                    origins[element] = shown.position
                }
            }
            copies[element] = drawn
        }
        return Sample(t: t, progress: progress, origins: origins, copies: copies)
    }

    @Test("Each shared text rides the card's narrowing on one line, drawn once, ending on its landed place")
    func textTracksCard() async throws {
        let controller = ChatViewController(rowHeights: ChatRowHeightCache(capacity: 200))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.update(items: above)
        await settle(controller)

        let flight = TicketFlight()
        flight.slot = controller
        flight.arm()
        controller.update(items: above + [request])

        let start = ContinuousClock.now
        let landed = Landed()
        let landing = Task {
            defer { landed.done = true }
            await flight.land(
                ticket: draft,
                as: sent,
                from: CGRect(x: 32, y: 520, width: 338, height: 196),
                fill: .white,
                reduceMotion: false,
                lift: {},
                exit: { try? await Task.sleep(for: .milliseconds(300)) },
                dismiss: {}
            )
        }
        var samples: [Sample] = []
        var seen: TicketFlightTimeline?
        // Sample until the landing returns, not for a fixed time: under parallel load the
        // exit and settle can take far longer than their 0.7 s on the wall clock.
        while !landed.done, ContinuousClock.now - start < .seconds(30) {
            let t = ContinuousClock.now - start
            if let overlay = window.subviews.compactMap({ $0 as? TicketFlightOverlay }).first, let timeline = overlay.timeline {
                seen = timeline
                if let next = sample(overlay, timeline: timeline, at: t) { samples.append(next) }
            }
            try? await Task.sleep(for: .milliseconds(8))
        }
        await landing.value

        let timeline = try #require(seen, "the flight never settled onto a card")
        let shared = TicketElement.allCases.filter { timeline.carry(of: $0) == .shared }
        #expect(Set(shared).isSuperset(of: [.label, .headline, .title, .status, .collectedLabel, .collectedTotal]))
        #expect(samples.count >= 20, "only \(samples.count) frames sampled")

        // Where each shared text starts and ends, as the settle's own animation has it.
        func ends(_ element: TicketElement) throws -> (CGPoint, CGPoint) {
            let from = try #require(timeline.sourceParts[element])
            let to = try #require(timeline.targetParts[element])
            let start = from.crop.origin
            return (start, CGPoint(x: start.x + to.frame.minX - from.frame.minX, y: start.y + to.frame.minY - from.frame.minY))
        }

        // The sampling loop wakes when the main thread lets it, so a step is judged as a speed:
        // the settle's spring peaks near 500 pt/s, and a jump of a few points in one frame is far past it.
        var worstOffLine: CGFloat = 0
        var worstSpeed: CGFloat = 0
        for element in shared {
            let (from, to) = try ends(element)
            var previous: (t: Duration, origin: CGPoint)?
            for sample in samples {
                let origin = try #require(sample.origins[element])
                let expected = CGPoint(x: from.x + (to.x - from.x) * sample.progress, y: from.y + (to.y - from.y) * sample.progress)
                worstOffLine = max(worstOffLine, hypot(origin.x - expected.x, origin.y - expected.y))
                if let previous {
                    let seconds = CGFloat((sample.t - previous.t) / .seconds(1))
                    let step = hypot(origin.x - previous.origin.x, origin.y - previous.origin.y)
                    if seconds > 0 { worstSpeed = max(worstSpeed, step / seconds) }
                }
                previous = (sample.t, origin)
            }
            let last = try #require(samples.last?.origins[element])
            #expect(hypot(last.x - to.x, last.y - to.y) < 0.5, "\(element) ended at \(last), not \(to)")
        }
        #expect(worstOffLine < 0.5, "a text left the card's line by \(worstOffLine) pt")
        #expect(worstSpeed < 1500, "a text moved at \(worstSpeed) pt/s between two frames")
        for sample in samples {
            for (element, count) in sample.copies {
                #expect(count <= 1, "\(element) drawn \(count) times at \(sample.t)")
            }
        }
        withExtendedLifetime(window) {}
    }
}
