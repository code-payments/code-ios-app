import Foundation
import Testing
@testable import FlipcashCore

/// The `interrupted_cases` that finish the kept approval (`expected.finish`): every approved sale is done
/// and nothing is left of the approval, so the swipe plans and sells nothing and the send is measured from
/// the Dollars balance (`interrupted_scope`, "Finishing the kept approval").
@Suite struct WithdrawFinishTests {

    typealias Case = WithdrawInterruptedSwipeTests.Case

    static let cases: [Case] = WithdrawInterruptedSwipeTests.fixture.interruptedCases.filter { $0.expected.finish != nil }

    /// What a swipe on `testCase` decides, or nil when the kept approval is not finished.
    static func decide(_ testCase: Case) throws -> (WithdrawApprovalDecision, WithdrawInterruptedSwipe.Finishing)? {
        let retry = testCase.input.retry
        let record = WithdrawInterruptedSwipeTests.record(testCase.input.kept)
        let withdrawal = WithdrawInterruptedSwipe.Withdrawal(
            currency: retry.currency,
            amountMicros: retry.amountMicros,
            amountQuarks: retry.amountUsdfQuarks,
            fx: try #require(Decimal(string: retry.fxRate)),
            minorDigits: retry.minorDigits
        )
        guard let finishing = WithdrawInterruptedSwipe.finishing(
            record: record,
            noted: WithdrawInterruptedSwipeTests.noted(testCase.input.review.noted),
            withdrawal: withdrawal
        ) else { return nil }
        let feeChanged = retry.withdrawalFeeUsdfQuarks != record.feeQuarks
        let decision = finishing.approval.decide(
            completed: finishing.completed,
            // A changed flat fee stops the swipe before any balance is read.
            dollars: feeChanged ? nil : .init(
                beforeQuarks: record.dollarsBeforeQuarks,
                nowQuarks: retry.dollarsUsdfQuarks,
                waitEnded: testCase.input.balanceWaitEnded
            ),
            flatFeeQuarks: retry.withdrawalFeeUsdfQuarks,
            sources: []
        )
        return (decision, finishing)
    }

    @Test("The fixture holds twenty finishing cases")
    func fixtureHoldsTheCases() {
        #expect(Self.cases.count == 20)
    }

    @Test("A swipe that finishes the kept approval decides as the vector does", arguments: cases)
    func finishes(_ testCase: Case) throws {
        let (decision, _) = try #require(try Self.decide(testCase), "\(testCase.name) finishes the kept approval")
        let finish = try #require(testCase.expected.finish)
        let name = testCase.name

        let verdict: String = switch decision.verdict {
        case .sendApproved: "send_delivered"
        case .waitForDollars: "wait_for_dollars"
        case .partiallyConverted, .freshApproval: "partially_converted"
        }
        #expect(verdict == testCase.expected.decision, "\(name) decision")
        #expect(decision.waitTargetQuarks == finish.waitTargetUsdfQuarks, "\(name) wait_target")
        #expect(decision.waitSlackQuarks == finish.waitSlackUsdfQuarks, "\(name) wait_slack")
        #expect(decision.dollarsHeldQuarks == finish.dollarsHeldUsdfQuarks, "\(name) dollars_held")
        #expect(decision.causes.contains(.withdrawalFeeChanged) == finish.withdrawalFeeChanged, "\(name) withdrawal_fee_changed")
        #expect(decision.causes.contains(.sendBelowMinimum) == finish.sendBelowMinimum, "\(name) send_below_minimum")
        #expect(decision.causes.contains(.estimateTooLow) == finish.estimateTooLow, "\(name) estimate_too_low")
        #expect(decision.sendQuarks == finish.sendUsdfQuarks, "\(name) send")
        #expect(decision.netQuarks == finish.signedNetUsdfQuarks, "\(name) signed_net")
        #expect(decision.leftInDollarsQuarks == finish.leftInDollarsUsdfQuarks, "\(name) left_in_dollars")
        if !finish.withdrawalFeeChanged, !finish.sendBelowMinimum, verdict != "wait_for_dollars" {
            #expect(decision.nowSendQuarks == finish.nowSendUsdfQuarks, "\(name) now_send")
            #expect(decision.nowNetQuarks == finish.nowSignedNetUsdfQuarks, "\(name) now_signed_net")
            #expect(decision.nowCents == finish.nowUsdCents, "\(name) now_usd_cents")
        }
    }

    @Test("A swipe the vectors plan from the balances does not finish the kept approval", arguments: WithdrawInterruptedSwipeTests.cases)
    func plannedCasesDoNotFinish(_ testCase: Case) throws {
        let retry = testCase.input.retry
        let withdrawal = WithdrawInterruptedSwipe.Withdrawal(
            currency: retry.currency, amountMicros: retry.amountMicros, amountQuarks: retry.amountUsdfQuarks,
            fx: try #require(Decimal(string: retry.fxRate)), minorDigits: retry.minorDigits
        )
        #expect(
            WithdrawInterruptedSwipe.finishing(
                record: WithdrawInterruptedSwipeTests.record(testCase.input.kept),
                noted: WithdrawInterruptedSwipeTests.noted(testCase.input.review.noted),
                withdrawal: withdrawal
            ) == nil,
            "\(testCase.name) is planned"
        )
    }
}
