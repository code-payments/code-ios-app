//
//  PaymentRequestCopy.swift
//  FlipcashCore
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashCore

/// The words a payment request is shown with, its amounts restated in the viewer's display currency.
public struct PaymentRequestCopy: Sendable {

    public let displayCurrency: CurrencyCode
    public let rates: [CurrencyCode: Rate]

    public init(displayCurrency: CurrencyCode, rates: [CurrencyCode: Rate]) {
        self.displayCurrency = displayCurrency
        self.rates = rates
    }

    public init(_ display: DisplayCurrency) {
        self.init(displayCurrency: display.currency, rates: display.rates)
    }

    /// `native` in `currency`, restated for the viewer; the amount as it is when no rate converts it.
    public func viewerAmount(_ native: Decimal, currency: String) -> FiatAmount? {
        guard let code = try? CurrencyCode(currencyCode: currency) else { return nil }
        let amount = FiatAmount(value: native, currency: code)
        return amount.converted(to: displayCurrency, rates: rates) ?? amount
    }

    /// A whole amount without its fraction: "$20", "$2.50".
    private func short(_ native: Decimal, currency: String) -> String {
        viewerAmount(native, currency: currency)?.formattedDroppingZeroFraction() ?? ""
    }

    /// "$20 paid, $520 requested".
    public func progressLine(_ request: GroupPaymentRequest) -> String {
        let currency = request.split?.currency ?? ""
        return "\(short(request.paidNative, currency: currency)) paid, \(short(request.requestedNative, currency: currency)) requested"
    }

    /// The deck's amount line: "$180 of $520".
    public func deckAmounts(_ request: GroupPaymentRequest) -> String {
        let currency = request.split?.currency ?? ""
        return "\(short(request.paidNative, currency: currency)) of \(short(request.requestedNative, currency: currency))"
    }

    /// A history row's amount line: "✓ $520 paid" once COMPLETED, otherwise the progress line.
    public func historyAmounts(_ request: GroupPaymentRequest) -> String {
        switch request.status {
        case .completed:
            return "✓ \(short(request.requestedNative, currency: request.split?.currency ?? "")) paid"
        case .open, .closed, .expired, .unknown:
            return progressLine(request)
        }
    }

    /// One share's amount at full precision: "$20.00".
    public func shareAmount(_ share: GroupPaymentRequest.Share, of request: GroupPaymentRequest) -> FiatAmount? {
        viewerAmount(Decimal(share.nativeAmount), currency: request.split?.currency ?? "")
    }

    /// A share's amount as a details row and the Send button show it: "$20".
    public func shareText(_ share: GroupPaymentRequest.Share, of request: GroupPaymentRequest) -> String {
        short(Decimal(share.nativeAmount), currency: request.split?.currency ?? "")
    }

    /// The per-person amount of a request, taken from its first share.
    public func perPersonAmount(_ request: GroupPaymentRequest) -> FiatAmount? {
        guard let share = request.split?.shares.first else { return nil }
        return shareAmount(share, of: request)
    }

    // MARK: - Collections -

    /// The fixed amount each contribution to a collection pays, at full precision: "$10.00". `nil`
    /// for a split, or an amount kind this build doesn't know.
    public func collectionAmount(_ request: GroupPaymentRequest) -> FiatAmount? {
        guard let collection = request.collection, case .fixed(let fixed)? = collection.paymentAmount else { return nil }
        return viewerAmount(Decimal(fixed.nativeAmount), currency: collection.currency)
    }

    /// A collection card's title line: "$10 each".
    public func collectionEach(_ request: GroupPaymentRequest) -> String? {
        collectionAmount(request).map { "\($0.formattedDroppingZeroFraction()) each" }
    }

    /// A collection card's progress line: "$0 paid", "$30 paid".
    public func collectionPaid(_ request: GroupPaymentRequest) -> String {
        "\(short(collectionPaidNative(request), currency: request.collection?.currency ?? "")) paid"
    }

    /// What names a collection on its card and on the chat list's "sent request for" line: "$10 each"
    /// in a group, "$10" in a DM, which has one payer.
    public func collectionHeadline(_ request: GroupPaymentRequest) -> String? {
        switch request.kind {
        case .groupChat: collectionEach(request)
        case .dm:        collectionAmount(request)?.formattedDroppingZeroFraction()
        }
    }

