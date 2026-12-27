import Foundation
import Testing
@testable import FlipcashCore

/// The `pricing_*` sections of `test-vectors/withdraw_v2.json` (orchestrator commit f3d6daaa): the
/// exact token quantities a withdrawal is approved with, and whether they can still be sold when
/// the reserves are read again. The copy is the one ``WithdrawV2FundingTests`` loads.
/// The `pricing_approvals` and `pricing_approval_sequences` sections have a new shape and are
/// decoded by the approval suite, not here.
@Suite struct WithdrawPricingTests {

    struct Fixture: Decodable, Sendable {
        let pricingQuantities: [Quantity]
        let pricingSaleQuantities: [SaleQuantity]
        let pricingCases: [Case]
        let pricingSweep: Sweep
    }

    struct Quantity: Decodable, Sendable, CustomTestStringConvertible {
        let name: String
        let supplyQuarks: UInt64
        let heldTokenQuarks: UInt64
        let sellFeeBps: Int64
        let needUsdfQuarks: UInt64
        let tokenQuarks: UInt64?
        let deliveredUsdfQuarks: UInt64?
        let oneQuarkLessDeliversUsdfQuarks: UInt64?
        let heldDeliversUsdfQuarks: UInt64

        var testDescription: String { name }
    }

    /// How one holding is sold to cover what is still to take: whole, or the fewest token quarks
    /// whose exact value before the fee reaches it.
    struct SaleQuantity: Decodable, Sendable, CustomTestStringConvertible {
        let name: String
        let supplyQuarks: UInt64
        let heldTokenQuarks: UInt64
        let sellFeeBps: Int64
        let targetUsdfQuarks: UInt64
        let balanceUsdfQuarks: UInt64
        let tokenQuarks: UInt64
        let partial: Bool
        let soldUsdfQuarks: UInt64
        let deliveredUsdfQuarks: UInt64
        let feeUsdfQuarks: UInt64
        let oneQuarkLessWorthUsdfQuarks: UInt64?
        let surplusUsdfQuarks: UInt64
        let stillToTakeUsdfQuarks: UInt64

        var testDescription: String { name }
    }

    struct Source: Decodable, Sendable {
        let id: String
        let tokenQuarks: UInt64
        let supplyQuarks: UInt64
        let poolSellFeeBps: Int?
    }

    struct Case: Decodable, Sendable, CustomTestStringConvertible {
        struct Input: Decodable, Sendable {
            let amountMicros: Int64
            let amountUsdfQuarks: UInt64
            let currency: String
            let fxRate: String
            let minorDigits: Int
            let withdrawalFeeUsdfQuarks: UInt64
            let dollarsUsdfQuarks: UInt64
            let sources: [Source]
        }

        struct Expected: Decodable, Sendable {
            let ceilingUsdfQuarks: UInt64
            let minMicros: Int64
            let status: String
            let card: String?
            let excludedSources: [String]
            let failure: Failure?
            let legs: [Leg]
            let grossUsdfQuarks: UInt64?
            let conversionFeeUsdfQuarks: UInt64?
            let surplusUsdfQuarks: UInt64?
            let sendUsdfQuarks: UInt64?
            let signedNetUsdfQuarks: UInt64?
            let grossMicros: Int64?
            let conversionFeeMicros: Int64?
            let receiveMicros: Int64?
            let hintMinorUnits: Int64
            let moneyState: String
            let minAmountMicros: Int64?
            let amountMinorUnits: Int64?
            let sendMinorUnits: Int64?
            let conversionFeeMinorUnits: Int64?
            let sendMicros: Int64?
        }

        struct Failure: Decodable, Sendable {
            let reason: String
            let source: String
            let soldMicros: Int64?
            let minimumMicros: Int64
            let tokenQuarks: UInt64
            let soldUsdfQuarks: UInt64
        }

