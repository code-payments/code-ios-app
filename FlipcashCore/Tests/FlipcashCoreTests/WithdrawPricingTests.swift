import Foundation
import Testing
@testable import FlipcashCore

/// The `pricing_*` sections of `test-vectors/withdraw_v2.json` (orchestrator commit c3294075): the
/// exact token quantities a withdrawal is approved with, and whether they still pay when the
/// reserves are read again. The copy is the one ``WithdrawV2FundingTests`` loads.
@Suite struct WithdrawPricingTests {

    struct Fixture: Decodable, Sendable {
        let pricingQuantities: [Quantity]
        let pricingCases: [Case]
        let pricingApprovals: [Approval]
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
        }

        struct Failure: Decodable, Sendable {
            let reason: String
            let source: String
            let soldMicros: Int64
            let minimumMicros: Int64
        }

        struct Leg: Decodable, Sendable {
            let source: String
            let conversion: Bool
            let tokenQuarks: UInt64?
            let heldTokenQuarks: UInt64?
            let soldUsdfQuarks: UInt64
            let feeUsdfQuarks: UInt64
            let deliveredUsdfQuarks: UInt64
            let oneQuarkLessDeliversUsdfQuarks: UInt64?
            let sellFeeBps: Int64
            let partial: Bool
            let balanceMicros: Int64?
            let soldMicros: Int64?
            let feeMicros: Int64?
            let deliveredMicros: Int64?
        }

        let name: String
        let input: Input
        let expected: Expected

