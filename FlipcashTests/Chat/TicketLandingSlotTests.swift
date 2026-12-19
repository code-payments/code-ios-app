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
}
