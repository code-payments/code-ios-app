import Foundation
import Testing
@testable import FlipcashCore

/// `test-vectors/withdraw_v2.json` (orchestrator commit ef354fbf): the Withdraw v2 ceiling, the
/// funding order, the conversion fees, the amount checks, what a send can run and where a refreshed
/// estimate lands. The canonical copy lives in the orchestrator repo; this one is synced byte for
/// byte. Never edit it locally. `cases` are raw planner arithmetic; `executable_cases` are what a
/// send can run (``planWithdrawExecution``); `quote_landings` are ``WithdrawQuoteLanding``. The
/// `pricing_*` sections are ``WithdrawPricingTests``.
@Suite struct WithdrawV2FundingTests {

    struct Fixture: Decodable, Sendable {
        let algorithm: String
        let constants: Constants
        let cases: [Case]
        let executableCases: [ExecutableCase]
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
            let minAmountMicros: Int64?
            let status: String
            let card: String?
            let legs: [Leg]
            let grossMicros: Int64?
            let conversionFeeMicros: Int64?
            let sendMicros: Int64?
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

    struct ExecutableCase: Decodable, Sendable, CustomTestStringConvertible {
        struct Input: Decodable, Sendable {
            let amountMicros: Int64
            let currency: String
            let minorDigits: Int
            let withdrawalFeeMicros: Int64
            let balances: [Case.Balance]
            let refreshedDollarsMicros: Int64
        }

        struct Expected: Decodable, Sendable {
            let ceilingMicros: Int64
            let moneyState: String
            let minMicros: Int64
            let minAmountMicros: Int64?
            let status: String
            let card: String?
            let legs: [Case.Leg]
            let grossMicros: Int64?
            let conversionFeeMicros: Int64?
            let sendMicros: Int64?
            let receiveMicros: Int64?
            let excludedSources: [String]
            let failure: Failure?
        }

        struct Failure: Decodable, Sendable, Equatable {
            let reason: String
            let source: String
            let soldMicros: Int64?
            let minimumMicros: Int64?
            let neededMicros: Int64?
            let refreshedMicros: Int64?
        }

        let name: String
        let input: Input
        let expected: Expected

        var testDescription: String { name }

        var raw: Case.Input {
            Case.Input(
                amountMicros: input.amountMicros,
                currency: input.currency,
                minorDigits: input.minorDigits,
                withdrawalFeeMicros: input.withdrawalFeeMicros,
                balances: input.balances
            )
        }
    }

    struct QuoteLanding: Decodable, Sendable, CustomTestStringConvertible {
        let name: String
        let previousMicros: Int64
        let newMicros: Int64
        let differenceMicros: Int64
        let landing: String
        let requiresAccept: Bool
        let showsUpdatedPill: Bool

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

    static func execute(_ testCase: ExecutableCase) throws -> WithdrawFundingPlan {
        try planWithdrawExecution(
            amountMicros: testCase.input.amountMicros,
            minorDigits: testCase.input.minorDigits,
            withdrawalFeeMicros: testCase.input.withdrawalFeeMicros,
            dollars: dollars,
            balances: balances(testCase.raw),
            refreshedDollarsMicros: testCase.input.refreshedDollarsMicros
        )
    }

