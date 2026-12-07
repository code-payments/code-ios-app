//
//  AccessKeyFundingVectorTests.swift
//  FlipcashTests
//

import Foundation
import Testing
@testable import Flipcash

/// Runs the shared `access_key_funding.json` vectors, copied byte-identical from the orchestrator's
/// `test-vectors/`, through the production pass-through payment rules.
@Suite("Access Key funding vectors")
struct AccessKeyFundingVectorTests {

    private final class BundleToken {}

    struct Constants: Decodable {
        let cursor_grace_s: Double
        let hold_timeout_s: Double
        let hold_cap_s: Double
        let top_up_dust_floor_quarks: String
    }

    struct Holding: Decodable {
        let mint: String
        let quarks: String
    }

    struct HoldingsCase: Decodable {
        let id: String
        let holdings: [Holding]
        let expected_funded: Bool
    }

    struct ResolutionCase: Decodable {
        let id: String
        let intent_status: String?
        let payer_record_paid: Bool
        let charge: String
        let request_state: String
        let top_up_pending: Bool
        let since_anchor_s: Double
        let expected: String
    }

    struct FeedEntry: Decodable {
        let id: String
        let type: String
        let state: String
        let ts: Double
        let after_cursor: Bool
    }

    struct EndOfHoldCase: Decodable {
        let id: String
        let hold_start_ts: Double
        let cursor_known: Bool
        let feed_fetch_ok: Bool
        let feed: [FeedEntry]
        let balance_fetch_ok: Bool
        let balances: [Holding]
        let hold_outcome: String
        let top_up_mint: String
        let dust_floor_quarks: String
        let expected: String
    }

    struct Fixture: Decodable {
        let constants: Constants
        let holdings: [HoldingsCase]
        let hold_resolution: [ResolutionCase]
        let end_of_hold: [EndOfHoldCase]
    }

    private func loadFixture() throws -> Fixture {
        let bundle = Bundle(for: BundleToken.self)
        let url = try #require(bundle.url(forResource: "access_key_funding", withExtension: "json"))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    private func quarks(_ holdings: [Holding]) throws -> [UInt64] {
        try holdings.map { try #require(UInt64($0.quarks), "\($0.quarks)") }
    }

    private func balances(_ holdings: [Holding], topUpMint: String) throws -> [AccessKeyFunding.Balance] {
        try holdings.map {
            AccessKeyFunding.Balance(quarks: try #require(UInt64($0.quarks), "\($0.quarks)"), isTopUpToken: $0.mint == topUpMint)
        }
    }

    @Test("The constants match the shared vectors")
    func constants() throws {
        let fixture = try loadFixture()
        #expect(fixture.constants.hold_timeout_s == AccessKeyFunding.holdTimeout)
        #expect(fixture.constants.hold_cap_s == AccessKeyFunding.holdCap)
        #expect(fixture.constants.cursor_grace_s == AccessKeyFunding.cursorGrace)
        #expect(UInt64(fixture.constants.top_up_dust_floor_quarks) == AccessKeyPaymentHolds.topUpDustFloor)
    }

    @Test("Every holdings vector reads funded as expected")
    func holdings() throws {
        let fixture = try loadFixture()
        #expect(!fixture.holdings.isEmpty)
        for vector in fixture.holdings {
            #expect(AccessKeyFunding.funded(try quarks(vector.holdings)) == vector.expected_funded, "\(vector.id)")
        }
    }

    @Test("Every hold resolution vector resolves as expected")
    func holdResolution() throws {
        let fixture = try loadFixture()
        #expect(!fixture.hold_resolution.isEmpty)
        for vector in fixture.hold_resolution {
            let resolution = AccessKeyFunding.resolve(
                intentStatus: try intentStatus(vector.intent_status),
                payerRecordPaid: vector.payer_record_paid,
                charge: try #require(charge(vector.charge), "\(vector.id)"),
                requestState: try #require(requestState(vector.request_state), "\(vector.id)"),
                topUpPending: vector.top_up_pending,
                sinceAnchor: vector.since_anchor_s
            )
            #expect(name(resolution) == vector.expected, "\(vector.id)")
        }
    }

    @Test("Every end-of-hold vector checks as expected")
    func endOfHold() throws {
        let fixture = try loadFixture()
        #expect(!fixture.end_of_hold.isEmpty)
        for vector in fixture.end_of_hold {
            let feed = try vector.feed.map { entry in
                AccessKeyFunding.FeedItem(
                    kind: try #require(feedKind(entry.type), "\(vector.id)"),
                    isCompleted: entry.state == "COMPLETED",
                    date: Date(timeIntervalSince1970: entry.ts),
                    isAfterCursor: entry.after_cursor
                )
            }
            let check = AccessKeyFunding.endOfHold(
                holdStart: Date(timeIntervalSince1970: vector.hold_start_ts),
                cursorKnown: vector.cursor_known,
                feed: vector.feed_fetch_ok ? feed : nil,
                balances: vector.balance_fetch_ok ? try balances(vector.balances, topUpMint: vector.top_up_mint) : nil,
                afterPaid: try #require(paid(vector.hold_outcome), "\(vector.id)"),
                dustFloor: try #require(UInt64(vector.dust_floor_quarks), "\(vector.id)")
            )
            #expect(name(check) == vector.expected, "\(vector.id)")
        }
    }

    // MARK: - Mapping -

    private func paid(_ outcome: String) -> Bool? {
        switch outcome {
        case "paid": return true
        case "timed_out", "not_charged", "not_paid": return false
        default:
            Issue.record("Unknown hold outcome \(outcome)")
            return nil
        }
    }

    private func intentStatus(_ raw: String?) throws -> AccessKeyFunding.IntentStatus? {
        switch raw {
        case nil: return nil
        case "ALREADY_PAID": return .alreadyPaid
        case "OK": return .ok
        case let other?:
            Issue.record("Unknown intent status \(other)")
            return nil
        }
    }

    private func charge(_ raw: String) -> AccessKeyFunding.Charge? {
        switch raw {
        case "authorized": .authorized
        case "declined": .declined
        case "cancelled": .cancelled
        case "top_up_failed": .topUpFailed
        default: nil
        }
    }

    private func requestState(_ raw: String) -> AccessKeyFunding.RequestState? {
        switch raw {
        case "open": .open
        case "closed": .closed
        case "expired": .expired
        case "completed": .completed
        case "missing": .missing
        case "unknown": .unknown
        default: nil
        }
    }

    private func feedKind(_ raw: String) -> AccessKeyFunding.FeedKind? {
        switch raw {
        case "received_crypto": .received
        case "deposited_crypto": .deposited
        case "bought_crypto": .bought
        default: nil
        }
    }

    private func name(_ resolution: AccessKeyFunding.Resolution) -> String {
        switch resolution {
        case .paid: "paid"
        case .notCharged: "not_charged"
        case .notPaid: "not_paid"
        case .timedOut: "timed_out"
        case .unknown: "unknown"
        }
    }

    private func name(_ check: AccessKeyFunding.Check) -> String {
        switch check {
        case .eligible: "eligible"
        case .notEligible: "not_eligible"
        case .owed: "owed"
        }
    }
}
