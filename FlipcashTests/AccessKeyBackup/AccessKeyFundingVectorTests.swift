//
//  AccessKeyFundingVectorTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// Runs the shared `access_key_funding.json` vectors, copied byte-identical from the orchestrator's
/// `test-vectors/`, through the production minimum-funded rule and presentation gate.
@Suite("Access Key funding vectors")
struct AccessKeyFundingVectorTests {

    private final class BundleToken {}

    struct Constants: Decodable {
        let usdf_min_quarks: String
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

    struct PresentationCase: Decodable {
        let id: String
        let backed_up: Bool
        let first_load_done: Bool
        let at_presentation_point: Bool
        let payment_in_flight: Bool
        let pending_top_up_record: Bool
        let balance_refresh_owed: Bool
        let holdings: [Holding]
        let expected_present: Bool
    }

    struct Fixture: Decodable {
        let constants: Constants
        let holdings: [HoldingsCase]
        let presentation: [PresentationCase]
    }

    private func loadFixture() throws -> Fixture {
        let bundle = Bundle(for: BundleToken.self)
        let url = try #require(bundle.url(forResource: "access_key_funding", withExtension: "json"))
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    /// The fixture names mints; USDF is the real one, the others are any two distinct other mints.
    private func mint(_ name: String) throws -> PublicKey {
        switch name {
        case "usdf": .usdf
        case "community-a": .usdc
        case "community-b": .mock
        default: throw VectorError.unknownMint(name)
        }
    }

    private enum VectorError: Error {
        case unknownMint(String)
    }

    private func holdings(_ vectors: [Holding]) throws -> [AccessKeyFunding.Holding] {
        try vectors.map {
            AccessKeyFunding.Holding(mint: try mint($0.mint), quarks: try #require(UInt64($0.quarks), "\($0.quarks)"))
        }
    }

    @Test("The constants match the shared vectors")
    func constants() throws {
        let fixture = try loadFixture()
        #expect(UInt64(fixture.constants.usdf_min_quarks) == AccessKeyFunding.usdfMinQuarks)
    }

    @Test("Every holdings vector reads funded as expected")
    func holdings() throws {
        let fixture = try loadFixture()
        #expect(!fixture.holdings.isEmpty)
        for vector in fixture.holdings {
            #expect(AccessKeyFunding.funded(try holdings(vector.holdings)) == vector.expected_funded, "\(vector.id)")
        }
    }

    @Test("Every presentation vector presents as expected")
    func presentation() throws {
        let fixture = try loadFixture()
        #expect(!fixture.presentation.isEmpty)
        for vector in fixture.presentation {
            let gate = AccessKeyFunding.Presentation(
                backedUp: vector.backed_up,
                firstLoadDone: vector.first_load_done,
                atPresentationPoint: vector.at_presentation_point,
                paymentInFlight: vector.payment_in_flight,
                pendingTopUpRecord: vector.pending_top_up_record,
                balanceRefreshOwed: vector.balance_refresh_owed,
                holdings: try holdings(vector.holdings)
            )
            #expect(AccessKeyFunding.shouldPresent(gate) == vector.expected_present, "\(vector.id)")
        }
    }
}
