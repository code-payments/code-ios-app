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

    @Test(
        "Item 2: the stored cursor refused or failed with INTERNAL on the first page reads the feed by date",
        arguments: [ErrorFetchTransactionHistory.internalFailure, .rejected]
    )
    func cursorRejected_readsWholeFeed(error: ErrorFetchTransactionHistory) async throws {
        let pages = Pages { _, since in
            if since != nil { throw error }
            return Page(items: [Self.item(.received)], lastID: Self.pageEnd)
        }

        let read = await AccessKeyHoldServer.readFeed(after: Self.cursor, pageSize: 2) { try pages.fetch($0) }
        let feed = try #require(read)

        #expect(pages.reads == [Self.cursor, nil])
        #expect(!feed.cursorKnown)
        #expect(feed.items.count == 1)
    }

    @Test(
        "Item 2: a first-page failure that says nothing about the cursor leaves the check owed",
        arguments: [ErrorFetchTransactionHistory.unknown, .transportFailure, .cancelled, .denied]
    )
    func firstPageOtherFailure_owed(error: ErrorFetchTransactionHistory) async {
        let pages = Pages { _, since in
            if since != nil { throw error }
            return Page(items: [Self.item(.received)], lastID: Self.pageEnd)
        }

        let feed = await AccessKeyHoldServer.readFeed(after: Self.cursor, pageSize: 2) { try pages.fetch($0) }

        #expect(feed == nil)
        #expect(pages.reads == [Self.cursor])
    }

    @Test("Item 2: a first-page error that isn't a history error leaves the check owed")
    func firstPageNonRPCError_owed() async {
        let pages = Pages { _, since in
            if since != nil { throw CancellationError() }
            return Page(items: [Self.item(.received)], lastID: Self.pageEnd)
        }

        let feed = await AccessKeyHoldServer.readFeed(after: Self.cursor, pageSize: 2) { try pages.fetch($0) }

        #expect(feed == nil)
        #expect(pages.reads == [Self.cursor])
    }

    @Test("Item 2: a refused cursor whose by-date read is refused too leaves the check owed")
    func cursorRejected_fallbackRefused_owed() async {
        let pages = Pages { _, _ in throw ErrorFetchTransactionHistory.rejected }

        let feed = await AccessKeyHoldServer.readFeed(after: Self.cursor, pageSize: 2) { try pages.fetch($0) }

        #expect(feed == nil)
        #expect(pages.reads == [Self.cursor, nil])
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
                throw ErrorFetchTransactionHistory.internalFailure
            }
        }

        let feed = await AccessKeyHoldServer.readFeed(after: Self.cursor, pageSize: 2) { try pages.fetch($0) }

        #expect(feed == nil)
        #expect(pages.reads == [Self.cursor, Self.pageEnd])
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
        #expect(!feed.isTruncated)
    }

    // MARK: - Round 5 item 5 -

    private static let droppedID = PublicKey.usdf

    private static func activity(id: PublicKey, kind: Activity.Kind) -> Activity {
        Activity(
            id: id,
            state: .completed,
            kind: kind,
            title: "",
            exchangedFiat: .mockOne,
            date: Date(timeIntervalSince1970: 1_800_000_000),
            metadata: nil
        )
    }

    /// Answers every page full, and refuses to answer past `limit` reads so a missing cap fails
    /// instead of hanging.
    private static func endlessPages(limit: Int = 25, rejectingCursor: Bool = false) -> Pages {
        Pages { index, since in
            if rejectingCursor, since == Self.cursor { throw ErrorFetchTransactionHistory.rejected }
            guard index < limit else { throw ErrorFetchTransactionHistory.unknown }
            return Page(items: [Self.item(.other), Self.item(.other)], lastID: Self.pageEnd)
        }
    }

    @Test("Round 5 item 5: a notification that fails to parse still counts toward a full page, and the next page reads after it")
    func droppedNotification_pagesFromServerCursor() async throws {
        let pages = Pages { index, _ in
            switch index {
            case 0:
                // The server sent two notifications; the second, its last, failed to parse.
                AccessKeyHoldServer.feedPage(ActivityPage(
                    activities: [Self.activity(id: Self.pageEnd, kind: .gave)],
                    notificationCount: 2,
                    lastNotificationID: Self.droppedID
                ))
            default:
                AccessKeyHoldServer.feedPage(ActivityPage(
                    activities: [Self.activity(id: Self.pageEnd, kind: .received)],
                    notificationCount: 1,
                    lastNotificationID: Self.pageEnd
                ))
            }
        }

        let read = await AccessKeyHoldServer.readFeed(after: Self.cursor, pageSize: 2) { try pages.fetch($0) }
        let feed = try #require(read)

        #expect(pages.reads == [Self.cursor, Self.droppedID])
        #expect(feed.items.map(\.kind) == [.other, .received])
        #expect(!feed.isTruncated)
    }

    @Test("Round 5 item 5: a full page whose last id can't be read stops there and reads as truncated")
    func fullPageWithoutLastID_truncated() async throws {
        let pages = Pages { _, _ in
            Page(items: [Self.item(.other), Self.item(.other)], lastID: nil)
        }

        let read = await AccessKeyHoldServer.readFeed(after: Self.cursor, pageSize: 2) { try pages.fetch($0) }
        let feed = try #require(read)

        #expect(pages.reads == [Self.cursor])
        #expect(feed.isTruncated)
    }

    @Test("Round 5 item 5: a feed still full at the page cap stops there and reads as truncated")
    func pageCap_truncated() async throws {
        let pages = Self.endlessPages()

        let read = await AccessKeyHoldServer.readFeed(after: Self.cursor, pageSize: 2) { try pages.fetch($0) }
        let feed = try #require(read)

        #expect(pages.reads.count == AccessKeyHoldServer.feedPageCap)
        #expect(feed.isTruncated)
        #expect(feed.cursorKnown)
    }

    @Test("Round 5 item 5: the by-date read after a refused cursor stops at the page cap too")
    func pageCap_byDateRead_truncated() async throws {
        let pages = Self.endlessPages(rejectingCursor: true)

        let read = await AccessKeyHoldServer.readFeed(after: Self.cursor, pageSize: 2) { try pages.fetch($0) }
        let feed = try #require(read)

        #expect(pages.reads.count == 1 + AccessKeyHoldServer.feedPageCap)
        #expect(feed.isTruncated)
        #expect(!feed.cursorKnown)
    }

    @Test("Round 5 item 5: a feed that ends on the cap's last page isn't truncated")
    func pageCap_endsOnLastPage_notTruncated() async throws {
        let pages = Pages { index, _ in
            index < AccessKeyHoldServer.feedPageCap - 1
                ? Page(items: [Self.item(.other), Self.item(.other)], lastID: Self.pageEnd)
                : Page(items: [Self.item(.other)], lastID: Self.pageEnd)
        }

        let read = await AccessKeyHoldServer.readFeed(after: Self.cursor, pageSize: 2) { try pages.fetch($0) }
        let feed = try #require(read)

        #expect(pages.reads.count == AccessKeyHoldServer.feedPageCap)
        #expect(!feed.isTruncated)
    }
}
