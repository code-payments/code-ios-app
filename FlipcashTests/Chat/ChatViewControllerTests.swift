//
//  ChatViewControllerTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
import ChatLayout
import FlipcashCore
@testable import FlipcashUI

@MainActor
@Suite("ChatViewController rendering")
struct ChatViewControllerTests {

    private func item(_ i: Int, _ sender: ChatMessage.Sender = .me) -> ChatItem {
        .message(ChatMessage(id: "msg-\(i)", text: "message \(i)", sender: sender))
    }

    @Test("Update renders one item per message")
    func update_rendersOneItemPerMessage() {
        let controller = ChatViewController()
        controller.loadViewIfNeeded()
        controller.update(items: (0..<12).map { item($0, $0.isMultiple(of: 2) ? .me : .other) })
        #expect(controller.collectionView.numberOfItems(inSection: 0) == 12)
    }

    @Test("A later update replaces the previous transcript")
    func update_replacesPreviousTranscript() {
        let controller = ChatViewController()
        controller.loadViewIfNeeded()
        controller.update(items: (0..<5).map { item($0) })
        #expect(controller.collectionView.numberOfItems(inSection: 0) == 5)
        controller.update(items: (0..<3).map { item(100 + $0, .other) })
        #expect(controller.collectionView.numberOfItems(inSection: 0) == 3)
    }

    @Test("Items pushed before the view loads are applied once it loads")
    func update_beforeViewLoads_appliesOnLoad() {
        let controller = ChatViewController()
        controller.update(items: (0..<4).map { item($0) })
        controller.loadViewIfNeeded()
        #expect(controller.collectionView.numberOfItems(inSection: 0) == 4)
    }

    @Test("Prepending an older page grows the transcript")
    func update_prependOlderPage_growsTranscript() {
        let controller = ChatViewController()
        controller.loadViewIfNeeded()
        controller.update(items: (80..<100).map { item($0) })
        #expect(controller.collectionView.numberOfItems(inSection: 0) == 20)
        controller.update(items: (60..<100).map { item($0) })
        #expect(controller.collectionView.numberOfItems(inSection: 0) == 40)
    }

    @Test("Appending a message grows the transcript by one")
    func update_appendMessage_growsByOne() {
        let controller = ChatViewController()
        controller.loadViewIfNeeded()
        let base = (0..<10).map { item($0) }
        controller.update(items: base)
        #expect(controller.collectionView.numberOfItems(inSection: 0) == 10)
        controller.update(items: base + [item(99, .other)])
        #expect(controller.collectionView.numberOfItems(inSection: 0) == 11)
    }

