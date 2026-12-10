//
//  ChatRowHeightCache.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import UIKit
import ChatLayout
import FlipcashCore

/// The heights transcript rows last measured at, shared across conversations so a chat opens with its
/// rows at their real heights instead of a flat estimate.
@MainActor
public final class ChatRowHeightCache {

    /// What a row's measured height depends on: which row it is and what it shows, the width it was laid
    /// out in, and the Dynamic Type size.
    struct Key: Hashable {
        let id: String
        // The row's hash stands in for its content, so the cache never keeps a closed chat's rows (and
        // any thumbnail bytes they carry) alive. Two contents sharing a hash cost only a re-measure:
        // a cached height is an estimate the cell still corrects.
        let content: Int
        let width: CGFloat
        let contentSize: UIContentSizeCategory

        /// Creates the key for `item` laid out at `width` in the `contentSize` text size.
        init(item: ChatItem, width: CGFloat, contentSize: UIContentSizeCategory) {
            self.id = item.id
            self.content = item.hashValue
            self.width = width
            self.contentSize = contentSize
        }
    }

    /// The most heights the cache holds at once.
    let capacity: Int

    // Two generations stand in for least-recently-used order: when `recent` fills it becomes `older`
    // and the previous `older` is dropped, and a hit in `older` moves back into `recent`.
    private var recent: [Key: CGFloat] = [:]
    private var older: [Key: CGFloat] = [:]

    /// Creates a cache that holds at most `capacity` heights.
    init(capacity: Int) {
        precondition(capacity >= 2, "Each generation holds half the capacity")
        self.capacity = capacity
    }

    /// The cache every transcript in the app shares.
    public static let shared = ChatRowHeightCache(capacity: 1_000)

    /// How many heights the cache holds.
    var count: Int { recent.count + older.count }

    /// The height last measured for `key`, or nil when that row hasn't been measured at that width and
    /// text size.
    func height(for key: Key) -> CGFloat? {
        if let height = recent[key] { return height }
        guard let height = older.removeValue(forKey: key) else { return nil }
        insert(height, for: key)
        return height
    }

    /// Records the height a cell measured for `key`, replacing any earlier one.
    func store(_ height: CGFloat, for key: Key) {
        older.removeValue(forKey: key)
        insert(height, for: key)
    }

    /// Drops every stored height, as logout does.
    public func removeAll() {
        recent = [:]
        older = [:]
    }

    private func insert(_ height: CGFloat, for key: Key) {
        if recent[key] == nil, recent.count >= capacity / 2 {
            older = recent
            recent = [:]
        }
        recent[key] = height
    }
}

/// ChatLayout, reporting each height a cell measures so the transcript can keep it.
final class ChatMeasuringLayout: CollectionViewChatLayout {

    /// Called with a row's index path and the height its cell just measured.
    var didMeasureItem: ((IndexPath, CGFloat) -> Void)?

    override func invalidationContext(
        forPreferredLayoutAttributes preferredAttributes: UICollectionViewLayoutAttributes,
        withOriginalAttributes originalAttributes: UICollectionViewLayoutAttributes
    ) -> UICollectionViewLayoutInvalidationContext {
        let context = super.invalidationContext(
            forPreferredLayoutAttributes: preferredAttributes,
            withOriginalAttributes: originalAttributes
        )
        if preferredAttributes.representedElementCategory == .cell {
            didMeasureItem?(preferredAttributes.indexPath, preferredAttributes.size.height)
        }
        return context
    }
}
