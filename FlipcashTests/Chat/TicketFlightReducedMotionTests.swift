//
//  TicketFlightReducedMotionTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
import SwiftUI
@testable import FlipcashCore
@testable import FlipcashUI

/// Under Reduce Motion the tray fades out, the thread makes room without a jump or an overshoot,
/// and the ticket fades in at its slot, even when the receipt moves onto it mid-landing.
@MainActor
@Suite("Ticket flight under Reduce Motion")
struct TicketFlightReducedMotionTests {

    private let above: [ChatItem] = (0..<30).map { i in
        .message(ChatMessage(id: "msg-\(i)", text: "message \(i)", sender: i.isMultiple(of: 2) ? .me : .other))
    }

    private func previous(_ receipt: ChatReceipt?) -> ChatItem {
        .message(ChatMessage(id: "previous", text: "previous", sender: .me, receipt: receipt))
    }

    private func request(receipt: ChatReceipt?, reservesReceipt: Bool = false) -> ChatItem {
        .message(ChatMessage(
            id: "request",
            content: .paymentRequest(ChatPaymentRequestContent(requestID: Data([1]), card: nil, placeholderTitle: "Motion check")),
            sender: .me,
            receipt: receipt,
            reservesReceipt: reservesReceipt
        ))
    }

    private let ticket = PaymentRequestTicket(
        audience: .group,
        headline: .amount("$1.00 each"),
        title: "Motion check",
        from: "From you · anyone in the group",
        status: .group(paidCount: 0, paidPayers: []),
        action: .collected(total: "$0.00")
    )

    private func settle(_ controller: ChatViewController, for duration: Duration = .milliseconds(800)) async {
        let end = ContinuousClock.now + duration
        while ContinuousClock.now < end {
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16))
        }
    }

    /// Where row `row` is drawn on screen this frame, from the presentation layers, or nil off screen.
    private func drawnMinY(_ controller: ChatViewController, row: Int) -> CGFloat? {
        let collection: UICollectionView = controller.collectionView
        guard let cell = collection.cellForItem(at: IndexPath(item: row, section: 0)) else { return nil }
        let frame = (cell.layer.presentation() ?? cell.layer).frame
        let bounds = (collection.layer.presentation() ?? collection.layer).bounds
        return frame.minY - bounds.minY
    }

    private func isAtBottom(_ controller: ChatViewController) -> Bool {
        let collection: UICollectionView = controller.collectionView
        let bottom = collection.contentSize.height + collection.adjustedContentInset.bottom - collection.bounds.height
        return abs(collection.contentOffset.y - max(bottom, -collection.adjustedContentInset.top)) < 1
    }

    @Test("The thread makes room without a jump or an overshoot, and ends on the landed row")
    func reducedLandingMakesRoomSmoothly() async throws {
        let controller = ChatViewController(rowHeights: ChatRowHeightCache(capacity: 200))
        // In the host's scene, so the window renders and the layers have presentation values to sample.
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.update(items: above + [previous(.delivered)])
        await settle(controller)

        let flight = TicketFlight()
        flight.slot = controller
        flight.arm()
        controller.update(items: above + [previous(.delivered), request(receipt: nil, reservesReceipt: true)])

        // The tray's fade, then the receipt moving onto the new request just after it, as the
        // chat's stream delivers it on a device.
        let exitDuration: Duration = .milliseconds(300)
        let start = ContinuousClock.now
        let landing = Task {
            await flight.land(
                ticket: ticket,
                as: ticket,
                from: CGRect(x: 32, y: 520, width: 338, height: 196),
                fill: .white,
                reduceMotion: true,
                lift: {},
                exit: { try? await Task.sleep(for: exitDuration) },
                dismiss: {}
            )
        }
        let pushes: [Duration] = [.milliseconds(318), .milliseconds(450)]
        var pushed = 0
        var samples: [(t: Duration, y: CGFloat)] = []
        while ContinuousClock.now - start < .milliseconds(1600) {
            let t = ContinuousClock.now - start
            if pushed < pushes.count, t >= pushes[pushed] {
                controller.update(items: above + [previous(nil), request(receipt: .delivered)])
                pushed += 1
            }
            controller.view.layoutIfNeeded()
            if let y = drawnMinY(controller, row: above.count) { samples.append((t, y)) }
            try? await Task.sleep(for: .milliseconds(8))
        }
        await landing.value
        await settle(controller)

        #expect(isAtBottom(controller), "the transcript ended off the bottom at \(controller.collectionView.contentOffset.y)")
        let final = try #require(drawnMinY(controller, row: above.count))
        var worstStep: CGFloat = 0
        for (a, b) in zip(samples, samples.dropFirst()) where b.t - a.t <= .milliseconds(40) {
            worstStep = max(worstStep, abs(b.y - a.y))
        }
        #expect(worstStep < 100, "the row above jumped \(worstStep) pt between two frames")
        let lowest = try #require(samples.map(\.y).min())
        #expect(lowest > final - 1, "the row above overshot its slot by \(final - lowest) pt")
        withExtendedLifetime(window) {}
    }
}
