//
//  UsdcDepositSuggestionRateTests.swift
//  FlipcashCoreTests
//

import Foundation
import Testing
@testable import FlipcashCore

/// The rates proto carries a double with up to 17 significant digits; the vectors use short decimal
/// strings. These pin that the quote accepts any wire double and never reads it through `Decimal`.
@Suite("USDC deposit quote with wire doubles")
struct UsdcDepositSuggestionRateTests {

    private static let dollars = "dollars"

    private static func quote(currency: CurrencyCode, rate: Double) throws(UsdcDepositSuggestionError) -> UsdcDepositQuote {
        try suggestUsdcDeposit(
            amountMicros: 10_000_000,
            currency: currency,
            usdRate: rate,
            selected: nil,
            lastPaid: nil,
            dollars: dollars,
            balances: []
        )
    }

    @Test("A wire double is accepted", arguments: [1.3712, 0.7301234567891234, 157.123456789, 1.0 / 3.0])
    func doubleRate(_ fx: Double) throws {
        guard case .suggested(let suggestion) = try Self.quote(currency: .cad, rate: fx) else {
            Issue.record("Expected a suggestion for \(fx)")
            return
        }
        // 10 CAD at the rate, plus 0.1%, ceiled to the cent: at most a cent over the Double estimate.
        let estimate = 10 / fx * 1.001
        let dollars = Double(suggestion.usdcMicros) / 1_000_000
        #expect(dollars >= estimate - 1e-9)
        #expect(dollars - estimate <= 0.01 + 1e-9)
    }

    @Test("USD at a rate of exactly one is exact")
    func usdRate() throws {
        guard case .suggested(let suggestion) = try Self.quote(currency: .usd, rate: 1) else {
            Issue.record("Expected a suggestion")
            return
        }
        #expect(suggestion.usdcMicros == 10_000_000)
        #expect(suggestion.isExact)
    }

    @Test("A rate that isn't finite and positive gives no suggestion", arguments: [0.0, -1.0, Double.nan, Double.infinity])
    func invalidRate(_ rate: Double) throws {
        #expect(try Self.quote(currency: .cad, rate: rate) == .unavailable(.rate))
    }

    /// The largest remainder the restatement can meet: a 17-digit rate over 10^38 and the largest
    /// deposit. Doubling it stays far inside 128 bits, and the rounding gives a figure rather than
    /// trapping.
    @Test("The restatement's rounding handles the largest remainder")
    func restatementAtTheEdge() {
        let rate = 1.2345678901234567e-22
        #expect(UsdcDepositSuggestion.landedMicros(usdcMicros: .max, usdRate: rate) == 0)
        #expect(UsdcDepositSuggestion.depositedMinor(usdcMicros: .max, usdRate: 1e-30, currency: .jpy) == 0)
    }
}
