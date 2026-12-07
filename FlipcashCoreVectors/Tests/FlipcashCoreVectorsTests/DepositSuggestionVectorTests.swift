import Foundation
import Testing
@testable import FlipcashCore

/// `test-vectors/deposit_suggestion.json`: how much USDC a payer who can't cover a collection is
/// asked to deposit, and the strings the sheet and the Deposit USDC card draw for it. The canonical
/// copy lives in the orchestrator repo; this one is synced. Never edit it locally.
///
/// Every case starts from `usd_rate_bits`, the double the server sends, and from the balances' USD
/// values, so the rate and balance conversions are part of what each case checks.
@Suite struct DepositSuggestionVectorTests {

    struct Fixture: Decodable, Sendable {
        let constants: Constants
        let rateConversions: [RateConversion]
        let cases: [Case]
    }

    struct Constants: Decodable, Sendable {
        let fxBufferBps: Int64
        let priceBufferBps: Int64
        let usdcMinorDigits: Int
    }

    struct RateConversion: Decodable, Sendable, CustomTestStringConvertible {
        let bits: String
        let decimal: String
        let num: String
        let den: String

        var testDescription: String { decimal }
    }

    struct Case: Decodable, Sendable, CustomTestStringConvertible {
        struct Input: Decodable, Sendable {
            let amountMicros: Int64
            let currency: String
            let minorDigits: Int
            let usdRateBits: String
            let usdRate: String?
            let selected: String?
            let lastPaid: String?
            let balances: [Balance]
        }

        struct Balance: Decodable, Sendable {
            let id: String
            let name: String
            let kind: String
            let fiatMicros: Int64?
            let usdMicros: Int64?
            let sellFeeBps: Int64
        }

        struct Expected: Decodable, Sendable {
            let available: Bool
            let unavailableReason: String?
            let needed: Bool?
            let balancesFiatMicros: [String: Int64]?
            let plan: Plan?
            let haveMinor: Int64?
            let addMinor: Int64?
            let conversionFeesMinor: Int64?
            let priceBufferMicros: Int64?
            let usdcMicros: Int64?
            let fxBufferApplied: Bool?
            let hasCommunityLegs: Bool?
            let floatWouldDiffer: Bool?
            let landedMicros: Int64?
            let depositedMinor: Int64?
            let afterDeposit: AfterDeposit?
        }

        struct Plan: Decodable, Sendable {
            let selected: String
            let payableWithoutTopUp: Bool
            let shortfallMicros: Int64
            let topUpMicros: Int64
            let totalFeeMicros: Int64
            let legs: [Leg]
        }

        struct Leg: Decodable, Sendable {
            let source: String
            let conversion: Bool
            let soldMicros: Int64
            let feeMicros: Int64
            let deliveredMicros: Int64
            let fromBalanceMicros: Int64?
            let fromTopUpMicros: Int64?
        }

        struct AfterDeposit: Decodable, Sendable {
            let totalFeeMicros: Int64
            let conversion: Bool
        }

        struct Display: Decodable, Sendable {
            let sheetBalanceLine: String?
            let cardLabel: String
            let cardAmount: String
            let includes: String?
            let deposited: String?
            let swipeFee: String?
        }

        let name: String
        let input: Input
        let expected: Expected
        let display: Display?

        var testDescription: String { name }
    }

    static let fixture: Fixture = {
        let url = Bundle.module.url(forResource: "deposit_suggestion", withExtension: "json", subdirectory: "Fixtures")!
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode(Fixture.self, from: Data(contentsOf: url))
    }()

    /// The id the fixture gives Dollars.
    static let dollars = "dollars"

    // MARK: - Fixture -

    /// Pins the case count and the rule's constants, so a fixture that lost rows or changed a
    /// buffer can't pass the parameterized tests below vacuously.
    @Test("Fixture holds every case and matches the app's constants")
    func fixtureCounts() {
        #expect(Self.fixture.cases.count == 28)
        #expect(Self.fixture.rateConversions.count == 12)
        #expect(Set(Self.fixture.cases.map(\.name)).count == Self.fixture.cases.count)
        #expect(Self.fixture.constants.fxBufferBps == UsdcDepositSuggestion.fxBufferBps)
        #expect(Self.fixture.constants.priceBufferBps == UsdcDepositSuggestion.priceBufferBps)
        #expect(Self.fixture.constants.usdcMinorDigits == CurrencyCode.usd.maximumFractionDigits)
        // The two cases a Double implementation fails stay in the fixture.
        let floatCases = Set(Self.fixture.cases.filter { $0.expected.floatWouldDiffer == true }.map(\.name))
        #expect(floatCases.isSuperset(of: ["fx-exact-cent", "usd-price-buffer-exact-cent"]))
    }

    // MARK: - Rate -

