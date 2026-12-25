import Foundation
import Testing
@testable import FlipcashCore

/// `pricing_approvals` and `pricing_approval_sequences` of `test-vectors/withdraw_v2.json`: B7's
/// decision on a swipe, from what a review approved and what the wallet and the flat fee read now.
@Suite struct WithdrawApprovalTests {

    struct Fixture: Decodable, Sendable {
        let pricingApprovals: [Case]
        let pricingApprovalSequences: [Sequence]
        let pricingSweep: Sweep
        let pricingSweepSmall: Sweep
    }

    /// `pricing_sweep` and `pricing_sweep_small`: a run of whole-cent amounts, each approved against
    /// the reserve as it stands and then decided against four moved reserves.
    struct Sweep: Decodable, Sendable {
        struct Source: Decodable, Sendable {
            let id: String
            let tokenQuarks: UInt64
            let supplyQuarks: UInt64
            let poolSellFeeBps: Int?
        }

        struct Move: Decodable, Sendable {
            let supplyQuarks: UInt64
            let sendApproved: Int
            let freshApproval: Int
            let causes: [String: Int]
            let estimateShowsLower: Int
            let sendsLessThanApproved: Int
        }

        struct Setup: Decodable, Sendable, CustomTestStringConvertible {
            let name: String
            let dollarsUsdfQuarks: UInt64
            let sources: [Source]
            let approvedThenReserveFalls: Move
            let approvedThenReserveRises: Move
            let approvedThenReserveFalls100Steps: Move
            let approvedThenReserveFalls200Steps: Move

            var moves: [(String, Move)] {
                [("falls", approvedThenReserveFalls), ("rises", approvedThenReserveRises),
                 ("falls 100 steps", approvedThenReserveFalls100Steps), ("falls 200 steps", approvedThenReserveFalls200Steps)]
            }

            var testDescription: String { name }
        }

        let fromMicros: Int64
        let throughMicros: Int64
        let incrementMicros: Int64
        let withdrawalFeeUsdfQuarks: UInt64
        let setups: [Setup]
    }

    struct Approved: Decodable, Sendable {
        struct Leg: Decodable, Sendable {
            let source: String
            let conversion: Bool
            let tokenQuarks: UInt64?
            let deliveredUsdfQuarks: UInt64
            let sellFeeBps: Int64
        }

        let amountMicros: Int64
        let amountUsdfQuarks: UInt64
        let sendUsdfQuarks: UInt64
        let withdrawalFeeUsdfQuarks: UInt64
        let signedNetUsdfQuarks: UInt64
        let signedNetUsdCents: Int64
        let currency: String
        let fxRate: String
        let minorDigits: Int
        let legs: [Leg]
    }

    struct Refreshed: Decodable, Sendable {
        struct Source: Decodable, Sendable {
            let id: String
            let tokenQuarks: UInt64
            let supplyQuarks: UInt64
            let poolSellFeeBps: Int64?
        }

        let withdrawalFeeUsdfQuarks: UInt64
        let sources: [Source]
    }

    struct Completed: Decodable, Sendable {
        let source: String
        let expectedDeliveredUsdfQuarks: UInt64
    }

    struct DollarsRead: Decodable, Sendable {
        let beforeUsdfQuarks: UInt64?
        let nowUsdfQuarks: UInt64
        let waitEnded: Bool
    }

    struct Expected: Decodable, Sendable {
        struct Row: Decodable, Sendable {
            let source: String
            let state: String
            let sellFeeBps: Int64?
            let holdingShort: Bool
            let feeRateHigher: Bool
            let saleBelowMinimum: Bool
            let approvedNowSoldUsdfQuarks: UInt64?
            let approvedNowFeeUsdfQuarks: UInt64?
            let approvedNowDeliversUsdfQuarks: UInt64?
            let expectedDeliveredUsdfQuarks: UInt64?
            let sellTokenQuarks: UInt64?
            let signedSaleUsdfQuarks: UInt64?
            let signedSaleNative: String?
        }

        let decision: String
        let route: String?
        let sources: [Row]
        let approvedUsdCents: Int64
        let toleranceBaseUsdfQuarks: UInt64
        let leastSignedNetUsdfQuarks: UInt64
        let dollarsHeldUsdfQuarks: UInt64?
        let waitTargetUsdfQuarks: UInt64?
        let waitSlackUsdfQuarks: UInt64?
        let nowSendUsdfQuarks: UInt64?
        let nowSignedNetUsdfQuarks: UInt64?
        let nowUsdCents: Int64?
        let withdrawalFeeChanged: Bool
        let sendBelowMinimum: Bool
        let estimateTooLow: Bool
        let sendUsdfQuarks: UInt64?
        let signedNetUsdfQuarks: UInt64?
        let leftInDollarsUsdfQuarks: UInt64?
    }

