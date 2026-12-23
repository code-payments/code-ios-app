import Foundation
import Testing
@testable import FlipcashCore

/// `test-vectors/withdraw_v2.json` (orchestrator commit 8904293f): the Withdraw v2 ceiling, the
/// funding order, the conversion fees and the amount checks. The canonical copy lives in the
/// orchestrator repo; this one is synced. Never edit it locally. The cases are raw planner
/// arithmetic, not what a send can run: see ``WithdrawFundingPlan/legsBelowMinimumTransfer``.
@Suite struct WithdrawV2FundingTests {

    struct Fixture: Decodable, Sendable {
        let algorithm: String
        let constants: Constants
        let cases: [Case]
    }

    struct Constants: Decodable, Sendable {
        let dollarsFeeBps: Int64
        let houseSellFeeBps: Int64
        let minorDigits: Int
        let minorUnitMicros: Int64
        let dustFloorMicros: Int64
    }

    struct Case: Decodable, Sendable, CustomTestStringConvertible {
        struct Input: Decodable, Sendable {
            let amountMicros: Int64
            let currency: String
            let minorDigits: Int
            let withdrawalFeeMicros: Int64
            let balances: [Balance]
        }

        struct Balance: Decodable, Sendable {
            let id: String
            let name: String
            let fiatMicros: Int64
            let poolSellFeeBps: Int?
        }

        struct Expected: Decodable, Sendable {
            let ceilingMicros: Int64
            let moneyState: String
            let minMicros: Int64
            let status: String
            let card: String?
            let legs: [Leg]
            let grossMicros: Int64?
            let conversionFeeMicros: Int64?
            let receiveMicros: Int64?
        }

        struct Leg: Decodable, Sendable, Equatable {
            let source: String
            let conversion: Bool
            let soldMicros: Int64
            let feeMicros: Int64
            let deliveredMicros: Int64
            let sellFeeBps: Int64
            let balanceMicros: Int64
            let partial: Bool
        }

        let name: String
        let input: Input
        let expected: Expected

        var testDescription: String { name }
    }

    static let fixture: Fixture = {
        let url = Bundle.module.url(forResource: "withdraw_v2", withExtension: "json", subdirectory: "Fixtures")!
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode(Fixture.self, from: Data(contentsOf: url))
    }()

    static let dollars = "dollars"

    /// The planner's balances as the app builds them: Dollars sell at no fee, any other currency at
    /// its pool's rate, or the house rate when the pool states none.
    static func balances(_ input: Case.Input) -> [CollectionFundingBalance] {
        input.balances.map {
            CollectionFundingBalance(
                id: $0.id,
                fiatMicros: $0.fiatMicros,
                sellFeeBps: $0.id == dollars
                    ? Int64(LaunchpadFee.dollarsFeeBps)
                    : Int64(LaunchpadFee.poolSellFeeBps($0.poolSellFeeBps))
            )
        }
    }

    static func plan(_ testCase: Case) throws -> WithdrawFundingPlan {
        try planWithdrawFunding(
            amountMicros: testCase.input.amountMicros,
            minorDigits: testCase.input.minorDigits,
            withdrawalFeeMicros: testCase.input.withdrawalFeeMicros,
            dollars: dollars,
            balances: balances(testCase.input)
        )
    }

    @Test("The fixture loads every case and the app's fee constants")
    func fixtureLoads() {
        #expect(Self.fixture.algorithm == "withdraw-v2")
        #expect(Self.fixture.cases.count == 38)
        #expect(Self.fixture.constants.dollarsFeeBps == Int64(LaunchpadFee.dollarsFeeBps))
        #expect(Self.fixture.constants.houseSellFeeBps == Int64(LaunchpadFee.houseSellFeeBps))
        #expect(Self.fixture.constants.minorUnitMicros == microsPerMinorUnit(minorDigits: Self.fixture.constants.minorDigits))
        #expect(!isDust(Self.fixture.constants.dustFloorMicros, minorUnitMicros: Self.fixture.constants.minorUnitMicros))
        #expect(isDust(Self.fixture.constants.dustFloorMicros - 1, minorUnitMicros: Self.fixture.constants.minorUnitMicros))
    }

    @Test("Plan matches every case to the micro", arguments: fixture.cases)
    func planMatches(_ testCase: Case) throws {
        let plan = try Self.plan(testCase)
        let expected = testCase.expected

        #expect(plan.ceilingMicros == expected.ceilingMicros)
        #expect(plan.minimumMicros == expected.minMicros)
        #expect(Self.name(plan.moneyState) == expected.moneyState)
        #expect(Self.name(plan.status) == expected.status)
        #expect(plan.card.map(Self.name) == expected.card)
        #expect(plan.grossMicros == expected.grossMicros)
        #expect(plan.conversionFeeMicros == expected.conversionFeeMicros)
        #expect(plan.receiveMicros == expected.receiveMicros)
        #expect(plan.legs.map(Self.leg) == expected.legs)
    }

    @Test("Only the last leg of a plan can be partial", arguments: fixture.cases)
    func onlyLastLegPartial(_ testCase: Case) throws {
        let legs = try Self.plan(testCase).legs
        #expect(legs.dropLast().allSatisfy { !$0.partial })
    }

    @Test("A sale under one smallest unit is flagged and leaves the raw status alone")
    func subMinorLegIsIsolated() throws {
        let testCase = try #require(Self.fixture.cases.first { $0.name == "mixed-one-micro-from-second-currency" })
        let plan = try Self.plan(testCase)

        #expect(plan.status == .ok)
        let flagged = try #require(plan.legsBelowMinimumTransfer.first)
        #expect(plan.legsBelowMinimumTransfer.count == 1)
        #expect(flagged.conversion)
        #expect(flagged.soldMicros == 51)
    }

    @Test("Cases whose conversions all sell a smallest unit or more flag nothing", arguments: fixture.cases)
    func noFlagWithoutSubMinorSale(_ testCase: Case) throws {
        let plan = try Self.plan(testCase)
        let unit = microsPerMinorUnit(minorDigits: testCase.input.minorDigits)
        let subMinor = plan.legs.filter { $0.conversion && $0.soldMicros < unit }
        #expect(plan.legsBelowMinimumTransfer == subMinor)
        // A Dollars leg is never a swap, so its size is never flagged.
        #expect(plan.legsBelowMinimumTransfer.allSatisfy { $0.conversion })
    }

    @Test("A negative fee is refused")
    func negativeFeeRefused() {
        #expect(throws: CollectionFundingPlanError.negativeAmount(-1)) {
            try planWithdrawFunding(amountMicros: 0, minorDigits: 2, withdrawalFeeMicros: -1, dollars: Self.dollars, balances: [])
        }
    }

    // MARK: - Names -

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
        }
    }

    static func name(_ card: WithdrawFundingPlan.Card) -> String {
        switch card {
        case .dollarsOnly: "dollars_only"
        case .mixed: "mixed"
        }
    }

    static func leg(_ leg: WithdrawFundingPlan.Leg) -> Case.Leg {
        Case.Leg(
            source: leg.source,
            conversion: leg.conversion,
            soldMicros: leg.soldMicros,
            feeMicros: leg.feeMicros,
            deliveredMicros: leg.deliveredMicros,
            sellFeeBps: leg.sellFeeBps,
            balanceMicros: leg.balanceMicros,
            partial: leg.partial
        )
    }
}
