//
//  UnreadReadMemoTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import Foundation
import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("UnreadReadMemo")
struct UnreadReadMemoTests {

    private struct ReadFailed: Error {}

    private let key = ReadWatermarkStamps.Key(conversationID: .test(1), messageID: MessageID(value: 8))

    /// Lets the main queue run what it holds, ending the current run-loop turn.
    private func endTurn() async {
        await withCheckedContinuation { continuation in
            DispatchQueue.main.async { continuation.resume() }
        }
    }

    @Test("A read is kept within a revision, nil included")
    func keepsReadWithinRevision() throws {
        let memo = UnreadReadMemo()
        var reads = 0

        for _ in 0..<3 {
            _ = try memo.storedUnreadSeq(of: key, revision: 1) { reads += 1; return nil }
        }

        #expect(reads == 1)
    }

    @Test("A new revision reads again")
    func newRevisionReadsAgain() throws {
        let memo = UnreadReadMemo()
        _ = try memo.storedUnreadSeq(of: key, revision: 1) { nil }

        let seq = try memo.storedUnreadSeq(of: key, revision: 2) { 5 }

        #expect(seq == 5)
    }

    @Test("The next turn reads again")
    func nextTurnReadsAgain() async throws {
        let memo = UnreadReadMemo()
        _ = try memo.storedUnreadSeq(of: key, revision: 1) { nil }
        await endTurn()

        let seq = try memo.storedUnreadSeq(of: key, revision: 1) { 5 }

        #expect(seq == 5)
    }

    @Test("A failed read is passed on and not kept")
    func failedReadIsNotKept() throws {
        let memo = UnreadReadMemo()
        #expect(throws: ReadFailed.self) {
            try memo.sharePaymentsToOthers(over: range(after: 8), revision: 1) { throw ReadFailed() }
        }

        let count = try memo.sharePaymentsToOthers(over: range(after: 8), revision: 1) { 2 }

        #expect(count == 2)
    }

    @Test("A share-payment count is kept per range")
    func sharePaymentsKeptPerRange() throws {
        let memo = UnreadReadMemo()
        _ = try memo.sharePaymentsToOthers(over: range(after: 8), revision: 1) { 2 }

        let moved = try memo.sharePaymentsToOthers(over: range(after: 12), revision: 1) { 1 }
        let kept = try memo.sharePaymentsToOthers(over: range(after: 8), revision: 1) { 9 }

        #expect(moved == 1)
        #expect(kept == 2)
    }

    @Test("The newest message is kept per chat")
    func newestKeptPerChat() throws {
        let memo = UnreadReadMemo()
        let message = ConversationMessage(
            id: MessageID(value: 19), senderID: UUID(), content: .text("m19"),
            date: Date(timeIntervalSince1970: 19), unreadSeq: 11
        )
        _ = try memo.newest(in: .test(1), revision: 1) { message }

        let other = try memo.newest(in: .test(2), revision: 1) { nil }
        let kept = try memo.newest(in: .test(1), revision: 1) { nil }

        #expect(other == nil)
        #expect(kept?.id == message.id)
    }

    private func range(after: UInt64) -> UnreadReadMemo.Range {
        UnreadReadMemo.Range(conversationID: .test(1), after: MessageID(value: after), through: MessageID(value: 20))
    }
}
