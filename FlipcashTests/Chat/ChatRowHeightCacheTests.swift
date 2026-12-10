//
//  ChatRowHeightCacheTests.swift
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
@Suite("Chat row height cache")
struct ChatRowHeightCacheTests {

    private func key(
        _ item: ChatItem,
        width: CGFloat = 390,
        contentSize: UIContentSizeCategory = .large
    ) -> ChatRowHeightCache.Key {
        ChatRowHeightCache.Key(item: item, width: width, contentSize: contentSize)
    }

    private func row(_ id: String, _ text: String = "hello") -> ChatItem {
        .message(ChatMessage(id: id, text: text, sender: .other))
    }

    // MARK: - Lookup

    @Test("A stored height comes back for the same row, width and text size")
    func storedHeightIsReturned() {
        let cache = ChatRowHeightCache(capacity: 10)
        cache.store(72, for: key(row("a")))
        #expect(cache.height(for: key(row("a"))) == 72)
    }

    @Test("A row measured at another width is not reused")
    func otherWidthMisses() {
        let cache = ChatRowHeightCache(capacity: 10)
        cache.store(72, for: key(row("a"), width: 390))
        #expect(cache.height(for: key(row("a"), width: 844)) == nil)
    }

    @Test("A row measured at another Dynamic Type size is not reused")
    func otherTextSizeMisses() {
        let cache = ChatRowHeightCache(capacity: 10)
        cache.store(72, for: key(row("a"), contentSize: .large))
        #expect(cache.height(for: key(row("a"), contentSize: .accessibilityExtraLarge)) == nil)
    }

    @Test("An edited row is not sized from its old text")
    func editedRowMisses() {
        let cache = ChatRowHeightCache(capacity: 10)
        cache.store(72, for: key(row("a", "short")))
        #expect(cache.height(for: key(row("a", "a much longer edit that wraps onto more lines"))) == nil)
    }

    @Test("A reaction added to a row is a different row to the cache")
    func reactedRowMisses() {
        let cache = ChatRowHeightCache(capacity: 10)
        let plain = ChatMessage(id: "a", text: "hello", sender: .other)
        let reacted = ChatMessage(
            id: "a",
            text: "hello",
            sender: .other,
            reactions: [ReactionPill(emoji: "👍", count: 1, selfReacted: true, pending: false)]
        )
        cache.store(40, for: key(.message(plain)))
        #expect(cache.height(for: key(.message(reacted))) == nil)
    }

    @Test("A new measurement replaces the old one")
    func remeasureReplaces() {
        let cache = ChatRowHeightCache(capacity: 10)
        cache.store(40, for: key(row("a")))
        cache.store(180, for: key(row("a")))
        #expect(cache.height(for: key(row("a"))) == 180)
        #expect(cache.count == 1)
    }

    @Test("Clearing the cache drops every height")
    func removeAllEmpties() {
        let cache = ChatRowHeightCache(capacity: 4)
        for id in ["a", "b", "c"] { cache.store(40, for: key(row(id))) }
        cache.removeAll()
        #expect(cache.count == 0)
        #expect(cache.height(for: key(row("a"))) == nil)
    }

    // MARK: - Capacity

    @Test("The cache never holds more than its capacity")
    func staysWithinCapacity() {
        let cache = ChatRowHeightCache(capacity: 4)
        for i in 0..<50 {
            cache.store(CGFloat(i), for: key(row("\(i)")))
            #expect(cache.count <= 4)
        }
        #expect(cache.height(for: key(row("0"))) == nil)
        #expect(cache.height(for: key(row("49"))) == 49)
    }

    @Test("A height read recently outlives one that wasn't")
    func recentlyReadSurvives() {
        let cache = ChatRowHeightCache(capacity: 4)
        cache.store(1, for: key(row("a")))
        cache.store(2, for: key(row("b")))
        cache.store(3, for: key(row("c")))
        _ = cache.height(for: key(row("a")))
        cache.store(4, for: key(row("d")))
        #expect(cache.height(for: key(row("b"))) == nil)
        #expect(cache.height(for: key(row("a"))) == 1)
    }