    struct Case: Decodable, Sendable, CustomTestStringConvertible {
        struct Input: Decodable, Sendable {
            let approved: Approved
            let completed: [Completed]
            let dollars: DollarsRead?
            let refreshed: Refreshed
        }

        let name: String
        let input: Input
        let expected: Expected

        var testDescription: String { name }
    }

    struct Sequence: Decodable, Sendable, CustomTestStringConvertible {
        struct Input: Decodable, Sendable {
            let approved: Approved
            let completed: [Completed]
            let refreshes: [Refreshed]
        }

        struct Outcomes: Decodable, Sendable {
            let refreshes: [Expected]
        }

        let name: String
        let input: Input
        let expected: Outcomes

        var testDescription: String { name }
    }

    static let fixture: Fixture = {
        let url = Bundle.module.url(forResource: "withdraw_v2", withExtension: "json", subdirectory: "Fixtures")!
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode(Fixture.self, from: Data(contentsOf: url))
    }()

    /// The house sell fee a pool that names none is priced at.
    static let houseSellFeeBps: Int64 = 100

    static func approval(_ approved: Approved) throws -> WithdrawApproval {
        WithdrawApproval(
            amountMicros: approved.amountMicros,
            amountQuarks: approved.amountUsdfQuarks,
            sendQuarks: approved.sendUsdfQuarks,
            withdrawalFeeQuarks: approved.withdrawalFeeUsdfQuarks,
            signedNetQuarks: approved.signedNetUsdfQuarks,
            signedNetCents: approved.signedNetUsdCents,
            fx: try #require(Decimal(string: approved.fxRate)),
            minorDigits: approved.minorDigits,
            legs: approved.legs.map {
                .init(source: $0.source, conversion: $0.conversion, tokenQuarks: $0.tokenQuarks ?? 0,
                      deliveredQuarks: $0.deliveredUsdfQuarks, sellFeeBps: $0.sellFeeBps)
            }
        )
    }

    static func sources(_ refreshed: Refreshed) -> [WithdrawSource] {
        refreshed.sources.map {
            WithdrawSource(id: $0.id, tokenQuarks: $0.tokenQuarks, supplyQuarks: $0.supplyQuarks,
                           sellFeeBps: $0.poolSellFeeBps ?? houseSellFeeBps)
        }
    }

    static func decide(
        _ approved: Approved, completed: [Completed], dollars: DollarsRead?, refreshed: Refreshed
    ) throws -> WithdrawApprovalDecision {
        try approval(approved).decide(
            completed: completed.map { ($0.source, $0.expectedDeliveredUsdfQuarks) },
            dollars: dollars.map {
                .init(beforeQuarks: $0.beforeUsdfQuarks, nowQuarks: $0.nowUsdfQuarks, waitEnded: $0.waitEnded)
            },
            flatFeeQuarks: refreshed.withdrawalFeeUsdfQuarks,
            sources: sources(refreshed)
        )
    }

