import Foundation
import Testing
@testable import FlipcashCore

/// `test-vectors/withdraw_v2.json` (orchestrator commit f3d6daaa): the Withdraw v2 fee constants and
/// where a refreshed estimate lands. The canonical copy lives in the orchestrator repo; this one is
/// synced byte for byte. Never edit it locally. `quote_landings` are ``WithdrawQuoteLanding``; the
/// `pricing_*` sections are ``WithdrawPricingTests``. The iOS app has no planner that `cases` and
/// `executable_cases` describe, so nothing here reads them.
@Suite struct WithdrawV2FundingTests {

    struct Fixture: Decodable, Sendable {
        let algorithm: String
        let constants: Constants
        let quoteLandings: [QuoteLanding]
    }

    struct Constants: Decodable, Sendable {
        let dollarsFeeBps: Int64
        let houseSellFeeBps: Int64
        let minorDigits: Int
        let minorUnitMicros: Int64
        let dustFloorMicros: Int64
        let quoteDropBps: Int64
    }

    struct QuoteLanding: Decodable, Sendable, CustomTestStringConvertible {
        let name: String
        let previousMicros: Int64
        let newMicros: Int64
        let differenceMicros: Int64
        let landing: String
        let requiresAccept: Bool

        var testDescription: String { name }
    }

    static let fixture: Fixture = {
        let url = Bundle.module.url(forResource: "withdraw_v2", withExtension: "json", subdirectory: "Fixtures")!
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode(Fixture.self, from: Data(contentsOf: url))
    }()

    @Test("The fixture loads every quote landing and the app's fee constants")
    func fixtureLoads() {
        #expect(Self.fixture.algorithm == "withdraw-v2")
        #expect(Self.fixture.quoteLandings.count == 14)
        #expect(Self.fixture.constants.quoteDropBps == WithdrawQuoteLanding.dropThresholdBps)
        #expect(Self.fixture.constants.dollarsFeeBps == Int64(LaunchpadFee.dollarsFeeBps))
        #expect(Self.fixture.constants.houseSellFeeBps == Int64(LaunchpadFee.houseSellFeeBps))
        #expect(Self.fixture.constants.minorUnitMicros == microsPerMinorUnit(minorDigits: Self.fixture.constants.minorDigits))
        #expect(!isDust(Self.fixture.constants.dustFloorMicros, minorUnitMicros: Self.fixture.constants.minorUnitMicros))
        #expect(isDust(Self.fixture.constants.dustFloorMicros - 1, minorUnitMicros: Self.fixture.constants.minorUnitMicros))
    }

    // MARK: - Quote landings -

    @Test("A refreshed estimate lands where the fixture says", arguments: fixture.quoteLandings)
    func quoteLands(_ landing: QuoteLanding) {
        let result = WithdrawQuoteLanding(previousMicros: landing.previousMicros, newMicros: landing.newMicros)
        #expect(landing.newMicros - landing.previousMicros == landing.differenceMicros)
        #expect(Self.name(result) == landing.landing)
        #expect(result.requiresAccept == landing.requiresAccept)
    }

    // MARK: - Names -

    static func name(_ landing: WithdrawQuoteLanding) -> String {
        switch landing {
        case .updated: "3.5b"
        case .dropped: "3.5c"
        }
    }

    static func name(_ state: WithdrawFundingPlan.MoneyState) -> String {
        switch state {
        case .zero: "zero"
        case .atOrBelowFee: "at_or_below_fee"
        case .spendable: "spendable"
        }
    }

    static func name(_ status: WithdrawFundingPlan.Status) -> String {
        switch status {
        case .ok: "ok"
        case .overCeiling: "over_ceiling"
        case .belowMinimum: "below_minimum"
        case .preflightFailed: "preflight_failed"
        }
    }

    static func name(_ card: WithdrawFundingPlan.Card) -> String {
        switch card {
        case .dollarsOnly: "dollars_only"
        case .mixed: "mixed"
        }
    }
}