    @Test("A send's receipt migration + grouping flip + insert applies as one batch")
    func update_receiptMigrationWithInsert_appliesInOneBatch() async {
        // A new own message updates the previous row (receipt migrates off it, isContinuedByNext
        // flips) in the same push that inserts the new row. On a live window this must apply as a
        // single batch update — reconfigure + insert together — without throwing or dropping rows.
        let controller = ChatViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()

        let before = (0..<8).map { item($0, $0.isMultiple(of: 2) ? .me : .other) } + [
            .message(ChatMessage(id: "sent-1", text: "first send", sender: .me, receipt: .delivered)),
        ]
        controller.update(items: before)
        for _ in 0..<3 {
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))
        }

        let after = (0..<8).map { item($0, $0.isMultiple(of: 2) ? .me : .other) } + [
            .message(ChatMessage(id: "sent-1", text: "first send", sender: .me, isContinuedByNext: true, joinsBubbleBelow: true)),
            .message(ChatMessage(id: "sent-2", text: "second send", sender: .me, isContinuationFromPrevious: true, joinsBubbleAbove: true, receipt: .delivered)),
        ]
        controller.update(items: after)
        #expect(controller.collectionView.numberOfItems(inSection: 0) == after.count)
    }

    @Test("An arrival while typing (update + delete + insert) applies as one batch")
    func update_arrivalWhileTyping_appliesInOneBatch() async {
        // The riskiest merged shape: the typing indicator deletes, the reply inserts at the same
        // position, and the previous row reconfigures — all in one batch on a live window.
        let controller = ChatViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()

        let before: [ChatItem] = (0..<8).map { item($0, $0.isMultiple(of: 2) ? .me : .other) } + [
            .message(ChatMessage(id: "them-1", text: "typing next", sender: .other)),
            .typingIndicator(typists: []),
        ]
        controller.update(items: before)
        for _ in 0..<3 {
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))
        }

        let after: [ChatItem] = (0..<8).map { item($0, $0.isMultiple(of: 2) ? .me : .other) } + [
            .message(ChatMessage(id: "them-1", text: "typing next", sender: .other, isContinuedByNext: true, joinsBubbleBelow: true)),
            .message(ChatMessage(id: "them-2", text: "the reply", sender: .other, isContinuationFromPrevious: true, joinsBubbleAbove: true)),
        ]
        controller.update(items: after)
        #expect(controller.collectionView.numberOfItems(inSection: 0) == after.count)
    }

    @Test("Opens at the bottom (newest message) on first layout")
    func opensAtBottom() async {
        let controller = ChatViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()

        controller.update(items: (0..<40).map {
            item($0, $0.isMultiple(of: 2) ? .me : .other)
        })

        // Let layout and self-sizing settle across a few main-runloop turns.
        for _ in 0..<6 {
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))
        }

        let collectionView = controller.collectionView!
        let maxOffset = max(0, collectionView.contentSize.height
            - collectionView.bounds.height
            + collectionView.adjustedContentInset.bottom)
        #expect(maxOffset > 100) // content must exceed the viewport for "bottom" to mean anything
        #expect(abs(collectionView.contentOffset.y - maxOffset) < 2,
                "should open at the bottom — offset \(collectionView.contentOffset.y) vs max \(maxOffset)")
    }

    // MARK: - First layout

    /// Opens `items` the way a push does: handed over before the view loads, then laid out once in a
    /// window. The window comes back so it outlives the checks.
    private func openRecordingBuiltRows(
        _ items: [ChatItem]
    ) -> (controller: ChatViewController, recorder: BuiltRowRecorder, window: UIWindow) {
        let controller = ChatViewController()
        controller.update(items: items)
        controller.loadViewIfNeeded()
        let recorder = BuiltRowRecorder(base: controller)
        controller.collectionView.dataSource = recorder
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.view.layoutIfNeeded()
        return (controller, recorder, window)
    }

    private func settle(_ controller: ChatViewController) async {
        for _ in 0..<6 {
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))
        }
    }

    @Test("The first layout builds only the rows at the bottom, not the top of the transcript")
    func firstLayout_buildsOnlyBottomRows() async {
        let items = (0..<80).map { item($0, $0.isMultiple(of: 2) ? .me : .other) }
        let (controller, recorder, window) = openRecordingBuiltRows(items)

        let built = recorder.built
        #expect(!built.isEmpty)
        #expect((built.min() ?? 0) >= 50, "the open built rows \(built.sorted())")

        await settle(controller)
        let collectionView = controller.collectionView!
        let maxOffset = collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom
        #expect(abs(collectionView.contentOffset.y - maxOffset) < 2,
                "should open at the bottom — offset \(collectionView.contentOffset.y) vs max \(maxOffset)")
        _ = window
    }

    @Test("The first layout on an unread divider builds only the rows from the divider down")
    func firstLayout_unreadDivider_buildsOnlyDividerRows() async {
        var items = (0..<80).map { item($0, $0.isMultiple(of: 2) ? .me : .other) }
        items.insert(.unreadDivider(count: 50), at: 30)
        let (controller, recorder, window) = openRecordingBuiltRows(items)

        let built = recorder.built
        #expect(!built.isEmpty)
        #expect(built.allSatisfy { (28...60).contains($0) }, "the open built rows \(built.sorted())")

        await settle(controller)
        let collectionView = controller.collectionView!
        let divider = collectionView.layoutAttributesForItem(at: IndexPath(item: 30, section: 0))!.frame
        let visibleTop = collectionView.contentOffset.y + collectionView.adjustedContentInset.top
        #expect(abs(divider.minY - visibleTop) < 2, "divider top \(divider.minY) vs visible top \(visibleTop)")
        _ = window
    }

    @Test("An unread divider whose rows all fit from the bottom opens at the bottom, building only those rows")
    func firstLayout_unreadDividerNearBottom_opensAtBottom() async {
        var items = (0..<80).map { item($0, $0.isMultiple(of: 2) ? .me : .other) }
        items.insert(.unreadDivider(count: 3), at: 77)
        let (controller, recorder, window) = openRecordingBuiltRows(items)

        let built = recorder.built
        #expect((built.min() ?? 0) >= 50, "the open built rows \(built.sorted())")

        await settle(controller)
        let collectionView = controller.collectionView!
        let maxOffset = collectionView.contentSize.height - collectionView.bounds.height + collectionView.adjustedContentInset.bottom
        #expect(abs(collectionView.contentOffset.y - maxOffset) < 2,
                "should open at the bottom — offset \(collectionView.contentOffset.y) vs max \(maxOffset)")
        _ = window
    }

    @Test("A scroll to the bottom in the same turn as a divider open isn't pulled back by the open's re-anchor",
          arguments: [false, true])
    func scrollToBottomAfterDividerOpen_staysAtBottom(animated: Bool) async throws {
        var items = (0..<80).map { item($0, $0.isMultiple(of: 2) ? .me : .other) }
        items.insert(.unreadDivider(count: 50), at: 30)
        let (controller, _, window) = openRecordingBuiltRows(items)
        let opened = controller.collectionView.contentOffset.y

        controller.scrollToBottom(animated: animated)
        let target = controller.collectionView.contentOffset.y
        try #require(target - opened > 100, "the scroll moved from \(opened) to \(target)")
        let offsets = OffsetLog()
        let observation = controller.collectionView.observe(\.contentOffset, options: [.new]) { _, change in
            if let y = change.newValue?.y { offsets.ys.append(y) }
        }
        // Past the open's queued re-anchor and the scroll's own landing.
        try await Task.sleep(for: .milliseconds(600))
        observation.invalidate()

        let lowest = offsets.ys.min() ?? target
        #expect(lowest > target - 200, "the offset fell back to \(lowest) on the way to \(target)")
        _ = window
    }

    private final class OffsetLog: @unchecked Sendable {
        var ys: [CGFloat] = []
    }

    @Test("A link-bearing message dequeues the tappable link cell; plain text uses the label cell")
    func linkMessage_usesLinkCell() {
        let controller = ChatViewController()
        controller.loadViewIfNeeded()
        let link = ChatMessage(id: "link", text: "see https://apple.com", sender: .me,
                               linkPreview: LinkPreview(url: URL(string: "https://apple.com")!))
        let plain = ChatMessage(id: "plain", text: "hello there", sender: .me)
        controller.update(items: [.message(link), .message(plain)])

        let linkCell = controller.collectionView(controller.collectionView, cellForItemAt: IndexPath(item: 0, section: 0))
        let plainCell = controller.collectionView(controller.collectionView, cellForItemAt: IndexPath(item: 1, section: 0))
        #expect(linkCell is ChatLinkMessageCell)
        #expect(plainCell is ChatMessageCell)
    }

    @Test("Jumping to a message flashes it, and only it")
    func scrollToMessage_flashesTarget() async {
        let controller = ChatViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.update(items: (0..<40).map { item($0, $0.isMultiple(of: 2) ? .me : .other) })
        for _ in 0..<6 {
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))
        }

        // Lands synchronously: the jump materializes the row it scrolls to rather than waiting for
        // the next layout pass.
        controller.scrollToMessage(id: "msg-30")

        let flashing = controller.collectionView.visibleCells
            .compactMap { $0 as? ChatMessageCell }
            .filter(\.bubbleView.isFlashingAttention)
        #expect(flashing.count == 1, "exactly one row should be flashing, not \(flashing.count)")
    }

    @Test("A jump far up a transcript of tall rows lands with the target centred", arguments: [false, true])
    func scrollToMessage_tallRows_landsCentred(animated: Bool) async {
        let controller = ChatViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        // Every row is several times the layout's 56pt estimate, as a photo is, so rows that have
        // never been on screen sit at estimated positions until something lays them out.
        let tall = Array(repeating: "a line long enough to wrap across the bubble", count: 6).joined(separator: " ")
        let items = (0..<60).map { i in
            ChatItem.message(ChatMessage(id: "msg-\(i)", text: "\(i) \(tall)", sender: i.isMultiple(of: 2) ? .me : .other))
        }
        controller.update(items: items)
        for _ in 0..<6 {
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))
        }

        if animated {
            controller.scrollToMessage(id: "msg-10")
        } else {
            // The deferred path: the page carrying the row arrives after the jump was asked for.
            controller.update(items: Array(items.suffix(20)))
            controller.scrollToMessage(id: "msg-10")
            controller.update(items: items)
        }
        for _ in 0..<15 {
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))
        }

        let collectionView = controller.collectionView!
        let frame = collectionView.layoutAttributesForItem(at: IndexPath(item: 10, section: 0))!.frame
        let visible = collectionView.bounds.inset(by: collectionView.adjustedContentInset)
        #expect(visible.contains(frame), "target \(frame) should be on screen in \(visible)")
        #expect(abs(frame.midY - visible.midY) < 2, "target centre \(frame.midY) vs visible centre \(visible.midY)")
    }

    @Test("A row asked for before it is loaded flashes once the page carrying it arrives")
    func scrollToMessage_pendingTarget_flashesOnArrival() {
        let controller = ChatViewController()
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.update(items: (20..<40).map { item($0) })
        controller.view.layoutIfNeeded()

        controller.scrollToMessage(id: "msg-5")
        #expect(controller.collectionView.visibleCells.compactMap { $0 as? ChatMessageCell }
            .allSatisfy { !$0.bubbleView.isFlashingAttention })

        // The older page lands. Like the in-window jump above this is synchronous — the update
        // carrying the row performs the waiting jump before it returns — so the flash is asserted at
        // the same point, before ChatLayout starts settling the reloaded rows off their estimates.
        controller.update(items: (0..<40).map { item($0) })

        let flashing = controller.collectionView.visibleCells
            .compactMap { $0 as? ChatMessageCell }
            .filter(\.bubbleView.isFlashingAttention)
        #expect(flashing.count == 1, "the arrived row should be the one flashing, not \(flashing.count) rows")
    }

    @Test("A recycled bubble drops a flash meant for the row it was showing")
    func flash_clearedWhenBubbleTakesAnotherRow() {
        let bubble = ChatBubbleView()
        bubble.configure(with: ChatMessage(id: "a", text: "first", sender: .me))
        bubble.flashAttention()
        #expect(bubble.isFlashingAttention)

        bubble.configure(with: ChatMessage(id: "b", text: "second", sender: .me))
        #expect(!bubble.isFlashingAttention)
    }
}

