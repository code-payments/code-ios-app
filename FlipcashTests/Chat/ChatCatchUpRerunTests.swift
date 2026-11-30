//
//  ChatCatchUpRerunTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
import FlipcashStore
@testable import Flipcash

@MainActor
@Suite("Chat catch-up — a trigger that lands mid-run")
struct ChatCatchUpRerunTests {

    private func makeController(_ mock: MockConversations) -> ConversationController {
        ConversationController(
            fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
            contactNaming: MockDMContactNaming(),
            database: try! Database.makeTemp().database,
            owner: .generate()!, selfUserID: UUID()
        )
    }

    /// A controller holding one feed conversation, `.test(1)`, whose `GetDelta` answers head 5.
    private func makeLoadedController(_ mock: MockConversations) async -> ConversationController {
        mock.feed = [Conversation(id: .test(1), members: [], lastMessage: nil, lastActivity: Date(timeIntervalSince1970: 100))]
        mock.deltaHead = 5
        let controller = makeController(mock)
        await controller.loadFeed()
        return controller
    }

    @Test("Triggers during a run add one more run, which starts from the first run's head")
    func midRunTriggers_runOnceMore() async throws {
        let mock = MockConversations()
        let controller = await makeLoadedController(mock)

        mock.holdDelta()
        let first = Task { await controller.catchUp(conversationID: .test(1)) }
        try await waitUntil { mock.deltaAfterSequences.count == 1 }

        await controller.catchUp(conversationID: .test(1))
        await controller.catchUp(conversationID: .test(1))
        mock.releaseDelta()
        await first.value

        #expect(mock.deltaAfterSequences == [0, 5])
    }

    @Test("stop() during a run drops the run a mid-run trigger asked for")
    func stopMidRun_skipsRerun() async throws {
        let mock = MockConversations()
        let controller = await makeLoadedController(mock)

        mock.holdDelta()
        let first = Task { await controller.catchUp(conversationID: .test(1)) }
        try await waitUntil { mock.deltaAfterSequences.count == 1 }

        await controller.catchUp(conversationID: .test(1))
        controller.stop()
        mock.releaseDelta()
        await first.value

        #expect(mock.deltaAfterSequences == [0])
    }
}
