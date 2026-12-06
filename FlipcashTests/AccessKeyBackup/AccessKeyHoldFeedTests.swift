//
//  AccessKeyHoldFeedTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// How an end-of-hold check pages the activity feed, and when a lost cursor falls back to dates.
@Suite("Access Key hold feed paging")
@MainActor
struct AccessKeyHoldFeedTests {

    private typealias Page = AccessKeyHoldServer.FeedPage

    private static let cursor = PublicKey.mock
    private static let pageEnd = PublicKey.usdcAuthority

    private static func item(_ kind: AccessKeyFunding.FeedKind) -> AccessKeyFunding.FeedItem {
        AccessKeyFunding.FeedItem(kind: kind, isCompleted: true, date: Date(timeIntervalSince1970: 1_800_000_000), isAfterCursor: false)
    }

    /// Answers each page read from `answer`, recording the cursor it was read after.
    private final class Pages {
        var reads: [PublicKey?] = []
        let answer: (Int, PublicKey?) throws -> Page

        init(answer: @escaping (Int, PublicKey?) throws -> Page) {
            self.answer = answer
        }

        func fetch(_ since: PublicKey?) throws -> Page {
            reads.append(since)
            return try answer(reads.count - 1, since)
        }
    }

    @Test("Item 2: the stored cursor rejected on the first page reads the whole feed by date")
    func cursorRejected_readsWholeFeed() async throws {
        let pages = Pages { _, since in
            if since != nil { throw ErrorFetchTransactionHistory.unknown }
            return Page(items: [Self.item(.received)], lastID: Self.pageEnd)
        }

        let read = await AccessKeyHoldServer.readFeed(after: Self.cursor, pageSize: 2) { try pages.fetch($0) }
        let feed = try #require(read)

        #expect(pages.reads == [Self.cursor, nil])
        #expect(!feed.cursorKnown)
        #expect(feed.items.count == 1)
    }

    @Test("Item 2: a later page failing leaves the check owed instead of reading the whole feed by date")
    func laterPageFails_owed() async {
        let pages = Pages { _, since in
            switch since {
            case Self.cursor?:
                return Page(items: [Self.item(.other), Self.item(.other)], lastID: Self.pageEnd)
            case nil:
                return Page(items: [Self.item(.received)], lastID: Self.pageEnd)
            default:
                throw ErrorFetchTransactionHistory.unknown
            }
        }

        let feed = await AccessKeyHoldServer.readFeed(after: Self.cursor, pageSize: 2) { try pages.fetch($0) }

        #expect(feed == nil)
        #expect(pages.reads == [Self.cursor, Self.pageEnd])
    }

    @Test("Item 2: a timed-out first page leaves the check owed")
    func firstPageTimesOut_owed() async {
        let pages = Pages { _, _ in throw ErrorFetchTransactionHistory.transportFailure }

        let feed = await AccessKeyHoldServer.readFeed(after: Self.cursor, pageSize: 2) { try pages.fetch($0) }

        #expect(feed == nil)
        #expect(pages.reads == [Self.cursor])
    }

    @Test("Item 2: every page after the cursor is read and marked after it")
    func pagesAfterCursor_read() async throws {
        let pages = Pages { index, _ in
            index == 0
                ? Page(items: [Self.item(.other), Self.item(.other)], lastID: Self.pageEnd)
                : Page(items: [Self.item(.received)], lastID: nil)
        }

        let read = await AccessKeyHoldServer.readFeed(after: Self.cursor, pageSize: 2) { try pages.fetch($0) }
        let feed = try #require(read)

        #expect(pages.reads == [Self.cursor, Self.pageEnd])
        #expect(feed.cursorKnown)
        #expect(feed.items.count == 3)
        #expect(feed.items.allSatisfy { $0.isAfterCursor })
    }
}
