import Foundation
import Testing
@testable import FlipcashCore

/// `interrupted_cases` of `test-vectors/withdraw_v2.json`: what a swipe does with the attempt an earlier
/// swipe kept after its sales started. The cases that finish the kept approval (`expected.finish`) are
/// not read here: they belong to the balance-measured send.
@Suite struct WithdrawInterruptedSwipeTests {

    struct Fixture: Decodable, Sendable {
        let interruptedCases: [Case]
        let attemptCases: [AttemptCase]
    }

    /// `attempt_cases`: how a kept record is read, and whether a swipe is the same withdrawal.
    struct AttemptCase: Decodable, Sendable, CustomTestStringConvertible {
        struct Kept: Decodable, Sendable {
            let terms: String?
            let currency: String
            let amountMicros: Int64
            let amountUsdfQuarks: UInt64
            let sendUsdfQuarks: UInt64?
            let withdrawalFeeUsdfQuarks: UInt64
            let signedNetUsdfQuarks: UInt64?
            let destination: String?
        }

        struct Swipe: Decodable, Sendable {
            let currency: String
            let amountMicros: Int64
            let sendUsdfQuarks: UInt64
            let withdrawalFeeUsdfQuarks: UInt64
            let destination: String?
        }

        struct Input: Decodable, Sendable {
            let kept: Kept
            let swipe: Swipe
        }

        struct Expected: Decodable, Sendable {
            let termsRead: String?
            let keptSendUsdfQuarks: UInt64?
            let keptSignedNetUsdfQuarks: UInt64?
            let sameWithdrawal: Bool?
            let failClosed: Bool
        }

        let name: String
        let input: Input
        let expected: Expected

        var testDescription: String { name }
    }

    struct Case: Decodable, Sendable, CustomTestStringConvertible {
        struct Kept: Decodable, Sendable {
            struct Sale: Decodable, Sendable {
                let source: String
                let state: String
                let approvedUsdfQuarks: UInt64?
                let soldUsdfQuarks: UInt64?
                let expectedDeliveredUsdfQuarks: UInt64?
            }

            let terms: String?
            let attemptId: String?
            let currency: String
            let amountMicros: Int64
            let amountUsdfQuarks: UInt64
            let sendUsdfQuarks: UInt64?
            let withdrawalFeeUsdfQuarks: UInt64
            let signedNetUsdfQuarks: UInt64?
            let approvedConversionUsdfQuarks: UInt64?
            let dollarsBeforeUsdfQuarks: UInt64?
            let sells: [Sale]
        }

        struct Noted: Decodable, Sendable {
            struct Sale: Decodable, Sendable {
                let source: String
                let state: String
            }

            let attemptId: String?
            let sells: [Sale]
        }

        struct Review: Decodable, Sendable {
            let noted: Noted?
        }

        struct Clock: Decodable, Sendable {
            let startedAtMs: Int64?
            let nowMs: Int64
        }

        struct Retry: Decodable, Sendable {
            let amountMicros: Int64
            let currency: String
            let fxRate: String
            let amountUsdfQuarks: UInt64
            let minorDigits: Int
            let withdrawalFeeUsdfQuarks: UInt64
            let dollarsUsdfQuarks: UInt64
            let sources: [WithdrawPricingTests.Source]
        }

        struct Input: Decodable, Sendable {
            let kept: Kept
            let review: Review
            let creditMayLag: Bool
            let balanceWaitEnded: Bool
            let keptClock: Clock?
            let retry: Retry
        }

        struct Expected: Decodable, Sendable {
            /// `expected.finish`: what a swipe that finishes the kept approval reads and decides.
            struct Finish: Decodable, Sendable {
                let waitTargetUsdfQuarks: UInt64?
                let waitSlackUsdfQuarks: UInt64?
                let dollarsHeldUsdfQuarks: UInt64?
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

            let termsRead: String?
            let status: String
            let newReview: Bool?
            let sellsMore: Bool?
            let newConversionUsdfQuarks: UInt64?
            let leftOfApprovalUsdfQuarks: UInt64?
            let feesAlreadyPaidUsdfQuarks: UInt64?
            let sendUsdfQuarks: UInt64?
            let decision: String?
            let refusedBy: String?
            let approvalAfterUsdfQuarks: UInt64?
            let finish: Finish?
        }

        let name: String
        let input: Input
        let expected: Expected

        var testDescription: String { name }
    }

    static let fixture: Fixture = {
        let url = Bundle.module.url(forResource: "withdraw_v2", withExtension: "json", subdirectory: "Fixtures")!
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode(Fixture.self, from: Data(contentsOf: url))
    }()

