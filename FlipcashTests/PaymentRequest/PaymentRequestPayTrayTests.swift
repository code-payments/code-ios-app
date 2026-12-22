//
//  PaymentRequestPayTrayTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// What the Pay tray's Pay page draws from a collection's funding plan (R11-R16, R22), the words
/// VoiceOver says for it, and which page a running payment puts on top.
@MainActor
@Suite("Pay tray")
struct PaymentRequestPayTrayTests {

    private static let dollars = "dollars"
    private static let minimum: Int64 = 5_000_000

    private typealias Balance = (id: String, name: String, fiatMicros: Int64, feeBps: Int64)

    private static func funding(
        amountMicros: Int64 = 10_000_000,
        selected: String? = nil,
        balances: [Balance],
        names: [String: String]? = nil
    ) throws -> PaymentRequestPayFunding {
        let core = balances.map { CollectionFundingBalance(id: $0.id, fiatMicros: $0.fiatMicros, sellFeeBps: $0.feeBps) }
        let plan = try planCollectionFunding(
            amountMicros: amountMicros,
            minorDigits: 2,
            minimumTopUpMicros: minimum,
            selected: selected,
            lastPaid: nil,
            dollars: dollars,
            balances: core
        )
        return PaymentRequestPayFunding(
            plan: plan,
            balances: core,
            minimumTopUpMicros: minimum,
            currency: .usd,
            dollars: dollars,
            names: names ?? Dictionary(uniqueKeysWithValues: balances.map { ($0.id, $0.name) })
        )
    }

    private static func content(
        funding: PaymentRequestPayFunding?,
        title: String? = "Dinner",
        offersRail: Bool = true,
        isOverLimit: Bool = false
    ) -> PaymentRequestPayTrayContent {
        .make(payee: "Sam", amount: "$10.00", title: title, funding: funding, offersRail: offersRail, isOverLimit: isOverLimit)
    }

    // MARK: - Pay page

    @Test("R11: a covered payment swipes, says what it's for, and hides the pill when only Dollars are held")
    func coveredInDollars() throws {
        let content = Self.content(funding: try Self.funding(balances: [(Self.dollars, "Dollars", 12_000_000, 0)]))

        #expect(content.title == "Pay Sam")
        #expect(content.amount == "$10.00")
        #expect(content.note == .title("Dinner"))
        #expect(PaymentRequestPayTrayContent.noteText(.title("Dinner")) == "For Dinner")
        #expect(content.pill == nil)
        #expect(content.currencies.isEmpty)
        #expect(content.slot == .swipeToPay)
    }

    @Test("R11 and R31: an untitled request or a DM draws no note")
    func untitledHasNoNote() throws {
        let funding = try Self.funding(balances: [(Self.dollars, "Dollars", 12_000_000, 0)])

        #expect(Self.content(funding: funding, title: nil).note == nil)
        #expect(Self.content(funding: funding, title: "").note == nil)
    }

    @Test("R15: short with Apple Pay on, the slot is the pay button and the line says what Apple Pay adds")
    func shortWithRail() throws {
        let funding = try Self.funding(balances: [(Self.dollars, "Dollars", 6_000_000, 0)])
        let content = Self.content(funding: funding)

        #expect(content.slot == .payButton)
        #expect(content.note == .title("Dinner"))
        #expect(content.funding?.lines == ["Apple Pay adds $5.00, the minimum"])
    }

    @Test("R16: short with Apple Pay off, the note turns red with the shortfall and the slot is Add Money")
    func shortWithoutRail() throws {
        let funding = try Self.funding(balances: [(Self.dollars, "Dollars", 6_000_000, 0)])
        let content = Self.content(funding: funding, offersRail: false)

        #expect(content.slot == .addMoney)
        #expect(content.note == .short("You’re $4.00 short"))
        #expect(content.funding == nil)
    }

    @Test("R16: with nothing held there is no short line, so the request's note stays")
    func nothingHeldKeepsTitle() throws {
        let content = Self.content(funding: try Self.funding(balances: []), offersRail: false)

        #expect(content.slot == .addMoney)
        #expect(content.note == .title("Dinner"))
        #expect(content.pill == nil)
    }

