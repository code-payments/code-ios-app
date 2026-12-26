//
//  StubHistoryFeed.swift
//  FlipcashTests
//

import FlipcashCore
@testable import Flipcash

/// The server side of a history sync: no new entries, and `items` whenever pending ones are asked for
/// by id. Counts requests, and can hold the answers by id until told to give them.
@MainActor
final class StubHistoryFeed {

    /// What the next request by id is answered with, fixed when the request arrives.
    var items: [Activity]
    /// While true, a request by id waits for ``release()``.
    var holdsItems = false

    private(set) var entryRequests = 0
    private(set) var itemRequests = 0
    private(set) var mostItemRequestsAtOnce = 0
    private var held: [CheckedContinuation<Void, Never>] = []
    private var itemRequestsInFlight = 0

    init(items: [Activity]) {
        self.items = items
    }

    var feed: HistoryController.Feed {
        HistoryController.Feed(
            entries: { _, _ in
                self.entryRequests += 1
                return []
            },
            entriesByID: { _ in await self.answerItems() }
        )
    }

    /// Answers every held request, newest first, and holds no more.
    func release() {
        holdsItems = false
        let waiting = held
        held = []
        waiting.reversed().forEach { $0.resume() }
    }

    private func answerItems() async -> [Activity] {
        let answer = items
        itemRequests += 1
        itemRequestsInFlight += 1
        mostItemRequestsAtOnce = max(mostItemRequestsAtOnce, itemRequestsInFlight)
        if holdsItems {
            await withCheckedContinuation { held.append($0) }
        }
        itemRequestsInFlight -= 1
        return answer
    }
}
