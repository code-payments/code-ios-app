//
//  PaymentRequestPayTray.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashCore

/// A page of the one Pay tray, for a group collection or a tip-DM request. Every next step is a page
/// of the same tray; trays never stack.
enum PaymentRequestPayTrayPage: Hashable {
    /// "Pay Sam": the amount, the note, the currency pill, the funding line and the slot.
    case pay
    /// "Payment Details": "Sam Gets", "You’ll Use" and "Total", opened from the funding line.
    case paymentDetails
    /// "Add Money": "You need $7.90 more to pay Sam." over the Deposit USDC and Pay Sam Another Way
    /// rows.
    case addMoney
    /// "Paying Sam": the requester's avatar inside the ring, with no close and no cancel.
    case finishing
    /// "Paid" over "Payment sent", held before the tray closes into the ticket.
    case paid
    /// Added money hasn't arrived: "Your `topUp` is still on its way" over "You won’t be charged
    /// again.", with the slot ``PaymentRequestPayTraySlot/tryAgain``.
    case topUpPending(topUp: String)
    /// The top-up arrived but the payment failed: "Your `topUp` is safe" over
    /// "Sam wasn’t paid. Swipe to try again.", with the slot
    /// ``PaymentRequestPayTraySlot/swipeToPay``.
    case retry(topUp: String)
}

/// What fills the Pay page's slot.
///
/// ``init(_:)`` maps the vectors' two slots, which assume the rail is available; the rest come from
/// the tray's own state.
enum PaymentRequestPayTraySlot: Hashable {
    /// "Swipe to Pay".
    case swipeToPay
    /// The platform pay button, whose sheet is the confirmation.
    case payButton
    /// "Add Money", which opens the ``PaymentRequestPayTrayPage/addMoney`` page, when short with no
    /// rail.
    case addMoney
    /// "Pay Sam Another Way", over today's limit.
    case payAnotherWay
    /// "Try Again", which checks a pending top-up and never places a second order.
    case tryAgain

    /// The slot for `slot` when the rail is available.
    init(_ slot: CollectionFundingSlot) {
        switch slot {
        case .swipeToPay: self = .swipeToPay
        case .payButton:  self = .payButton
        }
    }
}

/// The line under the Pay page's amount.
enum PaymentRequestPayTrayNote: Hashable {
    /// "For " and the title as typed; never shown for an untitled request or a DM.
    case title(String)
    /// The red short note, as "You’re $7.90 short", which replaces the title when no rail can close
    /// the gap.
    case short(String)
    /// The red "Over today’s limit", which replaces the title before any swipe.
    case overLimit
}

/// One row of the currency menu the pill opens, headed "Pay Sam In".
struct PaymentRequestPayCurrencyRow: Hashable, Identifiable {
    /// The currency's id, as the funding plan names it.
    let id: String
    let name: String
    /// The balance held, as "$82.10".
    let balance: String
    /// What paying in this currency costs: "no fee", "~$0.51 fee" or "Apple Pay adds $7.90"; `nil`
    /// when no plan can be made in it, and the row then shows the balance alone.
    let cost: String?
    let isSelected: Bool

    /// The row's second line: "$82.10 · no fee".
    var detail: String {
        guard let cost else { return balance }
        return "\(balance) · \(cost)"
    }
}

/// What the Pay page draws.
struct PaymentRequestPayTrayContent: Hashable {
    /// "Pay Sam".
    let title: String
    /// The request's amount, two decimals: "$90.00".
    let amount: String
    /// `nil` for an untitled request with nothing red to say.
    let note: PaymentRequestPayTrayNote?
    /// The one currency the requester gets, as "Dollars"; `nil` hides the pill, as when the viewer
    /// holds only Dollars or nothing.
    let pill: String?
    /// The funding line; `nil` while the plan loads.
    let funding: CollectionFundingLine?
    /// The currency menu's rows; empty when the pill is hidden.
    let currencies: [PaymentRequestPayCurrencyRow]
    let slot: PaymentRequestPayTraySlot

