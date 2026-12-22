//
//  CollectionFundingLineTests.swift
//  FlipcashCoreTests
//

import Testing
@testable import FlipcashCore

/// The funding line's paths `collection_funding.json` doesn't reach. The vectors pin the rest.
@Suite("Collection funding line")
struct CollectionFundingLineTests {

    private static let dollars = "dollars"
    private static let names = ["jeffy": "Jeffy", "other": "Other"]

    private static func leg(
        _ source: String,
        sold: Int64,
        fee: Int64 = 0,
        drains: Bool = false,
        split: CollectionFundingPlan.DollarsSplit? = nil
    ) -> CollectionFundingPlan.Leg {
        .init(
            source: source,
            conversion: source != dollars,
            soldMicros: sold,
            feeMicros: fee,
            deliveredMicros: sold - fee,
            drainsBalance: drains,
            dollarsSplit: split
        )
    }

    private static func line(
        amount: Int64,
        paying: String = dollars,
        shortfall: Int64 = 0,
        topUp: Int64 = 0,
        minimum: Int64 = 5_000_000,
        held: [String: Int64] = [:],
        currency: CurrencyCode = .usd,
        legs: [CollectionFundingPlan.Leg]
    ) -> CollectionFundingLine {
        let plan = CollectionFundingPlan(
            amountMicros: amount,
            payingCurrency: paying,
            shortfallMicros: shortfall,
            topUpMicros: topUp,
            legs: legs
        )
        // Unless a test says otherwise, each balance held exactly what its leg sold.
        let balances = legs.map { leg in
            CollectionFundingBalance(id: leg.source, fiatMicros: held[leg.source] ?? leg.dollarsSplit?.fromBalanceMicros ?? leg.soldMicros, sellFeeBps: 0)
        }
        return CollectionFundingLine(plan: plan, balances: balances, minimumTopUpMicros: minimum, currency: currency, dollars: dollars, names: names)
    }

    // MARK: - Funding line -

    @Test("A balance other than Dollars is used up when what stays of it displays as $0.00")
    func usedUpAtDisplayedCents() {
        func line(heldJeffy: Int64) -> CollectionFundingLine {
            Self.line(
                amount: 11_000_000,
                shortfall: 2_040_000,
                topUp: 5_000_000,
                held: [Self.dollars: 6_000_000, "jeffy": heldJeffy],
                legs: [
                    Self.leg(Self.dollars, sold: 8_040_000),
                    Self.leg("jeffy", sold: 2_990_000, fee: 29_900),
                ]
            )
        }

        // $0.004999 stays: rounds to $0.00.
        let under = line(heldJeffy: 2_994_999)
        #expect(under.lines == ["Uses all your Jeffy (~$0.03 fee)", "Apple Pay adds $5.00, the minimum"])
        #expect(under.slot == .payButton)
        #expect(under.shortBy == "You’re $2.04 short")
        #expect(under.accessibilityLabel == "Uses all your Jeffy, fee of about 3 cents. Apple Pay adds 5 dollars, the minimum.")
        #expect(under.shortSpoken == "You’re 2 dollars 4 cents short.")

        // $0.005 stays: rounds half-up to $0.01.
        #expect(line(heldJeffy: 2_995_000).lines.first == "Uses $2.99 of your Jeffy (~$0.03 fee)")
    }

    @Test("Without a top-up a drained balance reads by amount")
    func drainedWithoutTopUp() {
        let line = Self.line(
            amount: 5_000_000,
            legs: [
                Self.leg(Self.dollars, sold: 2_039_900),
                Self.leg("jeffy", sold: 2_990_000, fee: 29_900, drains: true),
            ]
        )

        #expect(line.lines == ["Uses $2.99 of your Jeffy (~$0.03 fee)"])
        #expect(line.slot == .swipeToPay)
        #expect(line.shortBy == nil)
        #expect(line.accessibilityLabel == "Uses 2 dollars 99 cents of your Jeffy, fee of about 3 cents.")
        #expect(line.shortSpoken == nil)
    }

    @Test("Several balances at no fee read \"no fees\"")
    func severalBalancesNoFees() {
        let line = Self.line(
            amount: 6_000_000,
            paying: "jeffy",
            legs: [
                Self.leg("jeffy", sold: 2_000_000),
                Self.leg(Self.dollars, sold: 2_000_000),
                Self.leg("other", sold: 2_000_000),
            ]
        )

        #expect(line.lines == ["Uses 2 other balances (no fees)"])
        #expect(line.accessibilityLabel == "Uses 2 other balances, no fees.")
    }

