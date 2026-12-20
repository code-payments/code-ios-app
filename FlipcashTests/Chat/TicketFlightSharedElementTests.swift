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

/// On a real landing each text of the ticket is drawn once, on the straight line from its place in
/// the tray's ticket to its place in the thread's, in step with the card.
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

    /// A spring's whole timing, so two animations with equal timings are at the same fraction of
    /// their way at every instant.
    private struct Timing: Equatable {
        let mass, stiffness, damping, initialVelocity, duration, beginTime, speed, timeOffset: Double

        init(_ spring: CASpringAnimation) {
            mass = spring.mass
            stiffness = spring.stiffness
            damping = spring.damping
            initialVelocity = spring.initialVelocity
            duration = spring.duration
            beginTime = spring.beginTime
            speed = Double(spring.speed)
            timeOffset = spring.timeOffset
        }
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

        // Read the settle off the overlay's layers as soon as it starts. The check is on the
        // animations themselves, not on frames sampled by the wall clock: the parallel suite
        // starves the main thread, and a sampling loop there saw 3 frames of the settle.
        var settling: (overlay: TicketFlightOverlay, timeline: TicketFlightTimeline)?
        while settling == nil, !landed.done, ContinuousClock.now - start < .seconds(30) {
            if let overlay = window.subviews.compactMap({ $0 as? TicketFlightOverlay }).first, let timeline = overlay.timeline {
                settling = (overlay, timeline)
            } else {
                try? await Task.sleep(for: .milliseconds(4))
            }
        }
        let (overlay, timeline) = try #require(settling, "the flight never settled onto a card")
        let fill = try #require(overlay.layer(for: .fill))
        let narrowing = try #require(
            fill.animation(forKey: "bounds.size") as? CASpringAnimation,
            "the settle ended before the test could read it"
        )
        let sourceWidth = try #require((narrowing.fromValue as? NSValue)?.cgSizeValue.width)
        let targetWidth = try #require((narrowing.toValue as? NSValue)?.cgSizeValue.width)
        #expect(sourceWidth == timeline.source.width && targetWidth == timeline.target.width)

        let shared = TicketElement.allCases.filter { timeline.carry(of: $0) == .shared }
        #expect(Set(shared).isSuperset(of: [.label, .headline, .title, .status, .collectedLabel, .collectedTotal]))

        for element in shared {
            let from = try #require(timeline.sourceParts[element])
            let to = try #require(timeline.targetParts[element])
            let start = from.crop.origin
            let end = CGPoint(x: start.x + to.frame.minX - from.frame.minX, y: start.y + to.frame.minY - from.frame.minY)

            // One layer: the draft's crop, moved. The thread's copy is never drawn in flight.
            #expect(overlay.layer(for: .landed(element)) == nil, "\(element) has a second copy in flight")
            let layer = try #require(overlay.layer(for: .draft(element)))
            #expect(layer.opacity == 1 && layer.animation(forKey: "opacity") == nil, "\(element) fades instead of moving")

            // It moves from its draft place to its landed place on the card's own spring, so it is at
            // the same fraction of its way as the card's width at every instant: on the line between them.
            let move = try #require(layer.animation(forKey: "position") as? CASpringAnimation, "\(element) does not move")
            #expect(Timing(move) == Timing(narrowing), "\(element) moves on a different spring from the card")
            func near(_ a: CGPoint?, _ b: CGPoint) -> Bool { a.map { hypot($0.x - b.x, $0.y - b.y) < 0.01 } ?? false }
            #expect(near((move.fromValue as? NSValue)?.cgPointValue, start), "\(element) starts away from its draft place")
            #expect(near((move.toValue as? NSValue)?.cgPointValue, end), "\(element) ends away from its landed place")
            #expect(near(layer.position, end), "\(element) rests away from its landed place")
            #expect(layer.bounds.size == from.crop.size, "\(element) changes size in flight")
        }

        await landing.value
        withExtendedLifetime(window) {}
    }
}