    /// The Pay page for a payment to `payee` of `amount`.
    ///
    /// - Parameters:
    ///   - payee: the requester's first name, as "Sam".
    ///   - amount: the request's amount, two decimals.
    ///   - title: the request's title as typed; `nil` or empty for a DM or an untitled request.
    ///   - funding: the funding plan and the inputs it was made from, for a group collection; `nil`
    ///     while it loads, and for a payment the planner doesn't fund.
    ///   - offersRail: whether the platform pay rail can add money here.
    ///   - isOverLimit: whether the payment is over today's send limit before any swipe.
    static func make(
        payee: String,
        amount: String,
        title: String?,
        funding: PaymentRequestPayFunding?,
        offersRail: Bool,
        isOverLimit: Bool
    ) -> PaymentRequestPayTrayContent {
        let titleNote: PaymentRequestPayTrayNote? = title.flatMap { $0.isEmpty ? nil : .title($0) }
        let pill = funding.flatMap { $0.showsPill ? $0.name($0.plan.payingCurrency) : nil }
        let currencies = pill == nil ? [] : (funding?.currencyRows ?? [])

        func content(note: PaymentRequestPayTrayNote?, line: CollectionFundingLine?, slot: PaymentRequestPayTraySlot) -> Self {
            Self(
                title: payTitle(payee: payee),
                amount: amount,
                note: note,
                pill: pill,
                funding: line,
                currencies: currencies,
                slot: slot
            )
        }

        if isOverLimit {
            return content(note: .overLimit, line: nil, slot: .payAnotherWay)
        }
        guard let funding else {
            return content(note: titleNote, line: nil, slot: .swipeToPay)
        }
        let line = funding.line
        if funding.plan.topUpMicros > 0, !offersRail {
            return content(note: line.shortBy.map(PaymentRequestPayTrayNote.short) ?? titleNote, line: nil, slot: .addMoney)
        }
        return content(note: titleNote, line: line.lines.isEmpty ? nil : line, slot: .init(line.slot))
    }

    /// "Pay Sam".
    static func payTitle(payee: String) -> String {
        String(localized: "Pay \(payee)")
    }

    /// The balance reassurance after a failed payment.
    static func retryTitle(topUp: String) -> String {
        String(localized: "Your \(topUp) is safe")
    }

    /// The note's text: "For Dinner", "You’re $7.90 short" or "Over today’s limit".
    static func noteText(_ note: PaymentRequestPayTrayNote) -> String {
        switch note {
        case .title(let title): String(localized: "For \(title)")
        case .short(let short): short
        case .overLimit:        String(localized: "Over today’s limit")
        }
    }
}

// MARK: - Funding -

/// A collection's funding plan with the exact inputs it was made from: the balances (none left
/// out), the rail's minimum and each currency's name. The funding line and the currency menu read
/// these, so "Uses all your", ", the minimum" and the names agree with the plan.
struct PaymentRequestPayFunding: Equatable {
    let plan: CollectionFundingPlan
    let balances: [CollectionFundingBalance]
    let minimumTopUpMicros: Int64
    let currency: CurrencyCode
    /// The id of the Dollars currency.
    let dollars: String
    let names: [String: String]

    /// The funding line under the amount.
    var line: CollectionFundingLine {
        CollectionFundingLine(
            plan: plan,
            balances: balances,
            minimumTopUpMicros: minimumTopUpMicros,
            currency: currency,
            dollars: dollars,
            names: names
        )
    }

    /// The name of the currency `id`, as the funding line calls it.
    func name(_ id: String) -> String {
        names[id] ?? (id == dollars ? CollectionFundingDisplay.dollarsName : id)
    }

    /// Whether the pill shows: the viewer holds a currency other than Dollars, or pays in one.
    var showsPill: Bool {
        plan.payingCurrency != dollars || balances.contains { $0.id != dollars && $0.fiatMicros > 0 }
    }

    /// The currency menu's rows: Dollars, then each balance held, then the paying currency if it's
    /// none of those, in the balances' order. A currency no plan can be made in has no cost, and
    /// the other rows keep theirs.
    var currencyRows: [PaymentRequestPayCurrencyRow] {
        var ids = [dollars]
        for balance in balances where balance.fiatMicros > 0 && !ids.contains(balance.id) {
            ids.append(balance.id)
        }
        if !ids.contains(plan.payingCurrency) { ids.append(plan.payingCurrency) }
        let held = Dictionary(balances.map { ($0.id, $0.fiatMicros) }, uniquingKeysWith: { first, _ in first })
        return ids.map { id in
            PaymentRequestPayCurrencyRow(
                id: id,
                name: name(id),
                balance: CollectionFundingDisplay.amountText(micros: held[id, default: 0], currency: currency),
                cost: cost(id),
                isSelected: id == plan.payingCurrency
            )
        }
    }

    /// What paying in `id` costs, or `nil` when no plan can be made in it.
    private func cost(_ id: String) -> String? {
        let costs = try? CollectionFundingLine.menuCosts(
            for: [id],
            amountMicros: plan.amountMicros,
            minimumTopUpMicros: minimumTopUpMicros,
            dollars: dollars,
            balances: balances,
            currency: currency
        )
        return costs?[id]
    }
}

// MARK: - Spoken Money -

/// VoiceOver's words for the Pay tray's amounts. Only an exact-cent US dollar amount has a spoken
/// form, as "7 dollars 90 cents"; any other amount keeps the text the screen shows.
enum PaymentRequestPaySpoken {

