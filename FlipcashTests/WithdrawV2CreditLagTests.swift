//
//  WithdrawV2CreditLagTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// `Converted.creditMayLag` reads the last swipe's sells, not every sell that happened to start from
/// the same Dollars, and holds only for the 60 seconds after the last one finalized.
@Suite("Withdraw v2 credit lag")
struct WithdrawV2CreditLagTests {

    typealias KeptSell = WithdrawSubmissionStore.KeptSell
    typealias Converted = WithdrawSubmissionStore.Converted

    private static let jeffy = "jeffy"
    private static let speck = "speck"
    private static let finalized = Date(timeIntervalSinceReferenceDate: 1_000_000)

    private static func sell(
        _ source: String,
        quarks: UInt64,
        net: UInt64,
        dollarsBefore: UInt64?,
        heldBefore: UInt64?,
        finalizedAt: Date? = finalized,
        attempt: UUID?
    ) -> KeptSell {
        KeptSell(
            source: source,
            quarks: quarks,
            netQuarks: net,
            ids: .generate(),
            mayLand: true,
            finalizedAt: finalizedAt,
            dollarsBefore: dollarsBefore,
            heldBefore: heldBefore,
            attemptID: attempt
        )
    }

    private static func converted(_ sells: [KeptSell]) -> Converted {
        Converted(approved: .init(currency: "usd", amountMicros: 1, amountQuarks: 1), sells: sells)
    }

    private static func lags(_ converted: Converted, dollars: UInt64, held: [String: UInt64], after seconds: TimeInterval) -> Bool {
        converted.creditMayLag(dollars: dollars, held: { held[$0] ?? 0 }, at: finalized.addingTimeInterval(seconds))
    }

    // MARK: Sells of different attempts

    @Test("A sell of the same token and Dollars by an earlier attempt doesn't end the refusal for the last attempt's")
    func credit_lag_resell_of_same_token_from_same_dollars_still_refused() {
        // Attempt 1 sold 6M of Jeffy from 20M, attempt 2 sold 6M more from 14M, and both started from
        // 4M Dollars. 8M Jeffy is held and the Dollars still show 4M: attempt 2's credit is late.
        let first = UUID(), second = UUID()
        let sells = [
            Self.sell(Self.jeffy, quarks: 6_000_000, net: 5_000_000, dollarsBefore: 4_000_000, heldBefore: 20_000_000, finalizedAt: Self.finalized.addingTimeInterval(-30), attempt: first),
            Self.sell(Self.jeffy, quarks: 6_000_000, net: 5_000_000, dollarsBefore: 4_000_000, heldBefore: 14_000_000, attempt: second),
        ]

        #expect(Self.lags(Self.converted(sells), dollars: 4_000_000, held: [Self.jeffy: 8_000_000], after: 1))
    }

    @Test("A credit for one attempt's sell doesn't release the refusal while another attempt's from the same Dollars may be late")
    func credit_lag_earlier_attempts_net_is_added_while_the_window_is_open() {
        // Attempt 1 sold Speck and attempt 2 sold Jeffy, both from 0 Dollars. Dollars showing 3M could be
        // attempt 1's credit alone, with attempt 2's 2M still to come, or 2M plus something else.
        let first = UUID(), second = UUID()
        let sells = [
            Self.sell(Self.speck, quarks: 4_000_000, net: 3_000_000, dollarsBefore: 0, heldBefore: 10_000_000, finalizedAt: Self.finalized.addingTimeInterval(-30), attempt: first),
            Self.sell(Self.jeffy, quarks: 4_000_000, net: 2_000_000, dollarsBefore: 0, heldBefore: 10_000_000, attempt: second),
        ]
        let held = [Self.speck: UInt64(6_000_000), Self.jeffy: 6_000_000]

        #expect(Self.lags(Self.converted(sells), dollars: 3_000_000, held: held, after: 1))
        #expect(Self.lags(Self.converted(sells), dollars: 1_000_000, held: held, after: 1))
        // Both credits are in.
        #expect(!Self.lags(Self.converted(sells), dollars: 5_000_000, held: held, after: 1))
    }

    @Test("An earlier attempt's sell older than the window still counts while the last one's window is open")
    func credit_lag_earlier_attempts_sell_past_the_window_still_counts() {
        let first = UUID(), second = UUID()
        let sells = [
            Self.sell(Self.speck, quarks: 6_000_000, net: 5_000_000, dollarsBefore: 4_000_000, heldBefore: 20_000_000, finalizedAt: Self.finalized.addingTimeInterval(-90), attempt: first),
            Self.sell(Self.jeffy, quarks: 3_000_000, net: 3_000_000, dollarsBefore: 4_000_000, heldBefore: 20_000_000, attempt: second),
        ]
        // Attempt 1's 5M shows and attempt 2's 3M doesn't, with both tokens as their sells left them.
        let held = [Self.speck: UInt64(14_000_000), Self.jeffy: 20_000_000]

        #expect(Self.lags(Self.converted(sells), dollars: 9_000_000, held: held, after: 1))
        #expect(!Self.lags(Self.converted(sells), dollars: 12_000_000, held: held, after: 1))
        // Attempt 1's token reading missing doesn't release what attempt 2's own readings hold.
        #expect(Self.lags(Self.converted(sells), dollars: 5_000_000, held: [Self.jeffy: 20_000_000], after: 1))
    }