@MainActor
@Suite("Transcript row spacing")
struct ChatRowSpacingTests {

    /// The gap the transcript leaves after row `index` of `items` — the delegate's answer, or the
    /// base spacing where it declines to give one, which is what the layout itself would apply.
    private func gap(after index: Int, in items: [ChatItem]) -> CGFloat {
        let controller = ChatViewController()
        controller.loadViewIfNeeded()
        controller.update(items: items)
        let layout = controller.collectionView.collectionViewLayout as! CollectionViewChatLayout
        return controller.interItemSpacing(layout, after: IndexPath(item: index, section: 0))
            ?? layout.settings.interItemSpacing
    }

    private func message(
        _ id: String,
        _ sender: ChatMessage.Sender,
        continuedByNext: Bool = false
    ) -> ChatItem {
        .message(ChatMessage(
            id: id,
            content: .text("hi"),
            sender: sender,
            isContinuedByNext: continuedByNext,
            joinsBubbleBelow: continuedByNext
        ))
    }

    @Test("A bare emoji row below a bubble takes the normal gap, not the run's tight one")
    func emojiRowBreaksTheTightGap() {
        let items: [ChatItem] = [
            .message(ChatMessage(id: "1", text: "hi", sender: .me, isContinuedByNext: true)),
            .message(ChatMessage(id: "2", text: "👍", sender: .me, isContinuationFromPrevious: true, isEmojiOnly: true)),
        ]
        #expect(gap(after: 0, in: items) == 10)
    }

