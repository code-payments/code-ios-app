//
//  AccessKeyFundingDustTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// The end-of-hold dust floor (spec step 4.2, row 3p): after a paid hold, less than one cent of
/// the top-up token is rounding and doesn't count.
@Suite("Access Key end-of-hold dust floor")
struct AccessKeyFundingDustTests {

    private static let floor = AccessKeyPaymentHolds.topUpDustFloor

    private func check(_ balances: [AccessKeyFunding.Balance], afterPaid: Bool) -> AccessKeyFunding.Check {
        AccessKeyFunding.endOfHold(
            holdStart: Date(timeIntervalSince1970: 1_765_000_000),
            cursorKnown: true,
            feed: [],
            balances: balances,
            afterPaid: afterPaid,
            dustFloor: Self.floor
        )
    }

    private func topUp(_ quarks: UInt64) -> AccessKeyFunding.Balance {
        AccessKeyFunding.Balance(quarks: quarks, isTopUpToken: true)
    }

    private func other(_ quarks: UInt64) -> AccessKeyFunding.Balance {
        AccessKeyFunding.Balance(quarks: quarks, isTopUpToken: false)
    }

    @Test("The floor is one cent of Dollars: 10^(6 - 2) quarks")
    func floor_isOneCentOfDollars() {
        #expect(AccessKeyPaymentHolds.topUpMint == .usdf)
        #expect(MintMetadata.usdf.decimals == 6)
        #expect(Self.floor == 10_000)
    }

    @Test("Row 3p: after a paid hold, less than one cent of the top-up token isn't eligible")
    func paid_dust_notEligible() {
        #expect(check([topUp(9_999)], afterPaid: true) == .notEligible)
        #expect(check([topUp(1)], afterPaid: true) == .notEligible)
    }

    @Test("Row 3p: after a paid hold, exactly one cent of the top-up token is eligible")
    func paid_oneCent_eligible() {
        #expect(check([topUp(10_000)], afterPaid: true) == .eligible)
    }

    @Test("Row 3p: after a timed-out hold, the same dust is eligible")
    func timedOut_dust_eligible() {
        #expect(check([topUp(9_999)], afterPaid: false) == .eligible)
    }

    @Test("Row 3p: after a paid hold, dust in another token is eligible")
    func paid_otherTokenDust_eligible() {
        #expect(check([topUp(0), other(9_999)], afterPaid: true) == .eligible)
        #expect(check([topUp(9_999), other(1)], afterPaid: true) == .eligible)
    }
}