    @Test("R22: over today's limit, the note says so in red and the slot is Pay Sam Another Way")
    func overLimit() throws {
        let funding = try Self.funding(balances: [(Self.dollars, "Dollars", 6_000_000, 0), ("jeffy", "Jeffy", 6_000_000, 100)])
        let content = Self.content(funding: funding, isOverLimit: true)

        #expect(content.note == .overLimit)
        #expect(PaymentRequestPayTrayContent.noteText(.overLimit) == "Over today’s limit")
        #expect(content.slot == .payAnotherWay)
        #expect(content.funding == nil)
        // The pill still trails the note.
        #expect(content.pill == "Dollars")
    }

    @Test("While the plan loads the page swipes with no funding line")
    func loading() {
        let content = Self.content(funding: nil)

        #expect(content.slot == .swipeToPay)
        #expect(content.funding == nil)
        #expect(content.pill == nil)
    }

    // MARK: - Inputs

    @Test("The line reads the plan's own balances: a balance left out would never read all your")
    func linePassesAllBalances() throws {
        let balances: [Balance] = [(Self.dollars, "Dollars", 6_000_000, 0), ("jeffy", "Jeffy", 2_000_000, 100)]
        let funding = try Self.funding(amountMicros: 11_000_000, balances: balances)

        #expect(funding.balances.map(\.id) == [Self.dollars, "jeffy"])
        #expect(funding.line == CollectionFundingLine(
            plan: funding.plan,
            balances: balances.map { CollectionFundingBalance(id: $0.id, fiatMicros: $0.fiatMicros, sellFeeBps: $0.feeBps) },
            minimumTopUpMicros: Self.minimum,
            currency: .usd,
            dollars: Self.dollars,
            names: ["dollars": "Dollars", "jeffy": "Jeffy"]
        ))
    }

    @Test("A currency with no name falls back to its id, and Dollars to the Dollars name")
    func names() throws {
        let funding = try Self.funding(balances: [(Self.dollars, "Dollars", 6_000_000, 0)], names: [:])

        #expect(funding.name(Self.dollars) == CollectionFundingDisplay.dollarsName)
        #expect(funding.name("jeffy") == "jeffy")
    }

    // MARK: - Currency menu

    @Test("R13: the menu lists Dollars then each held currency, with its balance and cost, the paying one checked")
    func currencyMenu() throws {
        let funding = try Self.funding(balances: [(Self.dollars, "Dollars", 8_000_000, 0), ("jeffy", "Jeffy", 6_000_000, 100)])
        let content = Self.content(funding: funding)

        #expect(content.pill == "Dollars")
        #expect(content.currencies.map(\.id) == [Self.dollars, "jeffy"])
        #expect(content.currencies.map(\.name) == ["Dollars", "Jeffy"])
        #expect(content.currencies.map(\.balance) == ["$8.00", "$6.00"])
        #expect(content.currencies.map(\.isSelected) == [true, false])
        #expect(content.currencies.allSatisfy { $0.cost != nil })
        #expect(content.currencies[0].detail == "$8.00 · \(content.currencies[0].cost ?? "")")
    }

    @Test("Paying in a currency other than Dollars shows the pill even with nothing else held")
    func pillForPayingCurrency() throws {
        let funding = try Self.funding(selected: "jeffy", balances: [(Self.dollars, "Dollars", 12_000_000, 0)], names: ["dollars": "Dollars", "jeffy": "Jeffy"])

        #expect(funding.showsPill)
        #expect(Self.content(funding: funding).pill == "Jeffy")
        #expect(funding.currencyRows.map(\.id) == [Self.dollars, "jeffy"])
        #expect(funding.currencyRows.last?.isSelected == true)
    }

    @Test("When no plan can be made for the menu, every row stays with no cost and the page still draws")
    func menuCostsThrow() throws {
        let valid = try Self.funding(balances: [(Self.dollars, "Dollars", 8_000_000, 0), ("jeffy", "Jeffy", 6_000_000, 100)])
        // A balance listed twice makes the planner throw for every currency.
        let broken = PaymentRequestPayFunding(
            plan: valid.plan,
            balances: valid.balances + [CollectionFundingBalance(id: "jeffy", fiatMicros: 1_000_000, sellFeeBps: 100)],
            minimumTopUpMicros: Self.minimum,
            currency: .usd,
            dollars: Self.dollars,
            names: valid.names
        )

        let rows = broken.currencyRows
        #expect(rows.map(\.id) == [Self.dollars, "jeffy"])
        #expect(rows.allSatisfy { $0.cost == nil })
        #expect(rows.map(\.detail) == ["$8.00", "$6.00"])
    }

    // MARK: - VoiceOver

    @Test("Exact-cent US dollar amounts have a spoken form; anything else keeps the screen's text", arguments: [
        (Int64(90_000_000), CurrencyCode.usd, "90 dollars" as String?),
        (7_900_000, .usd, "7 dollars 90 cents"),
        (510_000, .usd, "51 cents"),
        (1_010_000, .usd, "1 dollar 1 cent"),
        (0, .usd, "0 dollars"),
        (5_001, .usd, nil),
        (7_900_000, .cad, nil),
    ])
    func spokenMoney(micros: Int64, currency: CurrencyCode, spoken: String?) {
        #expect(PaymentRequestPaySpoken.money(micros: micros, currency: currency) == spoken)
    }

    @Test("The short line and the pay button's hint are spoken in words")
    func spokenShortAndHint() throws {
        let funding = try Self.funding(balances: [(Self.dollars, "Dollars", 6_000_000, 0)])

        #expect(PaymentRequestPaySpoken.short(funding) == "You’re 4 dollars short.")
        #expect(PaymentRequestPaySpoken.payButtonHint(funding, payee: "Sam") == "Adds 5 dollars, then pays Sam 10 dollars.")
    }

    @Test("A shortfall below a cent is spoken as the cent amount the short line shows")
    func spokenShortMatchesShownCents() throws {
        // $10.00 against $7.895: the short line rounds the $2.105 shortfall up to $2.11.
        let funding = try Self.funding(balances: [(Self.dollars, "Dollars", 7_895_000, 0)])

        #expect(funding.line.shortBy == "You’re $2.11 short")
        #expect(PaymentRequestPaySpoken.short(funding) == "You’re 2 dollars 11 cents short.")
    }

    @Test("Nothing held has no short line to speak")
    func spokenShortNothingHeld() throws {
        #expect(PaymentRequestPaySpoken.short(try Self.funding(balances: [])) == nil)
    }

    @Test("The swipe names the paying currency and says any fee, rounded to the cent as the funding line rounds it")
    func spokenSwipe() throws {
        let covered = try Self.funding(balances: [(Self.dollars, "Dollars", 12_000_000, 0)])
        #expect(PaymentRequestPaySpoken.swipe(covered, payee: "Sam") == "Pay Sam 10 dollars in Dollars.")

        // $8 Dollars and $6 Jeffy: Jeffy sells $2.02 into the payment with a ~$0.02 fee.
        let converting = try Self.funding(balances: [(Self.dollars, "Dollars", 8_000_000, 0), ("jeffy", "Jeffy", 6_000_000, 100)])
        #expect(converting.plan.totalFeeMicros > 0)
        let spoken = try #require(PaymentRequestPaySpoken.swipe(converting, payee: "Sam"))
        #expect(spoken.hasPrefix("Pay Sam 10 dollars in Dollars, plus "))
        #expect(spoken.hasSuffix(" in fees."))
        #expect(!spoken.contains("$"))
    }

    @Test("One failure gives one haptic and releases retry even if the shake is interrupted",
          arguments: [false, true])
    func interruptedFeedback(reduced: Bool) async {
        let model = PaymentRequestPayTrayModel()
        var haptics = 0
        let task = Task {
            await model.failureFeedback(safe: true, reduceMotion: reduced) {
                haptics += 1
                withUnsafeCurrentTask { $0?.cancel() }
            }
        }
        await task.value
        #expect(model.failureFeedbackComplete)
        await model.failureFeedback(safe: true, reduceMotion: reduced) { haptics += 1 }
        #expect(haptics == 1)
        #expect(model.shakePhase == (reduced ? 0 : 1))
        await model.failureFeedback(safe: false, reduceMotion: reduced)
        #expect(!model.failureFeedbackComplete)
    }

    @Test("A newly failed top-up payment holds the ring until failure feedback finishes")
    func failureHoldsRing() {
        let page = PaymentRequestPayTrayPage.phase(
            isPaid: false, isRunning: false, topUpStillOnItsWay: nil, topUpSafe: "$5.00"
        )
        #expect(page == .finishing)
        #expect(page?.holdsTray == true)
    }

    // MARK: - Phase

    @Test("The retry title reassures the payer without repeating the currency")
    func retryTitle() {
        #expect(PaymentRequestPayTrayContent.retryTitle(topUp: "$5.00") == "Your $5.00 is safe")
    }

    @Test("Paid wins over running, which wins over a top-up on its way, which wins over a retry")
    func phasePriority() {
        typealias Page = PaymentRequestPayTrayPage
        #expect(Page.phase(isPaid: true, isRunning: true, topUpStillOnItsWay: "$5.00", topUpSafe: "$5.00") == .paid)
        #expect(Page.phase(isPaid: false, isRunning: true, topUpStillOnItsWay: "$5.00", topUpSafe: "$5.00") == .finishing)
        #expect(Page.phase(isPaid: false, isRunning: false, topUpStillOnItsWay: "$5.00", topUpSafe: "$5.00") == .topUpPending(topUp: "$5.00"))
        #expect(Page.phase(isPaid: false, isRunning: false, topUpStillOnItsWay: nil, topUpSafe: "$5.00", failureFeedbackComplete: true)
            == .retry(topUp: "$5.00"))
        #expect(Page.phase(isPaid: false, isRunning: false, topUpStillOnItsWay: nil, topUpSafe: nil) == nil)
    }

    @Test("R18/R19: the ring holds the tray open through Paying and Paid, and no other page does")
    func ringHoldsTray() {
        typealias Page = PaymentRequestPayTrayPage
        // Paid with the payment no longer running still holds: the X must not flash in the 500 ms hold.
        let paid = Page.phase(isPaid: true, isRunning: false, topUpStillOnItsWay: nil, topUpSafe: nil)
        #expect(paid?.holdsTray == true)
        #expect(Page.finishing.holdsTray)
        let open: [Page] = [.pay, .paymentDetails, .addMoney, .topUpPending(topUp: "$5.00"), .retry(topUp: "$5.00")]
        #expect(open.allSatisfy { !$0.holdsTray })
    }

    @Test("VoiceOver hears Paying Sam as the ring starts and Paid. Payment sent. on success, and nothing on other pages")
    func ringAnnouncements() {
        typealias Page = PaymentRequestPayTrayPage
        #expect(Page.finishing.announcement(payee: "Sam") == "Paying Sam")
        #expect(Page.paid.announcement(payee: "Sam") == "Paid. Payment sent.")
        let quiet: [Page] = [.pay, .paymentDetails, .addMoney, .topUpPending(topUp: "$5.00"), .retry(topUp: "$5.00")]
        #expect(quiet.allSatisfy { $0.announcement(payee: "Sam") == nil })
    }

    // MARK: - Add Money

    @Test("R17: the shortfall rounds up to the currency's minor unit", arguments: [
        (Int64(7_900_000), Int64(7_900_000)),
        (7_900_001, 7_910_000),
        (1, 10_000),
        (0, 0),
    ])
    func shortfallRoundsUp(micros: Int64, rounded: Int64) {
        #expect(PaymentRequestPayTrayView.roundedUpToMinorUnit(micros, currency: .usd) == rounded)
    }
}