    // MARK: - Transcript

    private func longTranscript() -> [ChatItem] {
        (0..<60).map { i in
            let text = i.isMultiple(of: 3)
                ? "message \(i) that runs long enough to wrap onto a second and maybe a third line of the bubble"
                : "message \(i)"
            return .message(ChatMessage(id: "msg-\(i)", text: text, sender: i.isMultiple(of: 2) ? .me : .other))
        }
    }

    /// Opens `items` in a window on the test host's scene, which a trait override needs to reach the
    /// collection view.
    private func open(_ items: [ChatItem], cache: ChatRowHeightCache) throws -> (ChatViewController, UIWindow) {
        let controller = ChatViewController(rowHeights: cache)
        controller.update(items: items)
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.collectionView.layoutIfNeeded()
        return (controller, window)
    }

    private func settle(_ controller: ChatViewController) async {
        for _ in 0..<6 {
            controller.collectionView.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))
        }
    }

    private func close(_ window: UIWindow) {
        window.isHidden = true
        window.rootViewController = nil
    }

    @Test("Opening a transcript keeps the heights its cells measured")
    func openingStoresMeasuredHeights() async throws {
        let cache = ChatRowHeightCache(capacity: 1_000)
        let (controller, window) = try open(longTranscript(), cache: cache)
        defer { close(window) }
        await settle(controller)
        let visible = controller.collectionView.indexPathsForVisibleItems
        #expect(!visible.isEmpty)
        let layout = controller.collectionView.collectionViewLayout as! CollectionViewChatLayout
        for indexPath in visible {
            let frame = try #require(layout.layoutAttributesForItem(at: indexPath)?.frame)
            #expect(controller.sizeForItem(layout, at: indexPath) == .estimated(CGSize(width: 390, height: frame.height)))
        }
    }

    @Test("A reopened transcript lays out at its measured heights on the first pass")
    func reopenStartsAtMeasuredHeights() async throws {
        let cache = ChatRowHeightCache(capacity: 1_000)
        let items = longTranscript()
        let (first, firstWindow) = try open(items, cache: cache)
        await settle(first)
        let settledHeight = first.collectionView.contentSize.height
        close(firstWindow)

        let (second, secondWindow) = try open(items, cache: cache)
        defer { close(secondWindow) }
        // Before anything settles: every row the first visit measured is already at its height.
        #expect(abs(second.collectionView.contentSize.height - settledHeight) < 1)
        let bottom = second.collectionView.contentSize.height - second.collectionView.bounds.height
            + second.collectionView.adjustedContentInset.bottom
        #expect(abs(second.collectionView.contentOffset.y - bottom) < 2)
    }

    @Test("A Dynamic Type change sizes rows from what they measure at the new size")
    func textSizeChangeKeysByNewSize() async throws {
        let cache = ChatRowHeightCache(capacity: 1_000)
        let items = longTranscript()
        let (controller, window) = try open(items, cache: cache)
        defer { close(window) }
        controller.traitOverrides.preferredContentSizeCategory = .large
        await settle(controller)
        let layout = controller.collectionView.collectionViewLayout as! CollectionViewChatLayout
        let last = IndexPath(item: items.count - 1, section: 0)
        let regular = try #require(cache.height(for: key(items[last.item], contentSize: .large)))

        controller.traitOverrides.preferredContentSizeCategory = .accessibilityExtraLarge
        await settle(controller)
        let large = try #require(cache.height(for: key(items[last.item], contentSize: .accessibilityExtraLarge)))
        #expect(large > regular)
        #expect(controller.sizeForItem(layout, at: last) == .estimated(CGSize(width: 390, height: large)))
        // The default size's height is still there for a switch back.
        #expect(cache.height(for: key(items[last.item], contentSize: .large)) == regular)
    }
}