    @Test("A run from one sender stays tight")
    func groupedRun_isTight() {
        let items = [message("1", .me, continuedByNext: true), message("2", .me)]
        #expect(gap(after: 0, in: items) == ChatStyle.runGap)
        #expect(ChatStyle.runGap < ChatStyle.momentGap)
    }

    @Test("Two messages from one sender outside the grouping window take the normal gap")
    func ungroupedSameSender_isNormal() {
        let items = [message("1", .me), message("2", .me)]
        #expect(gap(after: 0, in: items) == 10)
    }

    @Test("A change of speaker takes the widest gap")
    func senderFlip_isWide() {
        let items = [message("1", .me, continuedByNext: true), message("2", .other)]
        #expect(gap(after: 0, in: items) == ChatStyle.speakerGap)
        #expect(ChatStyle.speakerGap > ChatStyle.momentGap)
    }

    @Test("A date separator takes the normal gap on both sides")
    func dateSeparator_isNormalOnBothSides() {
        let items = [
            message("1", .me, continuedByNext: true),
            .dateSeparator(id: "sep", text: "Today"),
            message("2", .me, continuedByNext: true),
        ]
        #expect(gap(after: 0, in: items) == 10)
        #expect(gap(after: 1, in: items) == 10)
    }

    // The dots are appended after the grouping pass and never join a run, so the message above
    // them is never marked as continued — which is what puts a new turn's gap under it.
    @Test("The typing indicator reads as a new turn, not a continuation")
    func typingIndicator_isNotAContinuation() {
        let items: [ChatItem] = [message("1", .other), .typingIndicator(typists: [])]
        #expect(gap(after: 0, in: items) == 10)
    }
}