    /// A collection card's progress line: "$30 paid" in a group; "Not paid yet", then "Paid", in a DM.
    public func collectionProgress(_ request: GroupPaymentRequest) -> String {
        switch request.kind {
        case .groupChat: collectionPaid(request)
        case .dm:        (request.payerSummary?.paidCount ?? 0) > 0 ? "Paid" : "Not paid yet"
        }
    }

    /// A collection's Request details header: "$0 paid · $10.00 each", "$22.00 paid · $11.00 each" in
    /// a group, and the amount alone, "$10" (cents kept when non-zero), in a DM.
    public func collectionDetailsAmounts(_ request: GroupPaymentRequest) -> String? {
        guard let each = collectionAmount(request) else { return nil }
        if case .dm = request.kind { return each.formattedDroppingZeroFraction() }
        let paidNative = collectionPaidNative(request)
        let paid = viewerAmount(paidNative, currency: request.collection?.currency ?? "")
        let paidText = paidNative == 0 ? (paid?.formattedDroppingZeroFraction() ?? "") : (paid?.formatted() ?? "")
        return "\(paidText) paid · \(each.formatted()) each"
    }

    /// What one payer paid into a collection: full precision ("$10.00") in a group, whole amounts
    /// truncated ("$10") in a DM to match the card and Pay button.
    public func collectionPaid(_ payer: GroupPaymentRequest.Payer, of request: GroupPaymentRequest) -> String {
        guard let amount = viewerAmount(Decimal(payer.nativeAmountPaid), currency: request.collection?.currency ?? "") else { return "" }
        switch request.kind {
        case .groupChat: return amount.formatted()
        case .dm:        return amount.formattedDroppingZeroFraction()
        }
    }

    private func collectionPaidNative(_ request: GroupPaymentRequest) -> Decimal {
        Decimal(request.payerSummary?.nativeAmountPaid ?? 0)
    }

    // MARK: - Static copy -

    /// The status line shared by the card, the deck and Request details.
    public static func statusLine(_ deadline: GroupPaymentRequest.Deadline) -> String {
        switch deadline {
        case .daysLeft(let days):
            return days == 1 ? "1 day left to pay" : "\(days) days left to pay"
        case .hoursLeft(let hours):
            return hours == 1 ? "1 hour left to pay" : "\(hours) hours left to pay"
        case .minutesLeft(let minutes):
            return minutes == 1 ? "1 minute left to pay" : "\(minutes) minutes left to pay"
        case .noDeadline:
            // Placeholder until a collection, the only request with no deadline, has a design.
            return "No deadline"
        case .paidInFull:
            return "Paid in full"
        case .closed:
            return "Closed"
        case .expired:
            return "Expired"
        }
    }

    /// The status line without "to pay", as the owed strip shows it: "2 days left".
    public static func timeLeft(_ deadline: GroupPaymentRequest.Deadline) -> String {
        switch deadline {
        case .daysLeft(let days):
            return days == 1 ? "1 day left" : "\(days) days left"
        case .hoursLeft(let hours):
            return hours == 1 ? "1 hour left" : "\(hours) hours left"
        case .minutesLeft(let minutes):
            return minutes == 1 ? "1 minute left" : "\(minutes) minutes left"
        case .noDeadline, .paidInFull, .closed, .expired:
            return statusLine(deadline)
        }
    }

    /// A share row's status: "✓ Paid", or "Hasn't paid yet" / "Didn't pay" depending on whether the
    /// request is still open.
    public static func shareStatus(_ share: GroupPaymentRequest.Share, requestIsOpen: Bool) -> String {
        if share.isPaid { return "✓ Paid" }
        return requestIsOpen ? "Hasn't paid yet" : "Didn't pay"
    }


    /// The owed strip's VoiceOver label: "<N> requests, You owe <share> for <title>, <status>".
    public static func owedAccessibilityLabel(share: String, title: String, deadline: GroupPaymentRequest.Deadline, count: Int) -> String {
        let summary = "You owe \(share) for \(title), \(statusLine(deadline))"
        return count > 1 ? "\(count) requests, \(summary)" : summary
    }
}
