//
//  UsdcDepositSuggestionRateTests.swift
//  FlipcashCoreTests
//

import Foundation
import Testing
@testable import FlipcashCore

/// The app builds `Rate.fx` with `Decimal(Double)` from the rates proto, which carries up to 17
/// significant digits; the vectors use short decimal strings. These pin that the suggestion still
/// accepts the app's rates.
@Suite("USDC deposit suggestion with app-built rates")
struct UsdcDepositSuggestionRateTests {

    private static let dollars = "dollars"

    private static func suggest(currency: CurrencyCode, rate: Decimal) throws(UsdcDepositSuggestionError) -> UsdcDepositSuggestion? {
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

    @Test("A rate built from a Double is accepted", arguments: [1.3712, 0.7301234567891234, 157.123456789, 1.0 / 3.0])
    func doubleRate(_ fx: Double) throws {
        let suggestion = try #require(try Self.suggest(currency: .cad, rate: Decimal(fx)))
        // 10 CAD at the rate, plus 0.1%, ceiled to the cent: at most a cent over the Double estimate.
        let estimate = 10 / fx * 1.001
        let dollars = Double(suggestion.usdcMicros) / 1_000_000
        #expect(dollars >= estimate - 1e-9)
        #expect(dollars - estimate <= 0.01 + 1e-9)
    }

    @Test("USD built from a Double is exactly one")
    func usdRate() throws {
        let suggestion = try #require(try Self.suggest(currency: .usd, rate: Decimal(1.0)))
        #expect(suggestion.usdcMicros == 10_000_000)
        #expect(suggestion.isExact)
    }

    @Test("A rate that isn't positive is rejected", arguments: [Decimal(0), Decimal(-1)])
    func invalidRate(_ rate: Decimal) {
        #expect(throws: UsdcDepositSuggestionError.invalidRate(rate)) {
            try Self.suggest(currency: .cad, rate: rate)
        }
    }
}
