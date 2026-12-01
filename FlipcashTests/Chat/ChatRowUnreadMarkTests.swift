//
//  ChatRowUnreadMarkTests.swift
//  FlipcashTests
//

import Testing
import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("Chat row unread mark")
struct ChatRowUnreadMarkTests {

    private let noRequests = ChatRowJoinRequests(requesterNames: [])
    private let oneRequest = ChatRowJoinRequests(requesterNames: ["Jasper"])

    private func mark(
        unread: Bool,
        count: Int?,
        requests: ChatRowJoinRequests? = nil,
        marked: Bool = false
    ) -> ChatRowUnreadMark {
        ChatRowUnreadMark(
            hasUnreadMessages: unread,
            unreadMessageCount: count,
            joinRequests: requests ?? noRequests,
            isMarkedUnread: marked
        )
    }

    // MARK: - Number

    @Test("A known unread count shows as a number")
    func knownCount() {
        #expect(mark(unread: true, count: 3) == .count(3))
    }

    @Test("A count above 99 reads 99+")
    func cappedCount() throws {
        let mark = mark(unread: true, count: 100)
        #expect(mark == .count(100))
        guard case .count(let total) = mark else { throw MarkError.notACount }
        #expect(UnreadCountLabel.text(for: total) == "99+")
    }

    @Test("Join requests add to the unread count")
    func countPlusRequests() {
        #expect(mark(unread: true, count: 3, requests: oneRequest) == .count(4))
    }

    @Test("Join requests alone show as a number")
    func requestsOnly() {
        #expect(mark(unread: false, count: nil, requests: ChatRowJoinRequests(requesterNames: ["A", "B"])) == .count(2))
    }

    @Test("A chat marked unread with a join request shows the request count, not a dot")
    func markedWithRequests() {
        #expect(mark(unread: false, count: nil, requests: oneRequest, marked: true) == .count(1))
    }

    // MARK: - Dot

    @Test("An unread chat whose count isn't known yet shows the dot")
    func unknownCount() {
        #expect(mark(unread: true, count: nil) == .dot)
    }

    @Test("An unknown count with a join request still shows the dot, never a number that's too low")
    func unknownCountWithRequest() {
        #expect(mark(unread: true, count: nil, requests: oneRequest) == .dot)
    }

    @Test("A chat marked unread with nothing counted shows the dot")
    func markedOnly() {
        #expect(mark(unread: false, count: nil, marked: true) == .dot)
    }

    @Test("Unread messages that count to zero show the dot rather than nothing")
    func unreadCountingZero() {
        #expect(mark(unread: true, count: 0) == .dot)
    }

    // MARK: - Nothing

    @Test("A read chat shows nothing")
    func read() {
        #expect(mark(unread: false, count: nil) == ChatRowUnreadMark.none)
    }

    @Test("A read chat ignores a leftover message count")
    func readIgnoresCount() {
        #expect(mark(unread: false, count: 5) == ChatRowUnreadMark.none)
    }

    @Test("Only a read row keeps its time grey")
    func timeColour() {
        #expect(!ChatRowUnreadMark.none.isUnread)
        #expect(ChatRowUnreadMark.dot.isUnread)
        #expect(ChatRowUnreadMark.count(1).isUnread)
    }

    private enum MarkError: Error {
        case notACount
    }
}