    @Test("Several balances sum their fees before rounding")
    func severalBalancesSummedFees() {
        let line = Self.line(
            amount: 6_000_000,
            legs: [
                Self.leg(Self.dollars, sold: 0),
                Self.leg("jeffy", sold: 3_000_000, fee: 34_900),
                Self.leg("other", sold: 3_000_000, fee: 34_900),
            ]
        )

        // 0.0349 + 0.0349 = 0.0698, which rounds to 0.07; each alone would round to 0.03.
        #expect(line.lines == ["Uses 2 other balances (~$0.07 in fees)"])
    }

    @Test("A Dollars balance reads \"Uses all your Dollars\" only when every held micro goes; an empty one is left out")
    func dollarsSplit() {
        let used = Self.line(
            amount: 21_000_000,
            paying: "jeffy",
            shortfall: 12_040_000,
            topUp: 12_040_000,
            legs: [
                Self.leg("jeffy", sold: 3_000_000, fee: 30_000, drains: true),
                Self.leg(Self.dollars, sold: 14_050_000, drains: true, split: .init(fromBalanceMicros: 2_010_000, fromTopUpMicros: 12_040_000)),
            ]
        )
        #expect(used.lines == ["Uses all your Dollars (no fee)", "Apple Pay adds $12.04"])

        let dust = Self.line(
            amount: 21_000_000,
            paying: "jeffy",
            shortfall: 12_040_000,
            topUp: 12_040_000,
            held: ["jeffy": 3_000_000, Self.dollars: 2_010_001],
            legs: [
                Self.leg("jeffy", sold: 3_000_000, fee: 30_000, drains: true),
                Self.leg(Self.dollars, sold: 14_050_000, drains: true, split: .init(fromBalanceMicros: 2_010_000, fromTopUpMicros: 12_040_000)),
            ]
        )
        #expect(dust.lines.first == "Uses $2.01 of your Dollars (no fee)")

        let empty = Self.line(
            amount: 10_000_000,
            paying: "jeffy",
            shortfall: 7_000_000,
            topUp: 7_000_000,
            legs: [
                Self.leg("jeffy", sold: 3_000_000, drains: true),
                Self.leg(Self.dollars, sold: 7_000_000, drains: true, split: .init(fromBalanceMicros: 0, fromTopUpMicros: 7_000_000)),
            ]
        )
        #expect(empty.lines == ["Apple Pay adds $7.00"])
        #expect(empty.shortBy == "You’re $7.00 short")
    }

    // MARK: - Rail line and short note -

    @Test("Nothing held: the rail line shows only when it adds more than the payment, and no short note")
    func nothingHeld() {
        let exact = Self.line(
            amount: 10_000_000,
            shortfall: 10_000_000,
            topUp: 10_000_000,
            legs: [Self.leg(Self.dollars, sold: 10_000_000, drains: true, split: .init(fromBalanceMicros: 0, fromTopUpMicros: 10_000_000))]
        )
        #expect(exact.lines.isEmpty)
        #expect(exact.accessibilityLabel.isEmpty)
        #expect(exact.shortBy == nil)
        #expect(exact.slot == .payButton)

        let minimum = Self.line(
            amount: 2_000_000,
            shortfall: 2_000_000,
            topUp: 5_000_000,
            legs: [Self.leg(Self.dollars, sold: 2_000_000, drains: false, split: .init(fromBalanceMicros: 0, fromTopUpMicros: 2_000_000))]
        )
        #expect(minimum.lines == ["Apple Pay adds $5.00, the minimum"])
        #expect(minimum.shortBy == nil)
    }

    @Test("Something held and the shortfall is the minimum: the rail line still names it")
    func shortfallIsMinimum() {
        let line = Self.line(
            amount: 10_000_000,
            paying: "jeffy",
            shortfall: 5_000_000,
            topUp: 5_000_000,
            legs: [
                Self.leg("jeffy", sold: 5_000_000, drains: true),
                Self.leg(Self.dollars, sold: 5_000_000, drains: true, split: .init(fromBalanceMicros: 0, fromTopUpMicros: 5_000_000)),
            ]
        )

        #expect(line.lines == ["Apple Pay adds $5.00, the minimum"])
        #expect(line.shortBy == "You’re $5.00 short")
    }

