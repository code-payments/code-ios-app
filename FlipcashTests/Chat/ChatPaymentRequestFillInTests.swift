//
//  ChatPaymentRequestFillInTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import SwiftUI
import UIKit
import SharedCore
@testable import FlipcashCore
@testable import FlipcashUI

/// A request card or row that paints before its chat's seal opens, and fills in once it does, must
/// not move the transcript: the rows around it keep their place on screen.
@MainActor
@Suite("Payment request card filling in")
struct ChatPaymentRequestFillInTests {

    private static let oneLineSplit = ChatPaymentRequestContent.Card(
        title: "Dinner",
        progressLine: "$40 paid, $100 requested",
        fraction: 0.4,
        statusLine: "2 days left to pay",
        isEnded: false
    )

    private static let twoLineSplit = ChatPaymentRequestContent.Card(
        title: "Dinner at the place by the river, drinks and the cab home after",
        progressLine: "$40 paid, $100 requested",
        fraction: 0.4,
        statusLine: "2 days left to pay",
        isEnded: false
    )

    private static let openCollection = ChatPaymentRequestContent.Card(
        title: "$10 each",
        progressLine: "$30 paid",
        fraction: nil,
        statusLine: "",
        isEnded: false
    )

    private func text(_ i: Int) -> ChatItem {
        .message(ChatMessage(id: "msg-\(i)", text: "message \(i)", sender: i.isMultiple(of: 2) ? .me : .other))
    }

    private func card(_ content: ChatPaymentRequestContent.Card?, placeholderTitle: String? = nil) -> ChatItem {
        .message(ChatMessage(
            id: "request",
            content: .paymentRequest(ChatPaymentRequestContent(requestID: Data([1]), card: content, placeholderTitle: placeholderTitle)),
            sender: .other
        ))
    }

    private func event(_ kind: ChatRequestEvent.Kind, caption: String, title: String?, placeholderTitle: String? = nil) -> ChatItem {
        .requestEvent(ChatRequestEvent(
            id: "request",
            kind: kind,
            caption: [.init(caption)],
            title: title,
            placeholderTitle: placeholderTitle,
            ringFraction: kind == .closed ? nil : 0.5
        ))
    }

    /// The placeholder a split titled `title` draws while its chat's seal hasn't opened it, from the
    /// production sizing on really sealed text.
    private func placeholder(sealing title: String, description: String = "") throws -> String {
        let seal = ChatSeal(cipher: DefaultChatCipher.shared, groupKey: Data(repeating: 9, count: 32), conversationID: .test(1), selfUserID: UUID())
        let request = GroupPaymentRequest(
            id: PaymentRequestID(data: Data([1])),
            creator: UUID(),
            createdAt: .now,
            status: .open,
            closedAt: nil,
            version: 1,
            chatID: .test(1),
            split: .init(text: try seal.sealRequestText(title: title, description: description), currency: "usd", endsAt: nil, shares: [])
        )
        return try #require(PaymentRequestText.placeholderTitle(for: request))
    }

