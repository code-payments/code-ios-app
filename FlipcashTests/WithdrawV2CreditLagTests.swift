//
//  WithdrawV2CreditLagTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// What a kept sell stores. The rule that reads it back is `WithdrawCreditLagHold`, which takes the
/// Dollars balance alone: token balances are not inputs to it, and its vectors cover the backward
/// clock and the overflowing figure.
@Suite("Withdraw v2 credit lag")
struct WithdrawV2CreditLagTests {

    typealias KeptSell = WithdrawSubmissionStore.KeptSell
    @Test("A sell stored before attempt ids were kept decodes with none")
    func keptsell_decodes_without_attempt_id() throws {
        let stored = """
        {"source":"jeffy","quarks":6000000,"netQuarks":5000000,\
        "ids":{"swapID":"AQID","fundingIntentID":"BAUG"},\
        "mayLand":true,"finalizedAt":1000000,"dollarsBefore":4000000,"heldBefore":20000000}
        """

        let sell = try JSONDecoder().decode(KeptSell.self, from: Data(stored.utf8))

        #expect(sell.attemptID == nil)
        #expect(sell.source == "jeffy")
        #expect(sell.dollarsBefore == 4_000_000)
        #expect(sell.completed)
    }
}

@MainActor
@Suite("Withdraw v2 kept sells")
struct WithdrawV2KeptSellAttemptTests {

    @Test("Every sell an attempt keeps names that attempt")
    func kept_sells_carry_the_attempt_id() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.twoSells])
        rig.transport.sellErrors[WithdrawFunds.jeffy] = ErrorSwap.invalidSwap(reasons: [])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.twoSells))

        let kept = try #require(rig.store.attempt)
        try #require(kept.sells.count == 2)
        #expect(kept.sells.allSatisfy { $0.attemptID == kept.id })
    }
}
