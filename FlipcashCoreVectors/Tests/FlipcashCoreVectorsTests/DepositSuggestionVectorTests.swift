import Foundation
import Testing
@testable import FlipcashCore

/// `test-vectors/deposit_suggestion.json`: how much USDC a payer who can't cover a collection is
/// asked to deposit, and the strings the sheet and the Deposit USDC card draw for it. The canonical
/// copy lives in the orchestrator repo; this one is synced. Never edit it locally.
@Suite struct DepositSuggestionVectorTests {

    struct Fixture: Decodable, Sendable {
        let constants: Constants
        let cases: [Case]
    }

    struct Constants: Decodable, Sendable {
        let fxBufferBps: Int64
        let priceBufferBps: Int64
        let usdcMinorDigits: Int
    }

    struct Case: Decodable, Sendable, CustomTestStringConvertible {
        struct Input: Decodable, Sendable {
            let amountMicros: Int64
            let currency: String
            let minorDigits: Int
            let usdRate: String
            let selected: String?
            let lastPaid: String?
            let balances: [Balance]
        }

        struct Balance: Decodable, Sendable {
            let id: String
            let name: String
            let kind: String
            let fiatMicros: Int64
            let sellFeeBps: Int64
        }

        struct Expected: Decodable, Sendable {
            let needed: Bool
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
        #expect(Self.fixture.cases.count == 16)
        #expect(Set(Self.fixture.cases.map(\.name)).count == Self.fixture.cases.count)
        #expect(Self.fixture.constants.fxBufferBps == UsdcDepositSuggestion.fxBufferBps)
        #expect(Self.fixture.constants.priceBufferBps == UsdcDepositSuggestion.priceBufferBps)
        #expect(Self.fixture.constants.usdcMinorDigits == CurrencyCode.usd.maximumFractionDigits)
        // The two cases a Double implementation fails stay in the fixture.
        let floatCases = Set(Self.fixture.cases.filter { $0.expected.floatWouldDiffer == true }.map(\.name))
        #expect(floatCases.isSuperset(of: ["fx-exact-cent", "usd-price-buffer-exact-cent"]))
    }

    // MARK: - Suggestion -

    @Test("Suggestion matches every case to the micro", arguments: fixture.cases)
    func suggestion(_ vector: Case) throws {
        let suggestion = try Self.suggest(vector)
        let expected = vector.expected

        guard expected.needed else {
            #expect(suggestion == nil)
            return
        }
        let shown = try #require(suggestion)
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

    @Test("After the deposit lands the planner pays without a top-up", arguments: fixture.cases.filter(\.expected.needed))
    func afterDeposit(_ vector: Case) throws {
        let plan = try Self.planAfterDeposit(vector)
        let after = try #require(vector.expected.afterDeposit)

        #expect(plan.payableWithoutTopUp)
        #expect(plan.totalFeeMicros == after.totalFeeMicros)
        #expect(plan.legs.contains(where: \.conversion) == after.conversion)
    }

    // MARK: - Display -

    @Test("Display matches every case's strings", arguments: fixture.cases.filter(\.expected.needed))
    func display(_ vector: Case) throws {
        let shown = try #require(try Self.suggest(vector))
        let expected = try #require(vector.display)
        let currency = Self.currency(vector)

        #expect(shown.cardLabel == expected.cardLabel)
        #expect(shown.cardAmount == expected.cardAmount)
        // Request-currency strings are written for USD only; other currencies use the app's formatter.
        guard currency == .usd else { return }
        #expect(shown.balanceLine(currency: currency) == expected.sheetBalanceLine)
        #expect(shown.includesLine(currency: currency) == expected.includes)
        let deposited = try #require(vector.expected.depositedMinor)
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

    private static func suggest(_ vector: Case) throws -> UsdcDepositSuggestion? {
        #expect(currency(vector).maximumFractionDigits == vector.input.minorDigits)
        return try suggestUsdcDeposit(
            amountMicros: vector.input.amountMicros,
            currency: currency(vector),
            usdRate: rate(vector),
            selected: vector.input.selected,
            lastPaid: vector.input.lastPaid,
            dollars: dollars,
            balances: balances(vector.input.balances)
        )
    }

    /// The plan once the suggested USDC has landed in Dollars, restated in the request currency.
    private static func planAfterDeposit(_ vector: Case) throws -> CollectionFundingPlan {
        let usdc = try #require(vector.expected.usdcMicros)
        let landed = try #require(UsdcDepositSuggestion.landedMicros(usdcMicros: usdc, usdRate: rate(vector)))
        var held = balances(vector.input.balances)
        if let index = held.firstIndex(where: { $0.id == dollars }) {
            held[index] = CollectionFundingBalance(id: dollars, fiatMicros: held[index].fiatMicros + landed, sellFeeBps: held[index].sellFeeBps)
        } else {
            held.append(CollectionFundingBalance(id: dollars, fiatMicros: landed, sellFeeBps: 0))
        }
        return try planCollectionFunding(
            amountMicros: vector.input.amountMicros,
            minorDigits: vector.input.minorDigits,
            minimumTopUpMicros: 0,
            selected: vector.input.selected,
            lastPaid: vector.input.lastPaid,
            dollars: dollars,
            balances: held
        )
    }

    private static func balances(_ balances: [Case.Balance]) -> [CollectionFundingBalance] {
        balances.map { CollectionFundingBalance(id: $0.id, fiatMicros: $0.fiatMicros, sellFeeBps: $0.sellFeeBps) }
    }

    private static func currency(_ vector: Case) -> CurrencyCode {
        CurrencyCode(rawValue: vector.input.currency.lowercased())!
    }

    /// The fixture's exact decimal string; a machine-written value, so `Decimal(string:)` is exact.
    private static func rate(_ vector: Case) -> Decimal {
        Decimal(string: vector.input.usdRate)!
    }
}
