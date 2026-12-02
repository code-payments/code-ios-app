//
//  ChatOpenSyncVectorTests.swift
//  FlipcashCoreVectorsTests
//

import Foundation
import Testing
@testable import FlipcashCore

/// `test-vectors/chat_open_sync.json`. Synced copy: a failure is fixed in the canonical fixture or in
/// `ChatTranscriptSync`, never by editing the copy here.
struct ChatOpenSyncFixture: Decodable {

    struct Sync: Decodable {
        struct Expected: Decodable {
            let call: String
            let deltaAfter: UInt64?
            let refreshReactions: Bool
        }
        let name: String
        let trigger: String
        let cursor: UInt64
        let feedHead: UInt64?
        let expected: Expected
    }

    struct Seat: Decodable {
        struct Gap: Decodable {
            let after: UInt64
            let before: UInt64
        }
        struct Expected: Decodable {
            let gap: Gap?
            let cursor: UInt64
        }
        let name: String
        let storedNewest: UInt64?
        let pageOldest: UInt64
        let pageNewest: UInt64
        let cursor: UInt64
        let expected: Expected
    }

    struct LowerBound: Decodable {
        struct Row: Decodable {
            let id: UInt64
            let eventSequence: UInt64
        }
        struct Expected: Decodable {
            let storedNewest: UInt64?
            let gap: Seat.Gap?
        }
        let name: String
        let rows: [Row]
        let heldCursor: UInt64
        let pageOldest: UInt64
        let expected: Expected
    }

    let sync: [Sync]
    let seat: [Seat]
    let lowerBound: [LowerBound]

    static func load() throws -> ChatOpenSyncFixture {
        let url = try #require(
            Bundle.module.url(forResource: "chat_open_sync", withExtension: "json", subdirectory: "Fixtures")
        )
        return try JSONDecoder().decode(ChatOpenSyncFixture.self, from: Data(contentsOf: url))
    }
}

@Suite struct ChatOpenSyncVectorTests {

    @Test func syncMatchesTheCrossPlatformVectors() throws {
        let fixture = try ChatOpenSyncFixture.load()
        #expect(!fixture.sync.isEmpty)

        for vector in fixture.sync {
            let trigger = try #require(ChatTranscriptSync.Trigger(rawValue: vector.trigger), "\(vector.name): trigger")
            let plan = ChatTranscriptSync.plan(trigger: trigger, cursor: vector.cursor, feedHead: vector.feedHead)

            #expect(plan.call == call(vector.expected), "\(vector.name): call")
            #expect(plan.refreshesReactions == vector.expected.refreshReactions, "\(vector.name): refreshReactions")
        }
    }

    @Test func seatMatchesTheCrossPlatformVectors() throws {
        let fixture = try ChatOpenSyncFixture.load()
        #expect(!fixture.seat.isEmpty)

        for vector in fixture.seat {
            // The fixture's page ids stand in for its event-log head: in each case they coincide.
            let seat = ChatTranscriptSync.seat(
                storedNewest: vector.storedNewest,
                pageOldest: vector.pageOldest,
                pageHead: vector.pageNewest,
                cursor: vector.cursor
            )

            let gap = vector.expected.gap.map { ChatTranscriptSync.Gap(after: $0.after, before: $0.before) }
            #expect(seat.gap == gap, "\(vector.name): gap")
            #expect(seat.cursor == vector.expected.cursor, "\(vector.name): cursor")
        }
    }

    @Test func lowerBoundMatchesTheCrossPlatformVectors() throws {
        let fixture = try ChatOpenSyncFixture.load()
        #expect(!fixture.lowerBound.isEmpty)

        for vector in fixture.lowerBound {
            let storedNewest = ChatTranscriptSync.storedNewest(
                rows: vector.rows.map { ChatTranscriptSync.StoredRow(id: $0.id, eventSequence: $0.eventSequence) },
                heldCursor: vector.heldCursor,
                pageOldest: vector.pageOldest
            )
            let gap = vector.expected.gap.map { ChatTranscriptSync.Gap(after: $0.after, before: $0.before) }

            #expect(storedNewest == vector.expected.storedNewest, "\(vector.name): storedNewest")
            #expect(
                ChatTranscriptSync.gap(storedNewest: storedNewest, pageOldest: vector.pageOldest) == gap,
                "\(vector.name): gap"
            )

            // The store hands over two rows, not the whole transcript: the newest row below the page
            // that the held cursor reaches, and the newest row below the page at all. Both inputs have
            // to land on one answer.
            let below = vector.rows.filter { $0.id < vector.pageOldest }
            let narrowed = [
                below.filter { $0.eventSequence > 0 && $0.eventSequence <= vector.heldCursor }.max { $0.id < $1.id },
                below.max { $0.id < $1.id },
            ].compactMap { $0 }
            let narrowedNewest = ChatTranscriptSync.storedNewest(
                rows: narrowed.map { ChatTranscriptSync.StoredRow(id: $0.id, eventSequence: $0.eventSequence) },
                heldCursor: vector.heldCursor,
                pageOldest: vector.pageOldest
            )
            #expect(narrowedNewest == storedNewest, "\(vector.name): narrowed")
        }
    }

    private func call(_ expected: ChatOpenSyncFixture.Sync.Expected) -> ChatTranscriptSync.Call? {
        switch expected.call {
        case "newestPage": .newestPage
        case "delta": expected.deltaAfter.map { .delta(after: $0) }
        case "none": ChatTranscriptSync.Call.none
        default: nil
        }
    }
}
