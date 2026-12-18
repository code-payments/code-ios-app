//
//  PaymentRequestPayTray.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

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
    /// The top-up arrived but the payment failed: "Your `topUp` is safe in your `currencyName`" over
    /// "Sam wasn’t paid. Swipe to try again.", with the slot
    /// ``PaymentRequestPayTraySlot/swipeToPay``.
    case retry(topUp: String, currencyName: String)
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
    /// What paying in this currency costs: "no fee", "~$0.51 fee" or "Apple Pay adds $7.90".
    let cost: String
    let isSelected: Bool

    /// The row's second line: "$82.10 · no fee".
    var detail: String { "\(balance) · \(cost)" }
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
}