    @Test("The short note rounds the shortfall up to the cent")
    func shortNoteRoundsUp() {
        let line = Self.line(
            amount: 10_000_000,
            shortfall: 2_030_001,
            topUp: 6_000_000,
            legs: [Self.leg(Self.dollars, sold: 10_000_000, drains: true, split: .init(fromBalanceMicros: 7_969_999, fromTopUpMicros: 2_030_001))]
        )

        #expect(line.shortBy == "You’re $2.04 short")
        #expect(line.shortSpoken == "You’re 2 dollars 4 cents short.")
        #expect(line.lines == ["Apple Pay adds $6.00"])
    }

    // MARK: - Spoken -

    @Test("US cents are spelled out, dropping a zero part")
    func spokenMoney() {
        #expect(CollectionFundingLine.spokenMoney(cents: 0) == "0 cents")
        #expect(CollectionFundingLine.spokenMoney(cents: 1) == "1 cent")
        #expect(CollectionFundingLine.spokenMoney(cents: 100) == "1 dollar")
        #expect(CollectionFundingLine.spokenMoney(cents: 101) == "1 dollar 1 cent")
        #expect(CollectionFundingLine.spokenMoney(cents: 125_000) == "1,250 dollars")
    }

    @Test("Another currency says the line as shown, with \"~\" as \"about\" and \"<\" as \"less than\"")
    func spokenFallsBackOutsideUSD() {
        let line = Self.line(
            amount: 11_000_000,
            shortfall: 2_040_000,
            topUp: 5_000_000,
            held: [Self.dollars: 6_000_000, "jeffy": 2_990_000],
            currency: .eur,
            legs: [
                Self.leg(Self.dollars, sold: 8_040_000),
                Self.leg("jeffy", sold: 2_990_000, fee: 29_900),
            ]
        )

        #expect(line.lines == ["Uses all your Jeffy (~€0.03 fee)", "Apple Pay adds €5.00, the minimum"])
        #expect(line.accessibilityLabel == "Uses all your Jeffy, about €0.03 fee. Apple Pay adds €5.00, the minimum.")
        #expect(line.shortSpoken == "You’re €2.04 short.")

        let tiny = Self.line(amount: 5_000_000, currency: .eur, legs: [Self.leg("jeffy", sold: 5_000_000, fee: 4_000)])
        #expect(tiny.accessibilityLabel == "Uses €5.00 of your Jeffy, less than €0.01 fee.")
    }

    // MARK: - Currency menu -

    @Test("A menu row's cost reads the top-up, the fee, or no fee")
    func menuCost() {
        func cost(topUp: Int64 = 0, legs: [CollectionFundingPlan.Leg]) -> String {
            let plan = CollectionFundingPlan(amountMicros: 10_000_000, payingCurrency: "jeffy", shortfallMicros: topUp, topUpMicros: topUp, legs: legs)
            return CollectionFundingLine.menuCost(plan: plan, currency: .usd)
        }

        #expect(cost(topUp: 7_900_000, legs: [Self.leg("jeffy", sold: 2_100_000, drains: true)]) == "Apple Pay adds $7.90")
        #expect(cost(legs: [Self.leg("jeffy", sold: 10_000_000, fee: 505_000)]) == "~$0.51 fee")
        #expect(cost(legs: [Self.leg("jeffy", sold: 10_000_000, fee: 40_000)]) == "$0.04 fee")
        #expect(cost(legs: [Self.leg("jeffy", sold: 10_000_000, fee: 4_000)]) == "<$0.01 fee")
        #expect(cost(legs: [Self.leg(Self.dollars, sold: 10_000_000)]) == "no fee")
    }

    @Test("Menu costs plan each currency as the selected one")
    func menuCosts() throws {
        let balances = [
            CollectionFundingBalance(id: "jeffy", fiatMicros: 2_000_000, sellFeeBps: 100),
            CollectionFundingBalance(id: "other", fiatMicros: 10_000_000, sellFeeBps: 100),
        ]
        let costs = try CollectionFundingLine.menuCosts(
            for: ["jeffy", "other"],
            amountMicros: 5_000_000,
            minimumTopUpMicros: 5_000_000,
            dollars: Self.dollars,
            balances: balances,
            currency: .usd
        )

        // Other covers the payment alone, and the paying currency never converts.
        #expect(costs["other"] == "no fee")
        // Jeffy's $2.00 leaves $3.00 for Other to sell at 1%.
        #expect(costs["jeffy"] == "~$0.03 fee")
        #expect(costs.count == 2)
    }
}