    /// The cases this suite reads: every one that does not finish the kept approval.
    static let cases: [Case] = fixture.interruptedCases.filter { $0.expected.finish == nil }

    /// The five cases that fail while a swipe is capped by the amount entered and not by what is left of its approval.
    static let capCases: [String] = [
        "interrupted-same-amount-would-sell-more",
        "interrupted-one-cent-over-what-is-left",
        "interrupted-twice-over-what-is-left",
        "interrupted-swipe-again-on-a-review-that-was-new",
        "interrupted-new-review-in-turn-same-amount",
    ]

    static func plan(_ retry: Case.Retry) throws -> WithdrawPricedPlan? {
        let pricing = WithdrawPricing(
            dollars: WithdrawPricingTests.dollars,
            dollarsQuarks: retry.dollarsUsdfQuarks,
            sources: retry.sources.map { WithdrawPricingTests.source($0) },
            fee: TokenAmount(quarks: retry.withdrawalFeeUsdfQuarks, mint: .usdf),
            rate: Rate(fx: try #require(Decimal(string: retry.fxRate)), currency: try CurrencyCode(currencyCode: retry.currency)),
            minorDigits: retry.minorDigits
        )
        return pricing.plan(amountMicros: retry.amountMicros)
    }

    static func record(_ kept: Case.Kept) -> WithdrawInterruptedSwipe.Record {
        WithdrawInterruptedSwipe.Record(
            tag: kept.terms,
            attemptID: kept.attemptId,
            currency: kept.currency,
            amountMicros: kept.amountMicros,
            amountQuarks: kept.amountUsdfQuarks,
            sendQuarks: kept.sendUsdfQuarks,
            feeQuarks: kept.withdrawalFeeUsdfQuarks,
            signedNetQuarks: kept.signedNetUsdfQuarks,
            approvedConversionQuarks: kept.approvedConversionUsdfQuarks,
            dollarsBeforeQuarks: kept.dollarsBeforeUsdfQuarks,
            sales: kept.sells.map {
                WithdrawInterruptedSwipe.Sale(
                    source: $0.source,
                    state: $0.state == "finished" ? .finished : .uncertain,
                    approvedQuarks: $0.approvedUsdfQuarks,
                    soldQuarks: $0.soldUsdfQuarks,
                    expectedDeliveredQuarks: $0.expectedDeliveredUsdfQuarks
                )
            }
        )
    }

    static func noted(_ noted: Case.Noted?) -> WithdrawInterruptedSwipe.Noted? {
        noted.map { noted in
            WithdrawInterruptedSwipe.Noted(
                attemptID: noted.attemptId,
                sales: noted.sells.map { .init(source: $0.source, state: $0.state == "finished" ? .finished : .uncertain) }
            )
        }
    }

    /// The hold's answer for this swipe: the case's, or from the stored start time alone when it has a clock.
    static func creditMayLag(_ input: Case.Input) -> Bool {
        guard let clock = input.keptClock else { return input.creditMayLag }
        guard let started = clock.startedAtMs else { return false }
        return (-60_000 ..< 60_000).contains(clock.nowMs - started)
    }

    static func decide(_ testCase: Case) throws -> (WithdrawInterruptedSwipe.Outcome, WithdrawPricedPlan)? {
        guard let plan = try plan(testCase.input.retry) else { return nil }
        let outcome = WithdrawInterruptedSwipe.decide(
            record: record(testCase.input.kept),
            noted: noted(testCase.input.review.noted),
            plan: plan,
            currency: testCase.input.retry.currency,
            creditMayLag: creditMayLag(testCase.input)
        )
        return (outcome, plan)
    }

    static func name(_ decision: WithdrawInterruptedSwipe.Decision?) -> String? {
        switch decision {
        case nil: nil
        case .failClosed: "fail_closed"
        case .waitForSale: "wait_for_sale"
        case .sendFromDollars: "send_from_dollars"
        case .partiallyConverted: "partially_converted"
        case .sellAndSend: "sell_and_send"
        }
    }

    static func name(_ refusal: WithdrawInterruptedSwipe.Refusal?) -> String? {
        switch refusal {
        case nil: nil
        case .unreadableRecord: "unreadable_record"
        case .saleUncertain: "sale_uncertain"
        case .creditMayLag: "credit_may_lag"
        case .overTheApproval: "over_the_approval"
        }
    }

    static func name(_ terms: WithdrawInterruptedSwipe.Terms?) -> String? {
        switch terms {
        case nil: nil
        case .amountIncludesFees: "amount_includes_fees"
        case .amountIsTheSend: "amount_is_the_send"
        }
    }

    @Test("The fixture loads every interrupted case")
    func fixtureLoads() {
        #expect(Self.fixture.interruptedCases.count == 79)
        #expect(Self.cases.count + Self.fixture.interruptedCases.filter { $0.expected.finish != nil }.count == 79)
    }

    @Test("A swipe on a kept withdrawal decides as the vector does", arguments: cases)
    func decides(_ testCase: Case) throws {
        let (outcome, plan) = try #require(try Self.decide(testCase))
        let expected = testCase.expected

        #expect(String(describing: plan.status) == (expected.status == "over_ceiling" ? "overCeiling" : expected.status), "\(testCase.name) status")
        #expect(Self.name(outcome.termsRead) == expected.termsRead, "\(testCase.name) terms_read")
        #expect(outcome.isNewReview == expected.newReview, "\(testCase.name) new_review")
        #expect(outcome.sellsMore == expected.sellsMore, "\(testCase.name) sells_more")
        #expect(outcome.newConversionQuarks == expected.newConversionUsdfQuarks, "\(testCase.name) new_conversion")
        #expect(outcome.leftOfApprovalQuarks == expected.leftOfApprovalUsdfQuarks, "\(testCase.name) left_of_approval")
        #expect(outcome.feesAlreadyPaidQuarks == expected.feesAlreadyPaidUsdfQuarks, "\(testCase.name) fees_already_paid")
        #expect(Self.name(outcome.decision) == expected.decision, "\(testCase.name) decision")
        #expect(Self.name(outcome.refusal) == expected.refusedBy, "\(testCase.name) refused_by")
        #expect(outcome.approvalAfterQuarks == expected.approvalAfterUsdfQuarks, "\(testCase.name) approval_after")
    }

    @Test("A swipe never sells more than the approval it continues, and a new review sells what it showed")
    func capCasesRefuse() throws {
        let named = Self.cases.filter { Self.capCases.contains($0.name) }
        #expect(named.count == Self.capCases.count)
        for testCase in named {
            let (outcome, _) = try #require(try Self.decide(testCase))
            #expect(Self.name(outcome.decision) == testCase.expected.decision, "\(testCase.name) decision")
            #expect(Self.name(outcome.refusal) == testCase.expected.refusedBy, "\(testCase.name) refused_by")
        }
    }

    static func record(_ kept: AttemptCase.Kept) -> WithdrawInterruptedSwipe.Record {
        WithdrawInterruptedSwipe.Record(
            tag: kept.terms,
            attemptID: nil,
            currency: kept.currency,
            amountMicros: kept.amountMicros,
            amountQuarks: kept.amountUsdfQuarks,
            sendQuarks: kept.sendUsdfQuarks,
            feeQuarks: kept.withdrawalFeeUsdfQuarks,
            signedNetQuarks: kept.signedNetUsdfQuarks,
            approvedConversionQuarks: nil,
            sales: [],
            destination: kept.destination
        )
    }

    @Test("The fixture loads every attempt case")
    func attemptFixtureLoads() {
        #expect(Self.fixture.attemptCases.count == 21)
    }

    @Test("A kept record is read, and a swipe compared with it, as the vector does", arguments: fixture.attemptCases)
    func readsAttempt(_ testCase: AttemptCase) {
        let record = Self.record(testCase.input.kept)
        let swipe = testCase.input.swipe
        let expected = testCase.expected

        #expect(Self.name(WithdrawInterruptedSwipe.terms(of: record)) == expected.termsRead, "\(testCase.name) terms_read")
        #expect((WithdrawInterruptedSwipe.terms(of: record) == nil) == expected.failClosed, "\(testCase.name) fail_closed")
        #expect(WithdrawInterruptedSwipe.keptSend(of: record) == expected.keptSendUsdfQuarks, "\(testCase.name) kept_send")
        #expect(WithdrawInterruptedSwipe.keptSignedNet(of: record) == expected.keptSignedNetUsdfQuarks, "\(testCase.name) kept_signed_net")
        #expect(
            WithdrawInterruptedSwipe.isSameWithdrawal(
                record: record,
                swipe: .init(
                    currency: swipe.currency,
                    amountMicros: swipe.amountMicros,
                    sendQuarks: swipe.sendUsdfQuarks,
                    feeQuarks: swipe.withdrawalFeeUsdfQuarks,
                    destination: swipe.destination
                )
            ) == expected.sameWithdrawal,
            "\(testCase.name) same_withdrawal"
        )
    }
}
