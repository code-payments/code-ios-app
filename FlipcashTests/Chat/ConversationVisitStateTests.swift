//
//  ConversationVisitStateTests.swift
//  FlipcashTests
//

import Testing
import Foundation
import FlipcashCore
import FlipcashStore
@testable import Flipcash
@testable import FlipcashUI

/// The chat screen's body only builds the first coordinator; replacing one is the id-change path's job.
@MainActor
@Suite("ConversationVisitState")
struct ConversationVisitStateTests {

    @Test("The body's read keeps a held coordinator for another chat; only the sync path replaces it")
    func firstCoordinatorNeverReplaces() throws {
        let (database, _) = try Database.makeTemp()
        let mock = MockConversations()
        let controller = ConversationController(
            fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
            contactNaming: MockDMContactNaming(),
            database: database,
            owner: .generate()!, selfUserID: UUID()
        )
        var made: [ConversationID] = []
        let make: (ConversationID) -> ConversationLoadCoordinator = { id in
            made.append(id)
            return ConversationLoadCoordinator(
                conversationID: id,
                controller: controller,
                session: .mock,
                knownAuthors: KnownAuthorDirectory(read: { [:] }, fetch: { _ in throw CancellationError() }, cache: { _ in })
            )
        }
        let visit = ConversationVisitState()

        let first = try #require(visit.firstCoordinator(for: .test(1), make: make))
        let again = visit.firstCoordinator(for: .test(2), make: make)

        #expect(again === first)
        #expect(made == [.test(1)])

        let swapped = visit.ensureCoordinator(for: .test(2), make: make)
        #expect(swapped !== first)
        #expect(made == [.test(1), .test(2)])
    }
}