    @Test("The fixture loads every case and the app's fee constants")
    func fixtureLoads() {
        #expect(Self.fixture.algorithm == "withdraw-v2")
        #expect(Self.fixture.cases.count == 46)
        #expect(Self.fixture.executableCases.count == 32)
        #expect(Self.fixture.quoteLandings.count == 14)
        #expect(Self.fixture.constants.quoteDropBps == WithdrawQuoteLanding.dropThresholdBps)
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
        #expect(plan.minAmountMicros == expected.minAmountMicros)
        #expect(Self.name(plan.moneyState) == expected.moneyState)
        #expect(Self.name(plan.status) == expected.status)
        #expect(plan.card.map(Self.name) == expected.card)
        #expect(plan.grossMicros == expected.grossMicros)
        #expect(plan.conversionFeeMicros == expected.conversionFeeMicros)
        #expect(plan.sendMicros == expected.sendMicros)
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
        #expect(flagged.soldMicros == 50)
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

    // MARK: - Executable cases -

    @Test("The executable plan matches every case to the micro", arguments: fixture.executableCases)
    func executableMatches(_ testCase: ExecutableCase) throws {
        let plan = try Self.execute(testCase)
        let expected = testCase.expected

        #expect(plan.ceilingMicros == expected.ceilingMicros)
        #expect(plan.minimumMicros == expected.minMicros)
        #expect(plan.minAmountMicros == expected.minAmountMicros)
        #expect(Self.name(plan.moneyState) == expected.moneyState)
        #expect(Self.name(plan.status) == expected.status)
        #expect(plan.card.map(Self.name) == expected.card)
        #expect(plan.grossMicros == expected.grossMicros)
        #expect(plan.conversionFeeMicros == expected.conversionFeeMicros)
        #expect(plan.sendMicros == expected.sendMicros)
        #expect(plan.receiveMicros == expected.receiveMicros)
        #expect(plan.legs.map(Self.leg) == expected.legs)
        #expect(plan.excludedSources == expected.excludedSources)
        #expect(plan.failure.map(Self.failure) == expected.failure)
    }

    @Test("Every executable status the fixture names is covered")
    func executableStatusesCovered() {
        let statuses = Set(Self.fixture.executableCases.map(\.expected.status))
        #expect(statuses == ["ok", "over_ceiling", "below_minimum", "preflight_failed"])
        let reasons = Set(Self.fixture.executableCases.compactMap(\.expected.failure?.reason))
        #expect(reasons == ["leg_below_minimum", "dollars_insufficient"])
    }

    @Test("An executable plan that runs sells at least one smallest unit in every conversion", arguments: fixture.executableCases)
    func executableConversionsSellAMinorUnit(_ testCase: ExecutableCase) throws {
        let plan = try Self.execute(testCase)
        let unit = microsPerMinorUnit(minorDigits: testCase.input.minorDigits)
        if plan.status == .ok {
            #expect(plan.failure == nil)
            #expect(plan.legs.filter(\.conversion).allSatisfy { $0.soldMicros >= unit })
        } else {
            #expect(plan.legs.isEmpty)
        }
    }

    @Test("A failed preflight starts no conversion and never raises the sale")
    func failedPreflightHasNoLegs() throws {
        let testCase = try #require(Self.fixture.executableCases.first { $0.name == "exec-fifty-micro-partial" })
        let plan = try Self.execute(testCase)
        #expect(plan.status == .preflightFailed)
        #expect(plan.legs.isEmpty)
        #expect(plan.failure == .legBelowMinimum(source: "jeffy", soldMicros: 50, minimumMicros: 10_000))
        // The raw planner still plans the 50-micro sale; only preflight refuses it.
        #expect(try Self.plan(Case(name: testCase.name, input: testCase.raw, expected: Self.emptyExpected)).legsBelowMinimumTransfer.map(\.soldMicros) == [50])
    }

    @Test("Excluded balances are validated like every other balance")
    func excludedBalancesValidated() {
        #expect(throws: CollectionFundingPlanError.negativeBalance(id: "speck", micros: -1)) {
            try planWithdrawExecution(
                amountMicros: 0,
                minorDigits: 2,
                withdrawalFeeMicros: 0,
                dollars: Self.dollars,
                balances: [CollectionFundingBalance(id: "speck", fiatMicros: -1, sellFeeBps: 100)],
                refreshedDollarsMicros: 0
            )
        }
    }

    // MARK: - Quote landings -

    @Test("A refreshed estimate lands where the fixture says", arguments: fixture.quoteLandings)
    func quoteLands(_ landing: QuoteLanding) {
        let result = WithdrawQuoteLanding(previousMicros: landing.previousMicros, newMicros: landing.newMicros)
        #expect(landing.newMicros - landing.previousMicros == landing.differenceMicros)
        #expect(Self.name(result) == landing.landing)
        #expect(result.requiresAccept == landing.requiresAccept)
        #expect(result.showsUpdatedPill == landing.showsUpdatedPill)
    }

    // MARK: - Names -

    static let emptyExpected = Case.Expected(
        ceilingMicros: 0, moneyState: "", minMicros: 0, minAmountMicros: nil, status: "", card: nil, legs: [],
        grossMicros: nil, conversionFeeMicros: nil, sendMicros: nil, receiveMicros: nil
    )

    static func name(_ landing: WithdrawQuoteLanding) -> String {
        switch landing {
        case .updated: "3.5b"
        case .dropped: "3.5c"
        }
    }

    static func failure(_ failure: WithdrawFundingPlan.PreflightFailure) -> ExecutableCase.Failure {
        switch failure {
        case let .legBelowMinimum(source, soldMicros, minimumMicros):
            ExecutableCase.Failure(reason: "leg_below_minimum", source: source, soldMicros: soldMicros, minimumMicros: minimumMicros, neededMicros: nil, refreshedMicros: nil)
        case let .dollarsInsufficient(neededMicros, refreshedMicros):
            ExecutableCase.Failure(reason: "dollars_insufficient", source: dollars, soldMicros: nil, minimumMicros: nil, neededMicros: neededMicros, refreshedMicros: refreshedMicros)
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
