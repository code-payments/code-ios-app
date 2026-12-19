//
//  TicketLandingSlotTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
@testable import FlipcashCore
@testable import FlipcashUI

/// The flier lands on the request card's frame as the row opens; the card must still be there once
/// its "Delivered" line arrives, or the row jumps under the landed ticket.
@MainActor
@Suite("Ticket landing slot")
struct TicketLandingSlotTests {

    private func text(_ i: Int) -> ChatItem {
        .message(ChatMessage(id: "msg-\(i)", text: "message \(i)", sender: i.isMultiple(of: 2) ? .me : .other))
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

    private func settle(_ controller: ChatViewController) async {
        for _ in 0..<16 {
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// The request card's frame in the window, where the flier lands.
    private func cardFrame(_ controller: ChatViewController, row: Int) -> CGRect? {
        guard let cell = controller.collectionView.cellForItem(at: IndexPath(item: row, section: 0)) as? ChatPaymentRequestCell else { return nil }
        return cell.liftPreviewView.convert(cell.liftPreviewView.bounds, to: nil)
    }

    @Test("The card keeps its frame when the landed row's receipt appears")
    func receiptKeepsCardFrame() async throws {
        let controller = ChatViewController(rowHeights: ChatRowHeightCache(capacity: 200))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()

        let above = (0..<30).map(text)
        controller.update(items: above + [request(receipt: nil, reservesReceipt: true)])
        await settle(controller)
        let landed = try #require(cardFrame(controller, row: above.count))

        controller.update(items: above + [request(receipt: .delivered)])
        await settle(controller)
        let delivered = try #require(cardFrame(controller, row: above.count))

        #expect(abs(delivered.minY - landed.minY) < 0.5, "card moved from \(landed.minY) to \(delivered.minY)")
        #expect(abs(delivered.height - landed.height) < 0.5)
        withExtendedLifetime(window) {}
    }

    /// A controller showing 30 messages, holding the request that a send is about to land.
    private func heldLanding() async -> (ChatViewController, UIWindow, [ChatItem]) {
        let controller = ChatViewController(rowHeights: ChatRowHeightCache(capacity: 200))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let above = (0..<30).map(text)
        controller.update(items: above)
        await settle(controller)
        controller.holdForLanding()
        controller.update(items: above + [request(receipt: nil, reservesReceipt: true)])
        return (controller, window, above)
    }

    /// Whether any layer under `layer` is running an opacity animation.
    private func fades(_ layer: CALayer) -> Bool {
        let own = layer.animationKeys()?.contains { layer.animation(forKey: $0).map { ($0 as? CAPropertyAnimation)?.keyPath == "opacity" } ?? false } ?? false
        return own || (layer.sublayers ?? []).contains { fades($0) }
    }

    /// The springs Core Animation is running on the visible cells' positions.
    private func cellPositionSprings(_ controller: ChatViewController) -> [CASpringAnimation] {
        controller.collectionView.visibleCells.compactMap { cell in
            cell.layer.animationKeys()?
                .compactMap { cell.layer.animation(forKey: $0) as? CASpringAnimation }
                .first { $0.keyPath == "position" }
        }
    }

    @Test("The flier's settle runs on the very spring the thread makes room on")
    func flierSharesThreadSpring() async throws {
        let (controller, window, above) = await heldLanding()
        let card = try #require(controller.releaseLanding(on: TicketFlightTimeline.settle))
        let target = card.convert(card.bounds, to: nil)
        let timeline = TicketFlightTimeline(
            source: CGRect(x: 32, y: 520, width: 338, height: 196),
            target: target,
            sourcePerforation: 96,
            targetPerforation: 117
        )
        let flier = try #require(timeline.settleAnimations(fill: UIColor.white.cgColor, to: UIColor.gray.cgColor)[.flier]?
            .compactMap { $0 as? CASpringAnimation }
            .first { $0.keyPath == "position" })
        let thread = try #require(cellPositionSprings(controller).first)
        #expect(thread.beginTime == flier.beginTime)
        #expect(thread.mass == flier.mass)
        #expect(abs(thread.stiffness - flier.stiffness) < 1e-6)
        #expect(abs(thread.damping - flier.damping) < 1e-6)
        #expect(abs(thread.duration - flier.duration) < 1e-6)
        await settle(controller)
        #expect(timeline.lands(on: card.convert(card.bounds, to: nil)), "card moved off \(target)")
        controller.finishLanding(fade: 0, receiptFade: 0)
        _ = above
        withExtendedLifetime(window) {}
    }

    @Test("A push during the flight waits for the landing, so nothing reflows under the flier")
    func releaseHoldsLaterPushes() async throws {
        let (controller, window, above) = await heldLanding()
        _ = try #require(controller.releaseLanding(on: TicketFlightTimeline.settle))
        let landedCount = controller.collectionView.numberOfItems(inSection: 0)
        controller.update(items: above + [request(receipt: nil, reservesReceipt: true), text(99)])
        await settle(controller)
        #expect(controller.collectionView.numberOfItems(inSection: 0) == landedCount)
        controller.finishLanding(fade: 0, receiptFade: 0)
        await settle(controller)
        #expect(controller.collectionView.numberOfItems(inSection: 0) == landedCount + 1)
        withExtendedLifetime(window) {}
    }

    @Test("The swap reflows the receipt handoff held through the flight on a spring, and fades the line in")
    func swapAnimatesHeldHandoff() async throws {
        let controller = ChatViewController(rowHeights: ChatRowHeightCache(capacity: 200))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 402, height: 874))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        let above = (0..<30).map(text)
        func previous(_ receipt: ChatReceipt?) -> ChatItem {
            .message(ChatMessage(id: "previous", text: "previous", sender: .me, receipt: receipt))
        }
        controller.update(items: above + [previous(.delivered)])
        await settle(controller)
        controller.holdForLanding()
        controller.update(items: above + [previous(.delivered), request(receipt: nil, reservesReceipt: true)])
        _ = try #require(controller.releaseLanding(on: TicketFlightTimeline.settle))
        await settle(controller)
        controller.update(items: above + [previous(nil), request(receipt: .delivered)])
        #expect(cellPositionSprings(controller).isEmpty)

        TicketFlight.swap(UIView(), to: controller)
        #expect(!cellPositionSprings(controller).isEmpty, "the rows above moved without a spring")
        let row = try #require(controller.collectionView.cellForItem(at: IndexPath(item: above.count + 1, section: 0)))
        #expect(fades(row.layer), "the receipt appeared without its fade")
        withExtendedLifetime(window) {}
    }

    @Test("Under Reduce Motion the thread makes room on a critically damped spring, so no row jumps or overshoots")
    func reducedReleaseGlides() async throws {
        let (controller, window, _) = await heldLanding()
        _ = try #require(controller.releaseLanding(on: TicketFlightTimeline.reducedRoom))
        let springs = cellPositionSprings(controller)
        #expect(!springs.isEmpty, "the rows jumped into place")
        for spring in springs {
            let critical = 2 * (spring.stiffness * spring.mass).squareRoot()
            #expect(abs(spring.damping - critical) < 1e-6, "damping \(spring.damping) against critical \(critical)")
        }
        controller.finishLanding(fade: 0, receiptFade: 0)
        withExtendedLifetime(window) {}
    }
}