    /// Every figure the vector pins, field by field.
    static func expect(_ got: WithdrawApprovalDecision, _ want: Expected, approved: Approved, _ name: String) throws {
        #expect(got.verdict.rawValue == want.decision, "\(name): decision")
        #expect(got.route?.rawValue == want.route, "\(name): route")
        #expect(got.baseQuarks == want.toleranceBaseUsdfQuarks, "\(name): tolerance base")
        #expect(got.leastNetQuarks == want.leastSignedNetUsdfQuarks, "\(name): least net")
        #expect(got.dollarsHeldQuarks == want.dollarsHeldUsdfQuarks, "\(name): dollars held")
        #expect(got.waitTargetQuarks == want.waitTargetUsdfQuarks, "\(name): wait target")
        #expect(got.waitSlackQuarks == want.waitSlackUsdfQuarks, "\(name): wait slack")
        #expect(got.nowSendQuarks == want.nowSendUsdfQuarks, "\(name): now send")
        #expect(got.nowNetQuarks == want.nowSignedNetUsdfQuarks, "\(name): now net")
        #expect(got.nowCents == want.nowUsdCents, "\(name): now cents")
        #expect(got.causes.contains(.withdrawalFeeChanged) == want.withdrawalFeeChanged, "\(name): fee changed")
        #expect(got.causes.contains(.sendBelowMinimum) == want.sendBelowMinimum, "\(name): below minimum")
        #expect(got.causes.contains(.estimateTooLow) == want.estimateTooLow, "\(name): estimate too low")
        #expect(got.sendQuarks == want.sendUsdfQuarks, "\(name): send")
        #expect(got.netQuarks == want.signedNetUsdfQuarks, "\(name): net")
        #expect(got.leftInDollarsQuarks == want.leftInDollarsUsdfQuarks, "\(name): left in Dollars")

        #expect(got.rows.map(\.source) == want.sources.map(\.source), "\(name): sources")
        let rate = Rate(fx: try #require(Decimal(string: approved.fxRate)), currency: try CurrencyCode(currencyCode: approved.currency))
        for (row, want) in zip(got.rows, want.sources) {
            let at = "\(name): \(want.source)"
            #expect(row.state.rawValue == want.state, "\(at) state")
            #expect(row.sellFeeBps == want.sellFeeBps, "\(at) fee bps")
            #expect(row.holdingShort == want.holdingShort, "\(at) holding short")
            #expect(row.feeRateHigher == want.feeRateHigher, "\(at) fee rate higher")
            #expect(row.saleBelowMinimum == want.saleBelowMinimum, "\(at) below minimum")
            #expect(row.nowPrice?.soldQuarks == want.approvedNowSoldUsdfQuarks, "\(at) now sold")
            #expect(row.nowPrice?.feeQuarks == want.approvedNowFeeUsdfQuarks, "\(at) now fee")
            #expect(row.nowPrice?.deliveredQuarks == want.approvedNowDeliversUsdfQuarks, "\(at) now delivers")
            #expect(row.expectedDeliveredQuarks == want.expectedDeliveredUsdfQuarks, "\(at) expected delivered")
            #expect(row.sellTokenQuarks == want.sellTokenQuarks, "\(at) sell quarks")
            #expect(row.signedSaleQuarks == want.signedSaleUsdfQuarks, "\(at) signed sale")
            let native = row.signedSaleQuarks.map { WithdrawPricing.displayAmount($0, at: rate).value }
            #expect(native == want.signedSaleNative.flatMap { Decimal(string: $0) }, "\(at) signed native")
        }
    }

    @Test("pricing_approvals: B7 decides as the vector says", arguments: fixture.pricingApprovals)
    func decides(_ vector: Case) throws {
        let got = try Self.decide(
            vector.input.approved, completed: vector.input.completed,
            dollars: vector.input.dollars, refreshed: vector.input.refreshed)
        try Self.expect(got, vector.expected, approved: vector.input.approved, vector.name)
    }

    @Test("pricing_approval_sequences: every refresh is measured against the review", arguments: fixture.pricingApprovalSequences)
    func sequences(_ vector: Sequence) throws {
        #expect(vector.input.refreshes.count == vector.expected.refreshes.count)
        for (refreshed, want) in zip(vector.input.refreshes, vector.expected.refreshes) {
            let got = try Self.decide(vector.input.approved, completed: vector.input.completed, dollars: nil, refreshed: refreshed)
            try Self.expect(got, want, approved: vector.input.approved, vector.name)
        }
    }

    // MARK: - Sweeps -

    /// What one move of the reserve does to every amount of a sweep: how many are sent as approved,
    /// how many ask, and why.
    static func tally(_ setup: Sweep.Setup, _ sweep: Sweep, supplyQuarks: UInt64) throws -> Sweep.Move {
        let rate = Rate.oneToOne
        let pricing = WithdrawPricing(
            dollars: "dollars",
            dollarsQuarks: setup.dollarsUsdfQuarks,
            sources: setup.sources.map { source($0, supplyQuarks: $0.supplyQuarks) },
            fee: TokenAmount(quarks: sweep.withdrawalFeeUsdfQuarks, mint: .usdf),
            rate: rate
        )
        let moved = setup.sources.map { source($0, supplyQuarks: supplyQuarks) }
        var sent = 0, asked = 0, lower = 0, less = 0
        var why: [String: Int] = [:]
        for amount in stride(from: sweep.fromMicros, through: sweep.throughMicros, by: Int(sweep.incrementMicros)) {
            let plan = try #require(pricing.plan(amountMicros: amount))
            guard plan.status == .ok else { continue }
            let net = try #require(plan.netQuarks)
            let cents = (Int64(net) + 5_000) / 10_000
            let approved = WithdrawApproval(
                amountMicros: plan.amountMicros, amountQuarks: plan.amountQuarks, sendQuarks: plan.sendQuarks,
                withdrawalFeeQuarks: sweep.withdrawalFeeUsdfQuarks, signedNetQuarks: net, signedNetCents: cents,
                fx: rate.fx, minorDigits: rate.currency.maximumFractionDigits,
                legs: plan.legs.map {
                    .init(source: $0.source, conversion: $0.conversion, tokenQuarks: $0.tokenQuarks,
                          deliveredQuarks: $0.deliveredQuarks, sellFeeBps: $0.sellFeeBps)
                }
            )
            let got = approved.decide(completed: [], dollars: nil, flatFeeQuarks: sweep.withdrawalFeeUsdfQuarks, sources: moved)
            switch got.verdict {
            case .sendApproved: sent += 1
            case .freshApproval: asked += 1
            default: Issue.record("an unchanged wallet with no sale finished cannot be \(got.verdict) at \(amount)")
            }
            for cause in got.causes { why[normal(cause.rawValue), default: 0] += 1 }
            if let now = got.nowCents, now < cents { lower += 1 }
            if try #require(got.nowSendQuarks) < plan.sendQuarks { less += 1 }
        }
        return .init(supplyQuarks: supplyQuarks, sendApproved: sent, freshApproval: asked, causes: why,
                     estimateShowsLower: lower, sendsLessThanApproved: less)
    }

    static func normal(_ key: String) -> String { key.replacingOccurrences(of: "_", with: "").lowercased() }

    static func source(_ source: Sweep.Source, supplyQuarks: UInt64) -> WithdrawSource {
        WithdrawSource(id: source.id, tokenQuarks: source.tokenQuarks, supplyQuarks: supplyQuarks,
                       sellFeeBps: Int64(LaunchpadFee.poolSellFeeBps(source.poolSellFeeBps)))
    }

    static func check(_ got: Sweep.Move, _ want: Sweep.Move, _ name: String) {
        #expect(got.supplyQuarks == want.supplyQuarks, "\(name): supply")
        #expect(got.sendApproved == want.sendApproved, "\(name): sent as approved")
        #expect(got.freshApproval == want.freshApproval, "\(name): asks")
        #expect(Dictionary(uniqueKeysWithValues: got.causes.map { (normal($0.key), $0.value) })
                == Dictionary(uniqueKeysWithValues: want.causes.map { (normal($0.key), $0.value) }), "\(name): causes")
        #expect(got.estimateShowsLower == want.estimateShowsLower, "\(name): estimate shows lower")
        #expect(got.sendsLessThanApproved == want.sendsLessThanApproved, "\(name): sends less")
    }

