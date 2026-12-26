import Foundation
import Testing
@testable import FlipcashCore

/// `credit_lag_cases` of `test-vectors/withdraw_v2.json`, read through the hold engine: the Dollars a
/// credit leaves, whether a balance shows it, and whether a swipe that would sell is held.
@Suite struct WithdrawCreditLagFiguresTests {

    struct Sell: Decodable, Sendable {
        let soldUsdfQuarks: UInt64
        let expectedDeliveredUsdfQuarks: UInt64
    }

    struct Input: Decodable, Sendable {
        let dollarsBeforeUsdfQuarks: UInt64
        let sells: [Sell]
        let dollarsUsdfQuarks: UInt64
        let amountUsdfQuarks: UInt64
    }

    struct Expected: Decodable, Sendable {
        let expectedDollarsUsdfQuarks: UInt64
        let creditShown: Bool
        let dollarsMayLag: Bool
    }

    struct Case: Decodable, Sendable, CustomTestStringConvertible {
        let name: String
        let input: Input
        let expected: Expected
        var testDescription: String { name }
    }

    struct Fixture: Decodable, Sendable {
        let creditLagCases: [Case]
    }

    static let cases: [Case] = {
        let url = Bundle.module.url(forResource: "withdraw_v2", withExtension: "json", subdirectory: "Fixtures")!
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode(Fixture.self, from: Data(contentsOf: url)).creditLagCases
    }()

    @Test func fixtureLoads() {
        #expect(Self.cases.count == 7)
    }

    @Test(arguments: cases)
    func figures(_ c: Case) {
        // Every sale finalized a second ago, so each is counted and inside the window.
        let now: Int64 = 1_800_000_000_000
        let sales = c.input.sells.enumerated().map { index, sell in
            WithdrawCreditLagHold.Sale(
                id: "s\(index)",
                finalizedAtMs: now - 1_000,
                dollarsBefore: c.input.dollarsBeforeUsdfQuarks,
                expectedDelivered: sell.expectedDeliveredUsdfQuarks
            )
        }

        let evaluation = WithdrawCreditLagHold.evaluate(sales, nowMs: now, dollars: c.input.dollarsUsdfQuarks, swipeSells: true)

        #expect(evaluation.expectedDollars == c.expected.expectedDollarsUsdfQuarks)
        #expect((c.input.dollarsUsdfQuarks >= c.expected.expectedDollarsUsdfQuarks) == c.expected.creditShown)
        #expect((evaluation.outcome == .hold) == c.expected.dollarsMayLag)
    }
}
