import Foundation
import Testing
@testable import FlipcashCore

/// Dollars under half a minor unit stop showing as zero and stay out of a plan, at every currency's
/// digits, including the six whose unit is one micro.
@Suite struct WithdrawDustTests {

    private static func approval(fx: Decimal, minorDigits: Int) -> WithdrawApproval {
        WithdrawApproval(
            amountMicros: 1_000_000, amountQuarks: 1_000_000, sendQuarks: 1_000_000, withdrawalFeeQuarks: 0,
            signedNetQuarks: 1_000_000, signedNetCents: 100, fx: fx, minorDigits: minorDigits,
            legs: [.init(source: "token", conversion: true, tokenQuarks: 1, deliveredQuarks: 10_000, sellFeeBps: 0)]
        )
    }

    @Test("a balance under half a micro before the sales is left out of what the wait counts, at six digits")
    func sixDigitDust() {
        // 1 quark at 0.4 is 0.4 micro, under the half micro that the unit of 1 micro rounds from.
        let approved = Self.approval(fx: Decimal(string: "0.4")!, minorDigits: 6)
        let read = WithdrawApproval.DollarsRead(beforeQuarks: 1, nowQuarks: 10_000, waitEnded: false)
        let got = approved.decide(completed: [("token", 10_000)], dollars: read, flatFeeQuarks: 0, sources: [])
        #expect(got.dollarsHeldQuarks == 9_999, "the dust that was there before the sales isn't what they credited")
        #expect(got.verdict == .waitForDollars)
    }

    @Test("a balance of half a micro or more before the sales still counts, at six digits")
    func sixDigitNotDust() {
        let approved = Self.approval(fx: Decimal(string: "0.5")!, minorDigits: 6)
        let read = WithdrawApproval.DollarsRead(beforeQuarks: 1, nowQuarks: 10_000, waitEnded: false)
        let got = approved.decide(completed: [("token", 10_000)], dollars: read, flatFeeQuarks: 0, sources: [])
        #expect(got.dollarsHeldQuarks == 10_000)
        #expect(got.verdict != .waitForDollars)
    }
}