    @Test("pricing_sweep: every cent from $8.00 to $10.99 decides as the vector counts when the reserve moves",
          arguments: fixture.pricingSweep.setups)
    func sweep(_ setup: Sweep.Setup) throws {
        let sweep = Self.fixture.pricingSweep
        for (key, move) in setup.moves {
            Self.check(try Self.tally(setup, sweep, supplyQuarks: move.supplyQuarks), move, "\(setup.name) \(key)")
        }
    }

    @Test("pricing_sweep_small: every cent from $0.27 to $1.26 decides as the vector counts when the reserve moves",
          arguments: fixture.pricingSweepSmall.setups)
    func sweepSmall(_ setup: Sweep.Setup) throws {
        let sweep = Self.fixture.pricingSweepSmall
        for (key, move) in setup.moves {
            Self.check(try Self.tally(setup, sweep, supplyQuarks: move.supplyQuarks), move, "\(setup.name) \(key)")
        }
    }

    @Test func theFixtureHoldsTheCounts() {
        #expect(Self.fixture.pricingApprovals.count == 100)
        #expect(Self.fixture.pricingApprovalSequences.count == 3)
        #expect(Self.fixture.pricingSweep.setups.count == 2)
        #expect(Self.fixture.pricingSweepSmall.setups.count == 2)
        #expect(Self.fixture.pricingSweep.fromMicros == 8_000_000 && Self.fixture.pricingSweep.throughMicros == 10_990_000)
        #expect(Self.fixture.pricingSweepSmall.fromMicros == 270_000 && Self.fixture.pricingSweepSmall.throughMicros == 1_260_000)
    }
}