    @Test("A wire double reads as its shortest decimal's reduced fraction", arguments: fixture.rateConversions)
    func rateConversion(_ row: RateConversion) throws {
        let rate = try #require(UsdRate(exchangeRate: Self.double(bits: row.bits)))
        #expect(String(rate.numerator) == row.num)
        #expect(String(rate.denominator) == row.den)
    }

    @Test("The rate rows keep their two exponent forms and the shortest-decimal case")
    func rateRowsCoverExponents() {
        let decimals = Set(Self.fixture.rateConversions.map(\.decimal))
        #expect(decimals.isSuperset(of: ["100000000000000000000000", "200000000000000000000000", "0.7301234567891234", "0.00000000000001"]))
    }

    // MARK: - Suggestion -

    @Test("Suggestion matches every case to the micro", arguments: fixture.cases)
    func suggestion(_ vector: Case) throws {
        let expected = vector.expected
        let quote = try Self.quote(vector)

        #expect(Self.available(quote) == expected.available)
        #expect(Self.reason(quote) == expected.unavailableReason)
        guard expected.available else { return }

        let held = Dictionary(uniqueKeysWithValues: Self.fiatBalances(vector).map { ($0.id, $0.fiatMicros) })
        #expect(held == expected.balancesFiatMicros)

        let plan = try Self.plan(vector, balances: Self.fiatBalances(vector))
        try Self.expect(plan, equals: #require(expected.plan))

        guard expected.needed == true else {
            #expect(quote == .covered)
            return
        }
        guard case .suggested(let shown) = quote else {
            Issue.record("expected a suggestion, got \(quote)")
            return
        }
        #expect(shown.haveMinor == expected.haveMinor)
        #expect(shown.addMinor == expected.addMinor)
        #expect(shown.conversionFeesMinor == expected.conversionFeesMinor)
        #expect(shown.priceBufferMicros == expected.priceBufferMicros)
        #expect(shown.usdcMicros == expected.usdcMicros)
        #expect(shown.fxBufferApplied == expected.fxBufferApplied)
        #expect(shown.sellsCommunityCurrency == expected.hasCommunityLegs)

        let rate = Self.rate(vector)
        let currency = Self.currency(vector)
        #expect(UsdcDepositSuggestion.landedMicros(usdcMicros: shown.usdcMicros, usdRate: rate) == expected.landedMicros)
        #expect(UsdcDepositSuggestion.depositedMinor(usdcMicros: shown.usdcMicros, usdRate: rate, currency: currency) == expected.depositedMinor)
    }

    @Test("After the deposit lands the planner pays without a top-up", arguments: fixture.cases.filter { $0.expected.needed == true })
    func afterDeposit(_ vector: Case) throws {
        guard let after = vector.expected.afterDeposit else {
            // The restatement overflowed: no bill and no replanning.
            #expect(vector.expected.landedMicros == nil)
            #expect(vector.expected.depositedMinor == nil)
            return
        }
        let plan = try Self.planAfterDeposit(vector)

        #expect(plan.payableWithoutTopUp)
        #expect(plan.totalFeeMicros == after.totalFeeMicros)
        #expect(plan.legs.contains(where: \.conversion) == after.conversion)
    }

    // MARK: - Display -

    @Test("Display matches every case's strings", arguments: fixture.cases.filter { $0.expected.needed == true })
    func display(_ vector: Case) throws {
        guard case .suggested(let shown) = try Self.quote(vector) else {
            Issue.record("expected a suggestion")
            return
        }
        let expected = try #require(vector.display)
        let currency = Self.currency(vector)

        #expect(shown.cardLabel == expected.cardLabel)
        #expect(shown.cardAmount == expected.cardAmount)
        // Request-currency strings are written for USD only; other currencies use the app's formatter.
        guard currency == .usd else { return }
        #expect(shown.balanceLine(currency: currency) == expected.sheetBalanceLine)
        #expect(shown.includesLine(currency: currency) == expected.includes)
        guard let deposited = vector.expected.depositedMinor else {
            #expect(expected.deposited == nil)
            return
        }
        #expect(CollectionFundingDisplay.amountText(micros: deposited * 10_000, currency: currency) == expected.deposited)

        let plan = try Self.planAfterDeposit(vector)
        let swipeFee = CollectionFundingDisplay.modalFee(
            feeMicros: plan.totalFeeMicros,
            conversion: plan.legs.contains(where: \.conversion),
            currency: currency
        )
        #expect(swipeFee == expected.swipeFee)
    }

    // MARK: - Helpers -

    private static func quote(_ vector: Case) throws -> UsdcDepositQuote {
        #expect(currency(vector).maximumFractionDigits == vector.input.minorDigits)
        return try suggestUsdcDeposit(
            amountMicros: vector.input.amountMicros,
            currency: currency(vector),
            usdRate: rate(vector),
            selected: vector.input.selected,
            lastPaid: vector.input.lastPaid,
            dollars: dollars,
            balances: fiatBalances(vector)
        )
    }

    private static func available(_ quote: UsdcDepositQuote) -> Bool {
        if case .unavailable = quote { return false }
        return true
    }

    private static func reason(_ quote: UsdcDepositQuote) -> String? {
        if case .unavailable(let reason) = quote { return reason.rawValue }
        return nil
    }

    /// The plan once the suggested USDC has landed in Dollars, restated in the request currency.
    private static func planAfterDeposit(_ vector: Case) throws -> CollectionFundingPlan {
        let usdc = try #require(vector.expected.usdcMicros)
        let landed = try #require(UsdcDepositSuggestion.landedMicros(usdcMicros: usdc, usdRate: rate(vector)))
        var held = fiatBalances(vector)
        if let index = held.firstIndex(where: { $0.id == dollars }) {
            held[index] = CollectionFundingBalance(id: dollars, fiatMicros: held[index].fiatMicros + landed, sellFeeBps: held[index].sellFeeBps)
        } else {
            held.append(CollectionFundingBalance(id: dollars, fiatMicros: landed, sellFeeBps: 0))
        }
        return try plan(vector, balances: held)
    }

    private static func plan(_ vector: Case, balances: [CollectionFundingBalance]) throws -> CollectionFundingPlan {
        try planCollectionFunding(
            amountMicros: vector.input.amountMicros,
            minorDigits: vector.input.minorDigits,
            minimumTopUpMicros: 0,
            selected: vector.input.selected,
            lastPaid: vector.input.lastPaid,
            dollars: dollars,
            balances: balances
        )
    }

    private static func expect(_ plan: CollectionFundingPlan, equals expected: Case.Plan) {
        #expect(plan.payingCurrency == expected.selected)
        #expect(plan.payableWithoutTopUp == expected.payableWithoutTopUp)
        #expect(plan.shortfallMicros == expected.shortfallMicros)
        #expect(plan.topUpMicros == expected.topUpMicros)
        #expect(plan.totalFeeMicros == expected.totalFeeMicros)
        #expect(plan.legs.map(withoutDrain) == expected.legs.map(leg))
    }

    /// `leg` with its drain flag cleared. The shared fixture has no field for it: Android decides a
    /// drain in the funder, from the balance, and iOS's planner says it, so the vectors compare
    /// everything else.
    private static func withoutDrain(_ leg: CollectionFundingPlan.Leg) -> CollectionFundingPlan.Leg {
        CollectionFundingPlan.Leg(
            source: leg.source,
            conversion: leg.conversion,
            soldMicros: leg.soldMicros,
            feeMicros: leg.feeMicros,
            deliveredMicros: leg.deliveredMicros,
            drainsBalance: false,
            dollarsSplit: leg.dollarsSplit
        )
    }

    private static func leg(_ leg: Case.Leg) -> CollectionFundingPlan.Leg {
        let split = leg.fromBalanceMicros.flatMap { fromBalance in
            leg.fromTopUpMicros.map { CollectionFundingPlan.DollarsSplit(fromBalanceMicros: fromBalance, fromTopUpMicros: $0) }
        }
        return CollectionFundingPlan.Leg(
            source: leg.source,
            conversion: leg.conversion,
            soldMicros: leg.soldMicros,
            feeMicros: leg.feeMicros,
            deliveredMicros: leg.deliveredMicros,
            drainsBalance: false,
            dollarsSplit: split
        )
    }

    /// The balances in request-currency micros: the fixture's `fiat_micros`, else its `usd_micros`
    /// floored at the wire rate.
    private static func fiatBalances(_ vector: Case) -> [CollectionFundingBalance] {
        vector.input.balances.compactMap { balance in
            if let fiat = balance.fiatMicros {
                return CollectionFundingBalance(id: balance.id, fiatMicros: fiat, sellFeeBps: balance.sellFeeBps)
            }
            guard let usd = balance.usdMicros,
                  let rate = UsdRate(exchangeRate: double(bits: vector.input.usdRateBits)),
                  let fiat = rate.fiatMicros(floorOfUsdMicros: usd)
            else {
                Issue.record("balance \(balance.id) has no usable value")
                return nil
            }
            return CollectionFundingBalance(id: balance.id, fiatMicros: fiat, sellFeeBps: balance.sellFeeBps)
        }
    }

    private static func currency(_ vector: Case) -> CurrencyCode {
        CurrencyCode(rawValue: vector.input.currency.lowercased())!
    }

    /// The wire double, rebuilt from the fixture's IEEE-754 bits, never from `usd_rate`.
    private static func rate(_ vector: Case) -> Double {
        double(bits: vector.input.usdRateBits)
    }

    private static func double(bits: String) -> Double {
        Double(bitPattern: UInt64(bits, radix: 16)!)
    }
}