    @Test("A credit that landed before the last attempt began isn't counted again")
    func credit_lag_earlier_attempts_credit_from_other_dollars_is_not_added() {
        // Attempt 2 started once attempt 1's 3M had landed, so it began from 3M Dollars.
        let first = UUID(), second = UUID()
        let sells = [
            Self.sell(Self.speck, quarks: 4_000_000, net: 3_000_000, dollarsBefore: 0, heldBefore: 10_000_000, finalizedAt: Self.finalized.addingTimeInterval(-30), attempt: first),
            Self.sell(Self.jeffy, quarks: 4_000_000, net: 2_000_000, dollarsBefore: 3_000_000, heldBefore: 10_000_000, attempt: second),
        ]
        let held = [Self.speck: UInt64(6_000_000), Self.jeffy: 6_000_000]

        #expect(Self.lags(Self.converted(sells), dollars: 3_000_000, held: held, after: 1))
        #expect(!Self.lags(Self.converted(sells), dollars: 5_000_000, held: held, after: 1))
    }

    @Test("The sells of one swipe, which share its attempt, are all held to their readings")
    func credit_lag_one_swipes_sells_are_read_together() {
        let attempt = UUID()
        let sells = [
            Self.sell(Self.speck, quarks: 4_000_000, net: 3_000_000, dollarsBefore: 0, heldBefore: 10_000_000, finalizedAt: Self.finalized.addingTimeInterval(-5), attempt: attempt),
            Self.sell(Self.jeffy, quarks: 4_000_000, net: 2_000_000, dollarsBefore: 0, heldBefore: 10_000_000, attempt: attempt),
        ]
        let converted = Self.converted(sells)

        #expect(Self.lags(converted, dollars: 0, held: [Self.speck: 6_000_000, Self.jeffy: 6_000_000], after: 1))
        #expect(Self.lags(converted, dollars: 4_999_999, held: [Self.speck: 6_000_000, Self.jeffy: 6_000_000], after: 1))
        #expect(!Self.lags(converted, dollars: 5_000_000, held: [Self.speck: 6_000_000, Self.jeffy: 6_000_000], after: 1))
        // One of the swipe's tokens moved: not the state the sells left.
        #expect(!Self.lags(converted, dollars: 0, held: [Self.speck: 6_000_000, Self.jeffy: 7_000_000], after: 1))
    }

    @Test("Sells kept without an attempt id read only the last one")
    func credit_lag_sells_without_an_attempt_id_read_the_last_alone() {
        let sells = [
            Self.sell(Self.speck, quarks: 4_000_000, net: 3_000_000, dollarsBefore: 0, heldBefore: 10_000_000, finalizedAt: Self.finalized.addingTimeInterval(-5), attempt: nil),
            Self.sell(Self.jeffy, quarks: 4_000_000, net: 2_000_000, dollarsBefore: 0, heldBefore: 10_000_000, attempt: nil),
        ]

        // Speck's holdings no longer match its reading, which would end a refusal that read it too.
        #expect(Self.lags(Self.converted(sells), dollars: 1_000_000, held: [Self.speck: 1, Self.jeffy: 6_000_000], after: 1))
        // The expected Dollars are the last sell's alone: 2M, not 5M.
        #expect(!Self.lags(Self.converted(sells), dollars: 2_000_000, held: [Self.speck: 1, Self.jeffy: 6_000_000], after: 1))
    }

    // MARK: Stored sells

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

    @Test("A sell's attempt id survives being kept and read back")
    func keptsell_attempt_id_round_trips() throws {
        let sell = Self.sell(Self.jeffy, quarks: 1, net: 1, dollarsBefore: 0, heldBefore: 1, attempt: UUID())

        let decoded = try JSONDecoder().decode(KeptSell.self, from: JSONEncoder().encode(sell))

        #expect(decoded == sell)
        #expect(decoded.attemptID == sell.attemptID)
    }

    // MARK: A clock that moved backwards

    @Test("A clock behind the last sale's finalized time by up to the window still refuses, and further behind doesn't", arguments: [
        (seconds: -30.0, refused: true),
        (seconds: -59.0, refused: true),
        (seconds: -60.0, refused: true),
        (seconds: -61.0, refused: false),
        (seconds: -3_600.0, refused: false),
    ])
    func credit_lag_backward_clock_is_bounded(seconds: TimeInterval, refused: Bool) {
        let sells = [Self.sell(Self.jeffy, quarks: 6_000_000, net: 5_000_000, dollarsBefore: 4_000_000, heldBefore: 20_000_000, attempt: UUID())]

        #expect(Self.lags(Self.converted(sells), dollars: 4_000_000, held: [Self.jeffy: 14_000_000], after: seconds) == refused)
    }

    @Test("The refusal still ends once the window has passed")
    func credit_lag_ends_after_the_window() {
        let sells = [Self.sell(Self.jeffy, quarks: 6_000_000, net: 5_000_000, dollarsBefore: 4_000_000, heldBefore: 20_000_000, attempt: UUID())]
        let converted = Self.converted(sells)

        #expect(Self.lags(converted, dollars: 4_000_000, held: [Self.jeffy: 14_000_000], after: 59))
        #expect(!Self.lags(converted, dollars: 4_000_000, held: [Self.jeffy: 14_000_000], after: 60))
    }

    // MARK: Overflow

    @Test("Net quarks that overflow when summed make the reading unusable and never refuse")
    func credit_lag_overflowing_net_does_not_refuse() {
        // 100 + max wraps to 99 and + 200 to 299, which a wrapped sum would read as above 150 Dollars.
        let attempt = UUID()
        let sells = [
            Self.sell(Self.speck, quarks: 1, net: .max, dollarsBefore: 100, heldBefore: 10, finalizedAt: Self.finalized.addingTimeInterval(-5), attempt: attempt),
            Self.sell(Self.jeffy, quarks: 1, net: 200, dollarsBefore: 100, heldBefore: 10, attempt: attempt),
        ]

        #expect(!Self.lags(Self.converted(sells), dollars: 150, held: [Self.speck: 9, Self.jeffy: 9], after: 1))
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