        struct Leg: Decodable, Sendable {
            let source: String
            let conversion: Bool
            let tokenQuarks: UInt64?
            let heldTokenQuarks: UInt64?
            let soldUsdfQuarks: UInt64
            let feeUsdfQuarks: UInt64
            let deliveredUsdfQuarks: UInt64
            let takenUsdfQuarks: UInt64
            let oneQuarkLessWorthUsdfQuarks: UInt64?
            let sellFeeBps: Int64
            let partial: Bool
            let balanceMicros: Int64?
            let soldMicros: Int64?
            let feeMicros: Int64?
            let deliveredMicros: Int64?
            let takenMicros: Int64?
            let breakdownMinorUnits: Int64?
        }

        let name: String
        let input: Input
        let expected: Expected

        var testDescription: String { name }
    }

    struct Sweep: Decodable, Sendable {
        struct Setup: Decodable, Sendable, CustomTestStringConvertible {
            let name: String
            let dollarsUsdfQuarks: UInt64
            let sources: [Source]
            let accepted: Int
            let approvedThenReserveRises: Change
            let lastLegTokenQuarks: [UInt64]

            var testDescription: String { name }
        }

        /// The reserve after the sweep's reserve moves. The decisions it causes are in the approval suite.
        struct Change: Decodable, Sendable {
            let supplyQuarks: UInt64
        }

        let fromMicros: Int64
        let throughMicros: Int64
        let incrementMicros: Int64
        let fxRate: String
        let withdrawalFeeUsdfQuarks: UInt64
        let setups: [Setup]
    }

    static let fixture: Fixture = {
        let url = Bundle.module.url(forResource: "withdraw_v2", withExtension: "json", subdirectory: "Fixtures")!
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode(Fixture.self, from: Data(contentsOf: url))
    }()

    static let dollars = "dollars"

    static func source(_ source: Source, supplyQuarks: UInt64? = nil) -> WithdrawSource {
        WithdrawSource(
            id: source.id,
            tokenQuarks: source.tokenQuarks,
            supplyQuarks: supplyQuarks ?? source.supplyQuarks,
            sellFeeBps: Int64(LaunchpadFee.poolSellFeeBps(source.poolSellFeeBps))
        )
    }

