//
//  ChatPaymentRequestCellTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
import FlipcashCore
@testable import FlipcashUI

@MainActor
@Suite("ChatPaymentRequestCell height")
struct ChatPaymentRequestCellTests {

    private static let width: CGFloat = 393

    private func message(_ card: ChatPaymentRequestContent.Card?) -> ChatMessage {
        ChatMessage(id: "1", content: .paymentRequest(ChatPaymentRequestContent(requestID: Data([1]), card: card)), sender: .other)
    }

    private let oneLineSplit = ChatPaymentRequestContent.Card(
        title: "Dinner",
        progressLine: "$40 paid, $100 requested",
        fraction: 0.4,
        statusLine: "2 days left to pay",
        isEnded: false
    )

    /// What `ChatColumnCell.preferredLayoutAttributesFitting` asks the cell for.
    private func measure(_ message: ChatMessage, in cell: ChatPaymentRequestCell = ChatPaymentRequestCell(frame: .zero)) -> CGFloat {
        cell.configure(with: message, maxWidth: 300)
        return cell.contentView.systemLayoutSizeFitting(
            CGSize(width: Self.width, height: 0),
            withHorizontalFittingPriority: .required,
            verticalFittingPriority: .fittingSizeLevel
        ).height
    }

    @Test("A loading card is as tall as a filled split card with a one-line title")
    func placeholder_matchesOneLineSplitCard() {
        let filled = measure(message(oneLineSplit))
        let placeholder = measure(message(nil))

        #expect(placeholder == filled)
    }

    @Test("A loading card filled in place keeps its height")
    func placeholderFilledInPlace_keepsHeight() {
        let cell = ChatPaymentRequestCell(frame: .zero)
        let placeholder = measure(message(nil), in: cell)
        let filled = measure(message(oneLineSplit), in: cell)

        #expect(filled == placeholder)
    }
}