@Suite("ChatViewController card layout width")
struct ChatViewControllerCardLayoutWidthTests {

    @Test("A phone's cards size against its full width")
    func phoneWidth_isUnchanged() {
        #expect(ChatViewController.cardLayoutWidth(402) == 402)
    }

    @Test("A wide screen's cards size against a large phone's width")
    func wideScreen_isCapped() {
        #expect(ChatViewController.cardLayoutWidth(720) == ChatViewController.maxCardLayoutWidth)
    }

    @MainActor
    @Test("A request ticket is the message's 264 pt, and a split request keeps the cash card's width")
    func requestTicket_isMessageWidth() {
        let traits = UITraitCollection(preferredContentSizeCategory: .large)
        let ticket = PaymentRequestTicket(
            audience: .group,
            headline: .amount("$1.00 each"),
            title: "Motion check",
            from: "From you",
            status: .group(paidCount: 0, paidPayers: []),
            action: .collected(total: "$0.00")
        )
        func card(_ ticket: PaymentRequestTicket?) -> ChatPaymentRequestContent {
            ChatPaymentRequestContent(requestID: Data([1]), card: .init(
                title: "Motion check", progressLine: "", fraction: nil, statusLine: "", isEnded: false, ticket: ticket
            ))
        }
        #expect(ChatViewController.requestCardWidth(for: card(ticket), available: 402, traits: traits) == 264)
        #expect(ChatViewController.requestCardWidth(for: card(nil), available: 402, traits: traits) == ChatStyle.cardWidth)
        #expect(ChatViewController.requestCardWidth(for: card(ticket), available: 280, traits: traits) == 280 - ChatColumnCell.rowInset * 2)
    }

    @Test("The gutter a photo prefetch sizes against is the avatar plus its 8 pt of space")
    func authorGutter_matchesTheAvatar() {
        #expect(ChatPhotoBubbleLayout.authorGutterWidth == ChatAuthorAvatarView.size + 8)
    }
}

/// Forwards to the transcript's data source and notes each row a cell is built for.
@MainActor
final class BuiltRowRecorder: NSObject, UICollectionViewDataSource {
    private let base: UICollectionViewDataSource
    private(set) var built: [Int] = []

    init(base: UICollectionViewDataSource) {
        self.base = base
    }

    func collectionView(_ collectionView: UICollectionView, numberOfItemsInSection section: Int) -> Int {
        base.collectionView(collectionView, numberOfItemsInSection: section)
    }

    func collectionView(_ collectionView: UICollectionView, cellForItemAt indexPath: IndexPath) -> UICollectionViewCell {
        built.append(indexPath.item)
        return base.collectionView(collectionView, cellForItemAt: indexPath)
    }
}