    static func pricing(_ input: Case.Input) throws -> WithdrawPricing {
        WithdrawPricing(
            dollars: dollars,
            dollarsQuarks: input.dollarsUsdfQuarks,
            sources: input.sources.map { source($0) },
            fee: TokenAmount(quarks: input.withdrawalFeeUsdfQuarks, mint: .usdf),
            rate: Rate(fx: try #require(Decimal(string: input.fxRate)), currency: try CurrencyCode(currencyCode: input.currency)),
            minorDigits: input.minorDigits
        )
    }

    @Test("The fixture loads every pricing case")
    func fixtureLoads() {
        #expect(Self.fixture.pricingCases.count == 74)
        #expect(Self.fixture.pricingQuantities.count == 14)
        #expect(Self.fixture.pricingSaleQuantities.count == 14)
        #expect(Self.fixture.pricingSweep.setups.count == 2)
    }

    // MARK: - Quantities -

    @Test("The smallest sale delivers the need, and one token quark less does not", arguments: fixture.pricingQuantities)
    func quantityMatches(_ quantity: Quantity) {
        let source = WithdrawSource(
            id: "source",
            tokenQuarks: quantity.heldTokenQuarks,
            supplyQuarks: quantity.supplyQuarks,
            sellFeeBps: quantity.sellFeeBps
        )
        let smallest = source.smallestSale(delivering: quantity.needUsdfQuarks)

        #expect(source.price(selling: quantity.heldTokenQuarks)?.deliveredQuarks == quantity.heldDeliversUsdfQuarks)
        #expect(smallest?.tokenQuarks == quantity.tokenQuarks)
        #expect(smallest?.deliveredQuarks == quantity.deliveredUsdfQuarks)
        if let tokens = quantity.tokenQuarks {
            #expect(source.price(selling: tokens - 1)?.deliveredQuarks == quantity.oneQuarkLessDeliversUsdfQuarks)
            #expect(source.covers(quarks: tokens, delivering: quantity.needUsdfQuarks))
            #expect(!source.covers(quarks: tokens - 1, delivering: quantity.needUsdfQuarks))
        }
    }

    @Test("A holding is sold whole or as the fewest token quarks worth what is left to take", arguments: fixture.pricingSaleQuantities)
    func saleQuantityMatches(_ quantity: SaleQuantity) throws {
        let source = WithdrawSource(
            id: "source",
            tokenQuarks: quantity.heldTokenQuarks,
            supplyQuarks: quantity.supplyQuarks,
            sellFeeBps: quantity.sellFeeBps
        )
        let whole = try #require(source.price(selling: quantity.heldTokenQuarks))
        let sale = quantity.balanceUsdfQuarks <= quantity.targetUsdfQuarks
            ? whole
            : try #require(source.smallestSale(worth: quantity.targetUsdfQuarks))

        #expect(whole.soldQuarks == quantity.balanceUsdfQuarks)
        #expect(sale.tokenQuarks == quantity.tokenQuarks)
        #expect(sale.soldQuarks == quantity.soldUsdfQuarks)
        #expect(sale.deliveredQuarks == quantity.deliveredUsdfQuarks)
        #expect(sale.feeQuarks == quantity.feeUsdfQuarks)
        #expect((sale.tokenQuarks < quantity.heldTokenQuarks) == quantity.partial)
        #expect(quantity.soldUsdfQuarks > quantity.targetUsdfQuarks ? quantity.soldUsdfQuarks - quantity.targetUsdfQuarks == quantity.surplusUsdfQuarks : quantity.surplusUsdfQuarks == 0)
        #expect(quantity.targetUsdfQuarks > quantity.soldUsdfQuarks ? quantity.targetUsdfQuarks - quantity.soldUsdfQuarks == quantity.stillToTakeUsdfQuarks : quantity.stillToTakeUsdfQuarks == 0)
        if sale.tokenQuarks < quantity.heldTokenQuarks {
            #expect(source.worthQuarks(selling: sale.tokenQuarks - 1) == quantity.oneQuarkLessWorthUsdfQuarks)
            #expect(try #require(quantity.oneQuarkLessWorthUsdfQuarks) < quantity.targetUsdfQuarks)
        }
    }

    // MARK: - Plans -

    @Test("A plan matches every case to the token quark", arguments: fixture.pricingCases)
    func planMatches(_ testCase: Case) throws {
        let pricing = try Self.pricing(testCase.input)
        let plan = try #require(pricing.plan(amountMicros: testCase.input.amountMicros))
        let expected = testCase.expected

        #expect(plan.amountQuarks == testCase.input.amountUsdfQuarks)
        #expect(plan.hintMinorUnits == expected.hintMinorUnits)
        #expect(WithdrawV2FundingTests.name(plan.moneyState) == expected.moneyState)
        #expect(plan.minAmountMicros == expected.minAmountMicros)
        #expect(plan.ceilingQuarks == expected.ceilingUsdfQuarks)
        #expect(plan.minimumMicros == expected.minMicros)
        #expect(WithdrawV2FundingTests.name(plan.status) == expected.status)
        #expect(plan.card.map(WithdrawV2FundingTests.name) == expected.card)
        #expect(plan.excludedSources == expected.excludedSources)
        #expect((plan.failure == nil) == (expected.failure == nil))
        if let failure = expected.failure {
            #expect(failure.reason == "leg_below_minimum")
            let drawn = try #require(pricing.plan(amountMicros: testCase.input.amountMicros, allowsSmallSales: true))
            let sale = try #require(drawn.legs.first { $0.source == failure.source })
            #expect(sale.tokenQuarks == failure.tokenQuarks)
            #expect(sale.soldQuarks == failure.soldUsdfQuarks)
            if let sold = failure.soldMicros { #expect(sale.soldMicros == sold) }
            #expect(plan.failure == .legBelowMinimum(source: failure.source, soldMicros: sale.soldMicros, minimumMicros: failure.minimumMicros))
        }

        try #require(plan.legs.count == expected.legs.count)
        for (leg, expected) in zip(plan.legs, expected.legs) {
            #expect(leg.source == expected.source)
            #expect(leg.conversion == expected.conversion)
            #expect(leg.soldQuarks == expected.soldUsdfQuarks)
            #expect(leg.feeQuarks == expected.feeUsdfQuarks)
            #expect(leg.deliveredQuarks == expected.deliveredUsdfQuarks)
            #expect(leg.sellFeeBps == expected.sellFeeBps)
            #expect(leg.partial == expected.partial)
            if leg.conversion {
                #expect(leg.tokenQuarks == expected.tokenQuarks)
                #expect(leg.heldTokenQuarks == expected.heldTokenQuarks)
            }
            #expect(leg.takenQuarks == expected.takenUsdfQuarks)
            if leg.conversion, leg.partial {
                let source = Self.source(try #require(testCase.input.sources.first { $0.id == leg.source }))
                #expect(source.worthQuarks(selling: leg.tokenQuarks - 1) == expected.oneQuarkLessWorthUsdfQuarks)
            }
            #expect(leg.breakdownMinorUnits == expected.breakdownMinorUnits)
            // The fixture pins display micros only where the conversion back is exact.
            if let balance = expected.balanceMicros { #expect(leg.balanceMicros == balance) }
            if let sold = expected.soldMicros { #expect(leg.soldMicros == sold) }
            if let taken = expected.takenMicros { #expect(leg.takenMicros == taken) }
            if let fee = expected.feeMicros { #expect(leg.feeMicros == fee) }
            if let delivered = expected.deliveredMicros { #expect(leg.deliveredMicros == delivered) }
        }

        guard plan.status == .ok else { return }
        #expect(plan.legs.reduce(0) { $0 + $1.soldQuarks } == expected.grossUsdfQuarks)
        #expect(plan.legs.reduce(0) { $0 + $1.feeQuarks } == expected.conversionFeeUsdfQuarks)
        let delivered = plan.legs.reduce(0) { $0 + $1.deliveredQuarks }
        #expect(delivered - min(delivered, plan.sendQuarks) == expected.surplusUsdfQuarks)
        #expect(plan.sendQuarks == expected.sendUsdfQuarks)
        #expect(plan.netQuarks == expected.signedNetUsdfQuarks)
        #expect(plan.amountMinorUnits == expected.amountMinorUnits)
        #expect(plan.sendMinorUnits == expected.sendMinorUnits)
        #expect(plan.conversionFeeMinorUnits == expected.conversionFeeMinorUnits)
        if let gross = expected.grossMicros { #expect(plan.grossMicros == gross) }
        if let fee = expected.conversionFeeMicros { #expect(plan.conversionFeeMicros == fee) }
        if let send = expected.sendMicros { #expect(plan.sendMicros == send) }
        if let receive = expected.receiveMicros { #expect(plan.receiveMicros == receive) }
    }

    @Test("The largest amount offered can be sent, and one micro more cannot", arguments: fixture.pricingCases)
    func ceilingIsTheLastAmount(_ testCase: Case) throws {
        let pricing = try Self.pricing(testCase.input)
        let ceiling = try #require(pricing.plan(amountMicros: testCase.input.amountMicros)).ceilingMicros

        #expect(try #require(pricing.amountQuarks(amountMicros: ceiling)) <= pricing.ceilingQuarks)
        #expect(try #require(pricing.amountQuarks(amountMicros: ceiling + 1)) > pricing.ceilingQuarks)
    }

    // MARK: - Sweep -

    @Test("Every cent from $8.00 to $10.99 is planned, and holds or stops when the reserve moves", arguments: fixture.pricingSweep.setups)
    func sweep(_ setup: Sweep.Setup) throws {
        let sweep = Self.fixture.pricingSweep
        let pricing = WithdrawPricing(
            dollars: Self.dollars,
            dollarsQuarks: setup.dollarsUsdfQuarks,
            sources: setup.sources.map { Self.source($0) },
            fee: TokenAmount(quarks: sweep.withdrawalFeeUsdfQuarks, mint: .usdf),
            rate: .oneToOne
        )
        func sources(supplyQuarks: UInt64? = nil) -> [String: WithdrawSource] {
            Dictionary(uniqueKeysWithValues: setup.sources.map { ($0.id, Self.source($0, supplyQuarks: supplyQuarks)) })
        }
        let same = sources()

        var accepted = 0
        var lastLegs: [UInt64] = []
        for amount in stride(from: sweep.fromMicros, through: sweep.throughMicros, by: Int(sweep.incrementMicros)) {
            let plan = try #require(pricing.plan(amountMicros: amount))
            let holds = plan.legs.filter(\.conversion).allSatisfy { leg in
                same[leg.source]?.price(selling: leg.tokenQuarks)
                    == WithdrawSalePrice(tokenQuarks: leg.tokenQuarks, soldQuarks: leg.soldQuarks, deliveredQuarks: leg.deliveredQuarks)
            }
            if plan.status == .ok, holds { accepted += 1 }
            lastLegs.append(try #require(plan.legs.last).tokenQuarks)
        }

        #expect(lastLegs == setup.lastLegTokenQuarks)
        #expect(accepted == setup.accepted)
    }

    // MARK: - Minimums -

    /// A typed CAD amount against the minimum the entry shows, with a $0.25 flat fee.
    struct Typed: Sendable, CustomTestStringConvertible {
        let amountMicros: Int64
        let fx: String
        let status: WithdrawFundingPlan.Status

        var testDescription: String { "\(amountMicros) at \(fx)" }
    }

    @Test("The least the entry says can be withdrawn is accepted as typed, and one cent less is not", arguments: [
        Typed(amountMicros: 310_000, fx: "1.2", status: .ok),
        Typed(amountMicros: 300_000, fx: "1.2", status: .belowMinimum),
        Typed(amountMicros: 360_000, fx: "1.4", status: .ok),
        Typed(amountMicros: 350_000, fx: "1.4", status: .belowMinimum),
    ])
    func typedMinimum(_ typed: Typed) throws {
        let pricing = WithdrawPricing(
            dollars: Self.dollars,
            dollarsQuarks: 5_000_000,
            sources: [],
            fee: TokenAmount(quarks: 250_000, mint: .usdf),
            rate: Rate(fx: try #require(Decimal(string: typed.fx)), currency: .cad)
        )
        #expect(try #require(pricing.plan(amountMicros: typed.amountMicros)).status == typed.status)
    }

    @Test("The minimum is the exact unrounded one: the amount less its conversion fees, at the rate, reaches the flat fee plus one unit")
    func minimumIsExact() throws {
        let source = WithdrawSource(id: "token", tokenQuarks: 4_000_000_000_000, supplyQuarks: 50_000 * 10_000_000_000, sellFeeBps: 1_000)
        let unit = Decimal(10_000)
        var checked = 0
        var differs = 0
        var wrong: [String] = []
        for fx in ["0.307123", "1.37", "3.25"] {
            let rate = Rate(fx: try #require(Decimal(string: fx)), currency: .cad)
            // The conversion fees of each amount don't depend on the flat fee, so they are read with none.
            let free = WithdrawPricing(
                dollars: Self.dollars, dollarsQuarks: 0, sources: [source],
                fee: TokenAmount(quarks: 0, mint: .usdf), rate: rate
            )
            for amountMicros in stride(from: Int64(90_000), through: 130_000, by: 10_000) {
                let sized = try #require(free.plan(amountMicros: amountMicros))
                try #require(sized.status == .ok)
                let conversion = Decimal(sized.conversionFeeQuarks)
                // The flat fees around the one where the minimum reaches this amount.
                let at = ((Decimal(amountMicros) - unit) / rate.fx - conversion) as NSDecimalNumber
                let first = UInt64(max(at.doubleValue.rounded(.down), 5)) - 4
                for fee in first...(first + 8) {
                    let pricing = WithdrawPricing(
                        dollars: Self.dollars, dollarsQuarks: 0, sources: [source],
                        fee: TokenAmount(quarks: fee, mint: .usdf), rate: rate
                    )
                    let plan = try #require(pricing.plan(amountMicros: amountMicros))
                    let shouldBe = Decimal(amountMicros) < (Decimal(fee) + conversion) * rate.fx + unit
                        || sized.amountQuarks <= fee + sized.conversionFeeQuarks
                    checked += 1
                    // Where the minimum rounded up to a micro and the exact one part ways.
                    if (Decimal(amountMicros) - conversion * rate.fx < Decimal(plan.minimumMicros)) != shouldBe { differs += 1 }
                    if (plan.status == .belowMinimum) != shouldBe { wrong.append("\(amountMicros) fee \(fee) at \(fx)") }
                }
            }
        }
        try #require(checked > 0)
        try #require(differs > 0, "no amount here tells the exact minimum from the rounded one")
        #expect(wrong.isEmpty, "\(wrong.count) of \(checked) amounts, \(differs) where the rounded minimum differs: \(wrong.prefix(5))")
    }

    @Test("A sale just under one cent is refused, not enlarged, even where it shows one cent")
    func saleUnderOneUnit_isNotEnlarged() throws {
        let testCase = try #require(Self.fixture.pricingCases.first { $0.name == "price-cad-sale-rounds-down-under-minimum" })
        let pricing = try Self.pricing(testCase.input)
        let refused = try #require(pricing.plan(amountMicros: testCase.input.amountMicros))
        let drawn = try #require(pricing.plan(amountMicros: testCase.input.amountMicros, allowsSmallSales: true))
        let sale = try #require(drawn.legs.last { $0.conversion })

        #expect(refused.status == .preflightFailed)
        #expect(refused.legs.isEmpty)
        #expect(WithdrawPricing.displayUnits(sale.soldQuarks, at: pricing.rate) == 1)
        #expect(!WithdrawPricing.isAtLeastOneUnit(sale.soldQuarks, at: pricing.rate))
    }

    // MARK: - Money -

    /// What Money offers for `tokens` token quarks of one currency and `dollarsQuarks` Dollars, in
    /// USD against a $0.25 flat fee.
    private static func moneyPlan(tokens: UInt64 = 0, dollarsQuarks: UInt64 = 0) throws -> WithdrawPricedPlan {
        let pricing = WithdrawPricing(
            dollars: dollars,
            dollarsQuarks: dollarsQuarks,
            sources: [WithdrawSource(id: "token", tokenQuarks: tokens, supplyQuarks: moneySupply, sellFeeBps: 100)],
            fee: TokenAmount(quarks: 250_000, mint: .usdf),
            rate: .oneToOne
        )
        return try #require(pricing.plan(amountMicros: 100_000))
    }

    private static let moneySupply: UInt64 = 50_000 * 10_000_000_000

    private static let moneySource = WithdrawSource(id: "token", tokenQuarks: 1_000 * 10_000_000_000, supplyQuarks: moneySupply, sellFeeBps: 100)

    /// `money-state-tokens-send-equals-fee` and `money-state-tokens-send-one-micro-over-fee` name a
    /// holding worth $0.252525 and $0.252526. Both deliver no more than the fee once the delivery is
    /// floored to a quark.
    @Test("A holding whose sale doesn't clear the flat fee is at or below it", arguments: [
        (worth: UInt64(252_525), delivered: UInt64(249_999)),
        (worth: UInt64(252_526), delivered: UInt64(250_000)),
    ])
    func moneyState_saleAtTheFee(worth: UInt64, delivered: UInt64) throws {
        let sale = try #require(Self.moneySource.smallestSale(worth: worth))
        let plan = try Self.moneyPlan(tokens: sale.tokenQuarks)

        #expect(sale.deliveredQuarks == delivered)
        #expect(plan.ceilingQuarks == worth)
        #expect(plan.moneyState == .atOrBelowFee)
        #expect(plan.minAmountMicros == nil)
        #expect(plan.status == .belowMinimum)
    }

    @Test("Money is spendable from the first token quark that delivers one quark over the flat fee")
    func moneyState_firstSaleOverTheFee() throws {
        let sale = try #require(Self.moneySource.smallestSale(delivering: 250_001))

        #expect(try Self.moneyPlan(tokens: sale.tokenQuarks).moneyState == .spendable)
        #expect(try Self.moneyPlan(tokens: sale.tokenQuarks - 1).moneyState == .atOrBelowFee)
    }

    @Test("Dollars of exactly half a cent count, and one quark less doesn't")
    func dollarsOfHalfAUnit_count() throws {
        let half = try Self.moneyPlan(dollarsQuarks: 5_000)
        #expect(half.ceilingQuarks == 5_000)
        #expect(half.moneyState == .atOrBelowFee)
        #expect(half.excludedSources.isEmpty)

        let under = try Self.moneyPlan(dollarsQuarks: 4_999)
        #expect(under.ceilingQuarks == 0)
        #expect(under.moneyState == .zero)
        #expect(under.excludedSources == [Self.dollars])
    }

    // MARK: - Rounding -

    /// An entered CAD amount, the rate, and the USDF quarks it takes before and after the flat fee.
    struct Entered: Sendable, CustomTestStringConvertible {
        let amountMicros: Int64
        let fx: String
        let gross: UInt64
        let fee: UInt64
        let net: UInt64

        var testDescription: String { "\(amountMicros) at \(fx)" }
    }

    @Test("An amount becomes USDF quarks half-up once, and the flat fee comes off that", arguments: [
        Entered(amountMicros: 1_000_000, fx: "1.40", gross: 714_286, fee: 250_000, net: 464_286),
        Entered(amountMicros: 1_890_000, fx: "1.40", gross: 1_350_000, fee: 250_000, net: 1_100_000),
        Entered(amountMicros: 1_010_000, fx: "1.28", gross: 789_063, fee: 250_000, net: 539_063),
        Entered(amountMicros: 1_000_000, fx: "1.01", gross: 990_099, fee: 250_000, net: 740_099),
        Entered(amountMicros: 107_650_000, fx: "1.3737", gross: 78_365_000, fee: 500_000, net: 77_865_000),
    ], [false, true])
    func roundsOnce(_ entered: Entered, fromTheWire: Bool) throws {
        // The server sends the rate as a double.
        let rate = fromTheWire
            ? Rate(exchangeRate: try #require(Double(entered.fx)), currency: .cad)
            : Rate(fx: try #require(Decimal(string: entered.fx)), currency: .cad)
        let pricing = WithdrawPricing(
            dollars: Self.dollars,
            dollarsQuarks: 200_000_000,
            sources: [],
            fee: TokenAmount(quarks: entered.fee, mint: .usdf),
            rate: rate
        )
        let plan = try #require(pricing.plan(amountMicros: entered.amountMicros))

        #expect(plan.status == .ok)
        #expect(plan.amountQuarks == entered.gross)
        #expect(plan.sendQuarks == entered.gross)
        #expect(plan.legs.map(\.deliveredQuarks) == [entered.gross])
        #expect(plan.netQuarks == entered.net)
    }
}