    private func settle(_ controller: ChatViewController) async {
        for _ in 0..<12 {
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(50))
        }
    }

    /// Where each on-screen row sits in the viewport, by row id.
    private func screenFrames(_ controller: ChatViewController, _ items: [ChatItem]) -> [String: CGRect] {
        let collectionView = controller.collectionView!
        var frames: [String: CGRect] = [:]
        for indexPath in collectionView.indexPathsForVisibleItems {
            guard let attributes = collectionView.layoutAttributesForItem(at: indexPath) else { continue }
            frames[items[indexPath.item].id] = collectionView.convert(attributes.frame, to: controller.view)
        }
        return frames
    }

    /// Opens a transcript with the loading card `rowsBelow` rows from the bottom and fills it in.
    private func fillIn(
        with content: ChatPaymentRequestContent.Card,
        rowsBelow: Int
    ) async -> (before: [String: CGRect], after: [String: CGRect], window: UIWindow) {
        await fillIn(from: card(nil), to: card(content), rowsBelow: rowsBelow)
    }

    /// Opens a transcript with `loadingRow` at `row` (counted from the bottom), swaps in `filledRow`,
    /// and returns the on-screen rows before and after. Both rows carry the id "request".
    private func fillIn(
        from loadingRow: ChatItem,
        to filledRow: ChatItem,
        rowsBelow: Int
    ) async -> (before: [String: CGRect], after: [String: CGRect], window: UIWindow) {
        let controller = ChatViewController(rowHeights: ChatRowHeightCache(capacity: 200))
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()

        let above = (0..<30).map(text)
        let below = (100..<(100 + rowsBelow)).map(text)
        let loading = above + [loadingRow] + below
        controller.update(items: loading)
        await settle(controller)
        let before = screenFrames(controller, loading)

        let filled = above + [filledRow] + below
        controller.update(items: filled)
        await settle(controller)
        return (before, screenFrames(controller, filled), window)
    }

    private func expectRowsHold(_ before: [String: CGRect], _ after: [String: CGRect], sourceLocation: SourceLocation = #_sourceLocation) {
        expectRowsCompared(before, after, sourceLocation: sourceLocation)
        expectNoRowMoved(before, after, sourceLocation: sourceLocation)
    }

    /// The run has rows on screen on both sides of the fill-in to compare, and one above the card
    /// when the card itself was on screen, so a hold check can't pass by comparing nothing.
    private func expectRowsCompared(_ before: [String: CGRect], _ after: [String: CGRect], sourceLocation: SourceLocation = #_sourceLocation) {
        #expect(!before.isEmpty, "no rows on screen before the fill-in", sourceLocation: sourceLocation)
        let compared = before.filter { $0.key != "request" && after[$0.key] != nil }
        #expect(!compared.isEmpty, "no row on screen both before and after the fill-in", sourceLocation: sourceLocation)
        if let card = before["request"] {
            #expect(compared.values.contains { $0.minY < card.minY }, "no row above the card compared", sourceLocation: sourceLocation)
        }
    }

    private func expectNoRowMoved(_ before: [String: CGRect], _ after: [String: CGRect], sourceLocation: SourceLocation = #_sourceLocation) {
        for (id, frame) in before where id != "request" {
            guard let moved = after[id] else { continue }
            #expect(abs(moved.minY - frame.minY) < 0.5, "row \(id) moved from \(frame.minY) to \(moved.minY)", sourceLocation: sourceLocation)
        }
    }

    // 40 rows below puts the card above the viewport, where its row's cached height misses.
    @Test("A one-line split fills in without moving the rows around it", arguments: [0, 3, 40])
    func oneLineSplit_holdsRows(rowsBelow: Int) async {
        let run = await fillIn(with: Self.oneLineSplit, rowsBelow: rowsBelow)
        expectRowsHold(run.before, run.after)
    }

    @Test("A two-line sealed title fills in without moving the rows around it", arguments: [0, 3, 40])
    func twoLineSplit_holdsRows(rowsBelow: Int) async throws {
        let run = await fillIn(
            from: card(Self.sealed(Self.twoLineSplit), placeholderTitle: try placeholder(sealing: Self.twoLineSplit.title)),
            to: card(Self.twoLineSplit),
            rowsBelow: rowsBelow
        )
        expectRowsHold(run.before, run.after)
    }

    @Test("An ended split's sealed title fills in without moving the rows around it", arguments: [0, 3, 40])
    func expiredSplit_holdsRows(rowsBelow: Int) async throws {
        let expired = ChatPaymentRequestContent.Card(
            title: "Sunday Request",
            progressLine: "$5 paid, $15 requested",
            fraction: 1.0 / 3,
            statusLine: "Expired",
            isEnded: true
        )
        let run = await fillIn(
            from: card(Self.sealed(expired), placeholderTitle: try placeholder(sealing: expired.title)),
            to: card(expired),
            rowsBelow: rowsBelow
        )
        expectRowsHold(run.before, run.after)
    }

    /// `card` as it draws while its chat's seal hasn't opened the title: everything but the title.
    private static func sealed(_ card: ChatPaymentRequestContent.Card) -> ChatPaymentRequestContent.Card {
        ChatPaymentRequestContent.Card(
            title: "",
            progressLine: card.progressLine,
            fraction: card.fraction,
            statusLine: card.statusLine,
            isEnded: card.isEnded
        )
    }

    @Test("A collection fills in without moving the rows around it", arguments: [0, 3, 40])
    func collection_holdsRows(rowsBelow: Int) async {
        let run = await fillIn(with: Self.openCollection, rowsBelow: rowsBelow)
        // A request that isn't held yet draws as a split, the common card, until it loads; off screen
        // above, the bottom-pinned transcript absorbs it.
        guard rowsBelow < 40 else { return expectRowsHold(run.before, run.after) }
        expectRowsCompared(run.before, run.after)
        withKnownIssue("An unheld request's kind is unknown until it loads") {
            expectNoRowMoved(run.before, run.after)
        }
    }

    @Test("A request row placed before the seal opens its title takes the title without moving the rows around it", arguments: [0, 3])
    func requestRow_holdsRows(rowsBelow: Int) async throws {
        let closed = await fillIn(
            from: event(.closed, caption: "Alex closed", title: nil, placeholderTitle: try placeholder(sealing: "Dinner")),
            to: event(.closed, caption: "Alex closed", title: "Dinner"),
            rowsBelow: rowsBelow
        )
        expectRowsHold(closed.before, closed.after)
        let marked = await fillIn(
            from: event(
                .markedPaid,
                caption: "Alex marked you and 3 others as paid",
                title: nil,
                placeholderTitle: try placeholder(sealing: "Weekend groceries")
            ),
            to: event(.markedPaid, caption: "Alex marked you and 3 others as paid", title: "Weekend groceries"),
            rowsBelow: rowsBelow
        )
        expectRowsHold(marked.before, marked.after)
    }

    @Test("A one-line sealed title in a multi-byte script fills in without moving the rows around it", arguments: [
        "Ужин в ресторане",
        "週末の焼肉パーティー",
        "Pizza 🍕🍺🎉🥳🎂🍰",
    ])
    func multiByteTitle_holdsRows(title: String) async throws {
        let split = ChatPaymentRequestContent.Card(
            title: title,
            progressLine: "$40 paid, $100 requested",
            fraction: 0.4,
            statusLine: "2 days left to pay",
            isEnded: false
        )
        for rowsBelow in [0, 3] {
            let run = await fillIn(
                from: card(Self.sealed(split), placeholderTitle: try placeholder(sealing: title)),
                to: card(split),
                rowsBelow: rowsBelow
            )
            expectRowsHold(run.before, run.after)
        }
    }

    @Test("A one-line sealed title with a description fills in without moving the rows around it", arguments: [0, 3])
    func titleWithDescription_holdsRows(rowsBelow: Int) async throws {
        let split = ChatPaymentRequestContent.Card(
            title: "Dinner at Luigi's",
            progressLine: "$40 paid, $100 requested",
            fraction: 0.4,
            statusLine: "2 days left to pay",
            isEnded: false
        )
        let run = await fillIn(
            from: card(Self.sealed(split), placeholderTitle: try placeholder(sealing: split.title, description: "Tip included")),
            to: card(split),
            rowsBelow: rowsBelow
        )
        expectRowsHold(run.before, run.after)
    }

    @Test("A request row's sealed title in a multi-byte script fills in without moving the rows around it", arguments: [0, 3])
    func requestRowMultiByteTitle_holdsRows(rowsBelow: Int) async throws {
        let title = "Ужин в ресторане"
        let run = await fillIn(
            from: event(.closed, caption: "Alex closed", title: nil, placeholderTitle: try placeholder(sealing: title)),
            to: event(.closed, caption: "Alex closed", title: title),
            rowsBelow: rowsBelow
        )
        expectRowsHold(run.before, run.after)
    }

    /// `PaymentRequestText` sizes placeholders away from the fonts, so its one-line limits are pinned
    /// against the card as the transcript draws it.
    @Test("The one-line placeholder limits match the card's title line")
    func oneLineLimits_matchCardTitleLine() throws {
        let width = ChatViewController.cashCardWidth(available: 390, traits: UITraitCollection(preferredContentSizeCategory: .large))
        func height(title: String, placeholder: String? = nil) -> CGFloat {
            let content = ChatPaymentRequestContent.Card(
                title: title,
                progressLine: "$40 paid, $100 requested",
                fraction: 0.4,
                statusLine: "2 days left to pay",
                isEnded: false
            )
            // The cell's margins around the card.
            return UIHostingController(rootView: PaymentRequestCard(content: content, placeholderTitle: placeholder).padding(16))
                .sizeThatFits(in: CGSize(width: width, height: 10_000)).height
        }
        let oneLine = height(title: "Dinner")
        let longest = try placeholder(sealing: String(repeating: "a", count: PaymentRequestText.oneLinePlaceholderLength))
        // Two-byte Cyrillic, the densest common script per byte: up to the limit fits one line, past it wraps.
        let fits = "Ужин в кафе у реки"
        let wraps = "Билеты в кино и ужин"

        #expect(longest.count == PaymentRequestText.oneLinePlaceholderLength)
        #expect(height(title: "", placeholder: longest) == oneLine)
        #expect(height(title: "", placeholder: longest + "xxx") > oneLine)
        #expect(fits.utf8.count <= PaymentRequestText.oneLineTextBytes)
        #expect(height(title: fits) == oneLine)
        #expect(wraps.utf8.count > PaymentRequestText.oneLineTextBytes)
        #expect(height(title: wraps) > oneLine)
    }

    @Test("A request row's sealed title long enough to wrap fills in without moving the rows around it", arguments: [0, 3])
    func requestRowWrappingTitle_holdsRows(rowsBelow: Int) async throws {
        let title = "Weekend groceries at the farmers market downtown"
        let caption = "Alex marked you and 3 others as paid"
        let run = await fillIn(
            from: event(.markedPaid, caption: caption, title: nil, placeholderTitle: try placeholder(sealing: title)),
            to: event(.markedPaid, caption: caption, title: title),
            rowsBelow: rowsBelow
        )
        expectRowsHold(run.before, run.after)
    }

    @Test("A sealed card's VoiceOver label reads the status and amounts, never the placeholder")
    func sealedCard_spokenTextOmitsTitle() throws {
        let expired = ChatPaymentRequestContent.Card(title: "", progressLine: "$2 paid, $8 requested", fraction: 0.25, statusLine: "Expired", isEnded: true)
        let placeholder = try placeholder(sealing: "Dinner")
        let spoken = PaymentRequestCard.spokenText(content: expired, placeholderTitle: placeholder)

        #expect(spoken == "Request, $2 paid, $8 requested, Expired")
        #expect(!spoken.contains(placeholder))
        #expect(!spoken.contains("Request title"))
        #expect(!spoken.contains("xxxxx"))
    }

    @Test("A filled card's VoiceOver label reads its title")
    func filledCard_spokenTextIncludesTitle() {
        #expect(PaymentRequestCard.spokenText(content: Self.oneLineSplit, placeholderTitle: nil) == "Request, Dinner, $40 paid, $100 requested, 2 days left to pay")
    }

    @Test("A loading card's VoiceOver label reads no placeholder title")
    func loadingCard_spokenTextOmitsTitle() {
        #expect(!PaymentRequestCard.spokenText(content: nil, placeholderTitle: nil).contains("Request title"))
    }
}