        var testDescription: String { name }
    }

    struct Approval: Decodable, Sendable, CustomTestStringConvertible {
        struct Input: Decodable, Sendable {
            let approved: Approved
            let refreshed: Refreshed
        }

        struct Approved: Decodable, Sendable {
            let sendUsdfQuarks: UInt64
            let signedNetUsdfQuarks: UInt64
            let legs: [Leg]
        }

        struct Leg: Decodable, Sendable {
            let source: String
            let conversion: Bool
            let tokenQuarks: UInt64?
            let soldUsdfQuarks: UInt64
            let deliveredUsdfQuarks: UInt64
            let sellFeeBps: Int64
        }

        struct Refreshed: Decodable, Sendable {
            let sources: [Source]
        }

        struct Expected: Decodable, Sendable {
            let decision: String
            let sources: [Check]
        }

        struct Check: Decodable, Sendable {
            let source: String
            let sellFeeBps: Int64
            let smallestTokenQuarks: UInt64?
            let approvedNowDeliversUsdfQuarks: UInt64?
            let needsMore: Bool
            let holdingShort: Bool
        }

        let name: String
        let pricingCase: String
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
            let approvedThenReserveFalls: Fall
            let lastLegTokenQuarks: [UInt64]

            var testDescription: String { name }
        }

        struct Fall: Decodable, Sendable {
            let supplyQuarks: UInt64
            let sendApproved: Int
            let freshApproval: Int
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
            rate: Rate(fx: try #require(Decimal(string: input.fxRate)), currency: try CurrencyCode(currencyCode: input.currency))
        )
    }

    @Test("The fixture loads every pricing case")
    func fixtureLoads() {
        #expect(Self.fixture.pricingCases.count == 40)
        #expect(Self.fixture.pricingQuantities.count == 14)
        #expect(Self.fixture.pricingApprovals.count == 26)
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

    // MARK: - Plans -

    @Test("A plan matches every case to the token quark", arguments: fixture.pricingCases)
    func planMatches(_ testCase: Case) throws {
        let pricing = try Self.pricing(testCase.input)
        let plan = try #require(pricing.plan(amountMicros: testCase.input.amountMicros))
        let expected = testCase.expected

        #expect(plan.sendQuarks == testCase.input.amountUsdfQuarks)
        #expect(plan.ceilingQuarks == expected.ceilingUsdfQuarks)
        #expect(plan.minimumMicros == expected.minMicros)
        #expect(WithdrawV2FundingTests.name(plan.status) == expected.status)
        #expect(plan.card.map(WithdrawV2FundingTests.name) == expected.card)
        #expect(plan.excludedSources == expected.excludedSources)
        #expect(plan.failure == expected.failure.map {
            .legBelowMinimum(source: $0.source, soldMicros: $0.soldMicros, minimumMicros: $0.minimumMicros)
        })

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
            if leg.conversion, leg.partial {
                let source = Self.source(try #require(testCase.input.sources.first { $0.id == leg.source }))
                #expect(source.price(selling: leg.tokenQuarks - 1)?.deliveredQuarks == expected.oneQuarkLessDeliversUsdfQuarks)
            }
            // The fixture pins display micros only where the conversion back is exact.
            if let balance = expected.balanceMicros { #expect(leg.balanceMicros == balance) }
            if let sold = expected.soldMicros { #expect(leg.soldMicros == sold) }
            if let fee = expected.feeMicros { #expect(leg.feeMicros == fee) }
            if let delivered = expected.deliveredMicros { #expect(leg.deliveredMicros == delivered) }
        }

        guard plan.status == .ok else { return }
        #expect(plan.legs.reduce(0) { $0 + $1.soldQuarks } == expected.grossUsdfQuarks)
        #expect(plan.legs.reduce(0) { $0 + $1.feeQuarks } == expected.conversionFeeUsdfQuarks)
        #expect(plan.surplusQuarks == expected.surplusUsdfQuarks)
        #expect(plan.sendQuarks == expected.sendUsdfQuarks)
        #expect(plan.netQuarks == expected.signedNetUsdfQuarks)
        if let gross = expected.grossMicros { #expect(plan.grossMicros == gross) }
        if let fee = expected.conversionFeeMicros { #expect(plan.conversionFeeMicros == fee) }
        if let receive = expected.receiveMicros { #expect(plan.receiveMicros == receive) }
    }

    @Test("The largest amount offered can be sent, and one micro more cannot", arguments: fixture.pricingCases)
    func ceilingIsTheLastAmount(_ testCase: Case) throws {
        let pricing = try Self.pricing(testCase.input)
        let ceiling = try #require(pricing.plan(amountMicros: testCase.input.amountMicros)).ceilingMicros

        #expect(try #require(pricing.sendQuarks(amountMicros: ceiling)) <= pricing.ceilingQuarks)
        #expect(try #require(pricing.sendQuarks(amountMicros: ceiling + 1)) > pricing.ceilingQuarks)
    }

    // MARK: - Approvals -

    @Test("Approved quantities still pay only where the fixture sends them", arguments: fixture.pricingApprovals)
    func approvalHolds(_ approval: Approval) throws {
        let reviewed = try #require(Self.fixture.pricingCases.first { $0.name == approval.pricingCase })
        let plan = try #require(try Self.pricing(reviewed.input).plan(amountMicros: reviewed.input.amountMicros))
        let approved = approval.input.approved

        // What Review froze is what this app plans for the same wallet.
        #expect(plan.sendQuarks == approved.sendUsdfQuarks)
        #expect(plan.netQuarks == approved.signedNetUsdfQuarks)
        #expect(plan.legs.map(\.source) == approved.legs.map(\.source))
        #expect(plan.legs.map(\.deliveredQuarks) == approved.legs.map(\.deliveredUsdfQuarks))

        let conversions = plan.legs.filter(\.conversion)
        #expect(conversions.map(\.tokenQuarks) == approved.legs.filter(\.conversion).map(\.tokenQuarks))
        #expect(conversions.map(\.source) == approval.expected.sources.map(\.source))

        var holds = true
        for (leg, expected) in zip(conversions, approval.expected.sources) {
            let now = Self.source(try #require(approval.input.refreshed.sources.first { $0.id == leg.source }))
            #expect(now.sellFeeBps == expected.sellFeeBps)
            #expect(now.smallestSale(delivering: leg.deliveredQuarks)?.tokenQuarks == expected.smallestTokenQuarks)
            if let delivers = expected.approvedNowDeliversUsdfQuarks {
                #expect(now.price(selling: leg.tokenQuarks)?.deliveredQuarks == delivers)
            }
            let covers = now.covers(quarks: leg.tokenQuarks, delivering: leg.deliveredQuarks)
            #expect(covers == !(expected.needsMore || expected.holdingShort))
            holds = holds && covers
        }
        #expect((holds ? "send_approved" : "fresh_approval") == approval.expected.decision)
    }

    // MARK: - Sweep -

    @Test("Every cent from $8.00 to $10.99 is planned, and holds or stops when the reserve falls", arguments: fixture.pricingSweep.setups)
    func sweep(_ setup: Sweep.Setup) throws {
        let sweep = Self.fixture.pricingSweep
        let pricing = WithdrawPricing(
            dollars: Self.dollars,
            dollarsQuarks: setup.dollarsUsdfQuarks,
            sources: setup.sources.map { Self.source($0) },
            fee: TokenAmount(quarks: sweep.withdrawalFeeUsdfQuarks, mint: .usdf),
            rate: .oneToOne
        )
        let lower = Dictionary(uniqueKeysWithValues: setup.sources.map {
            ($0.id, Self.source($0, supplyQuarks: setup.approvedThenReserveFalls.supplyQuarks))
        })
        let same = Dictionary(uniqueKeysWithValues: setup.sources.map { ($0.id, Self.source($0)) })

        var accepted = 0
        var holdsLower = 0
        var lastLegs: [UInt64] = []
        for amount in stride(from: sweep.fromMicros, through: sweep.throughMicros, by: Int(sweep.incrementMicros)) {
            let plan = try #require(pricing.plan(amountMicros: amount))
            let conversions = plan.legs.filter(\.conversion)
            if plan.status == .ok, conversions.allSatisfy({ same[$0.source]!.covers(quarks: $0.tokenQuarks, delivering: $0.deliveredQuarks) }) {
                accepted += 1
            }
            if conversions.allSatisfy({ lower[$0.source]!.covers(quarks: $0.tokenQuarks, delivering: $0.deliveredQuarks) }) {
                holdsLower += 1
            }
            lastLegs.append(try #require(plan.legs.last).tokenQuarks)
        }

        #expect(accepted == setup.accepted)
        #expect(lastLegs == setup.lastLegTokenQuarks)
        #expect(holdsLower == setup.approvedThenReserveFalls.sendApproved)
        #expect(lastLegs.count - holdsLower == setup.approvedThenReserveFalls.freshApproval)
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
        #expect(plan.sendQuarks == entered.gross)
        #expect(plan.legs.map(\.deliveredQuarks) == [entered.gross])
        #expect(plan.netQuarks == entered.net)
    }
}