    /// "90 dollars", "7 dollars 90 cents", "51 cents" or "1 dollar 1 cent"; `nil` unless `micros`
    /// is a whole number of US cents.
    static func money(micros: Int64, currency: CurrencyCode) -> String? {
        guard currency == .usd, micros >= 0, micros % 10_000 == 0 else { return nil }
        let cents = micros / 10_000
        let dollars = cents / 100
        let rest = cents % 100
        let dollarWords = dollars == 1 ? "1 dollar" : "\(dollars) dollars"
        let centWords = rest == 1 ? "1 cent" : "\(rest) cents"
        switch (dollars, rest) {
        case (0, 0):  return "0 dollars"
        case (0, _):  return centWords
        case (_, 0):  return dollarWords
        default:      return "\(dollarWords) \(centWords)"
        }
    }

    /// "You’re 7 dollars 90 cents short.", for the plan's shortfall rounded up to the cent; `nil`
    /// when nothing is short or nothing is held. Outside US dollars it reads the shown amount.
    static func short(_ funding: PaymentRequestPayFunding) -> String? {
        funding.line.shortSpoken
    }

    /// The pay button's hint: "Adds 7 dollars 90 cents, then pays Sam 90 dollars."
    static func payButtonHint(_ funding: PaymentRequestPayFunding, payee: String) -> String? {
        guard let adds = money(micros: funding.plan.topUpMicros, currency: funding.currency),
              let pays = money(micros: funding.plan.amountMicros, currency: funding.currency) else { return nil }
        return "Adds \(adds), then pays \(payee) \(pays)."
    }

    /// The swipe's label: "Pay Sam 90 dollars in Dollars, plus about 51 cents in fees." The fee
    /// clause reads the fee as the funding line does: "about" when it rounds to the cent, "less
    /// than 1 cent" under half a cent, and left out when nothing converts or it costs nothing.
    static func swipe(_ funding: PaymentRequestPayFunding, payee: String) -> String? {
        guard let pays = money(micros: funding.plan.amountMicros, currency: funding.currency) else { return nil }
        let base = "Pay \(payee) \(pays) in \(funding.name(funding.plan.payingCurrency))"
        let kind = CollectionFundingFeeKind(
            feeMicros: funding.plan.totalFeeMicros,
            conversion: true,
            minorDigits: funding.currency.maximumFractionDigits
        )
        let fee: String
        switch kind {
        case .none, .zero:                  return "\(base)."
        case .underMinorUnit:               fee = "less than 1 cent"
        case .exact(let cents):             fee = CollectionFundingLine.spokenMoney(cents: cents)
        case .approximate(let cents):       fee = "about " + CollectionFundingLine.spokenMoney(cents: cents)
        }
        return "\(base), plus \(fee) in fees."
    }
}

// MARK: - Phase -

extension PaymentRequestPayTrayPage {

    /// The page the payment's state puts on top of the tray's own path, or `nil` to show the path's
    /// page. Paid wins over a running payment, which wins over a top-up still on its way, which
    /// wins over a payment that failed after its top-up landed.
    ///
    /// - Parameters:
    ///   - isPaid: the payment was paid while the tray was open.
    ///   - isRunning: a swipe's payment, or "Paying Sam" after a top-up, is running.
    ///   - topUpStillOnItsWay: the added amount, as "$5.00", when it hasn't arrived.
    ///   - topUpSafe: the added amount, when it arrived but the payment after it failed.
    static func phase(
        isPaid: Bool,
        isRunning: Bool,
        topUpStillOnItsWay: String?,
        topUpSafe: String?,
        failureFeedbackComplete: Bool = false
    ) -> PaymentRequestPayTrayPage? {
        if isPaid { return .paid }
        if isRunning { return .finishing }
        if let topUpStillOnItsWay { return .topUpPending(topUp: topUpStillOnItsWay) }
        if let topUpSafe {
            guard failureFeedbackComplete else { return .finishing }
            return .retry(topUp: topUpSafe)
        }
        return nil
    }

    /// Whether this page holds the tray open: "Paying Sam" and "Paid" show no X and can't be
    /// swiped away, from the ring's first frame until the tray closes into the ticket.
    var holdsTray: Bool {
        switch self {
        case .finishing, .paid: true
        case .pay, .paymentDetails, .addMoney, .topUpPending, .retry: false
        }
    }

    /// What VoiceOver announces as this page arrives: "Paying Sam" as the ring starts, then "Paid.
    /// Payment sent." `nil` for a page that says nothing on arrival.
    func announcement(payee: String) -> String? {
        switch self {
        case .finishing: String(localized: "Paying \(payee)")
        case .paid: String(localized: "Paid. Payment sent.")
        case .pay, .paymentDetails, .addMoney, .topUpPending, .retry: nil
        }
    }
}
