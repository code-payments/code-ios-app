//
//  PaymentRequestTicket.swift
//  FlipcashCore
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation

/// What the ticket card shows for a collection, in a private group or a tip DM, already put into
/// words for one viewer.
///
/// Above the perforation: the "Request" label, the amount or "Closed", the title, and the From line.
/// Below it: the ``Status`` and the ``Action``.
public struct PaymentRequestTicket: Hashable, Sendable, Codable {

    /// The label at the ticket's top.
    public static let label = "Request"

    /// Who can pay the request.
    public enum Audience: Hashable, Sendable, Codable {
        /// Anyone in a private group but the requester.
        case group
        /// The one other member of a tip DM.
        case dm
    }

    /// A paid member's display data, without settlement or intent details.
    public struct Payment: Codable, Hashable, Sendable {
        public let userID: UserID
        public let paidAt: Date?

        /// Takes only a recorded payment with a known payer.
        public init?(_ payer: GroupPaymentRequest.Payer) {
            guard payer.isPaid, let userID = payer.userID else { return nil }
            self.userID = userID
            self.paidAt = payer.paidAt
        }
    }

    /// The ticket's headline.
    public enum Headline: Hashable, Sendable, Codable {
        /// The amount each payer pays, two decimals: "$46.60 each" in a group, "$46.60" in a DM.
        case amount(String)
        /// "Closed", drawn in the success color in place of the amount.
        case closed

        /// The headline as drawn.
        public var text: String {
            switch self {
            case .amount(let text): text
            case .closed: "Closed"
            }
        }
    }

    /// The line under the perforation that says who has paid.
    public enum Status: Hashable, Sendable, Codable {
        /// A group's count, with the faces of `paidPayers`, each with a check: "Nobody's paid yet"
        /// when none has, else "2 paid".
        case group(paidCount: Int, paidPayers: [UserID])
        /// A DM's status: "Not paid yet", then "Paid".
        case dm(isPaid: Bool)
    }

    /// What the ticket offers the viewer at its foot.
    public enum Action: Hashable, Sendable, Codable {
        /// The payer hasn't paid and the request is open: the button "Pay $46.60", which opens the
        /// Pay tray.
        case pay(label: String)
        /// The viewer paid `amount`: "You paid $46.60" with a success check while the request is
        /// open, and with a grey check and `paidOn` once closed, as "You paid $46.60 · Nov 21".
        case paid(amount: String, paidOn: String?)
        /// The requester's running total in a group: "Collected" over `total`.
        case collected(total: String)
        /// Nothing: the requester in a DM, or a payer who didn't pay a closed request.
        case none
    }

    public let audience: Audience
    public let headline: Headline
    /// The request's title as typed; `nil` in a DM and for a collection sent without one.
    public let title: String?
    /// "From Sam · anyone in the group" or "From you · anyone in the group" in a group; "From Sam"
    /// or "From you" in a DM.
    public let from: String
    public let status: Status
    public let action: Action

    public init(audience: Audience, headline: Headline, title: String?, from: String, status: Status, action: Action) {
        self.audience = audience
        self.headline = headline
        self.title = title
        self.from = from
        self.status = status
        self.action = action
    }
}

extension PaymentRequestCopy {

    /// The ticket `viewer` sees for `request`, from `requesterFirstName`, the opened `title`,
    /// the payers who have paid (`paidPayers`) and the viewer's own payer row (`viewerPayer`);
    /// `nil` for a split, which keeps the old card. A request past its end at `now` reads as Closed.
    ///
    /// `viewerPayer` is what the caller knows of the viewer in a group: their paid row, an unpaid row
    /// when the server says they haven't paid, or `nil` when it hasn't said yet. While it is `nil`
    /// the ticket offers no Pay button, so a viewer who paid is never asked twice. In a DM the
    /// viewer is the one payer, and the payer summary settles it.
    public func ticket(
        _ request: GroupPaymentRequest,
        viewer: UserID?,
        requesterFirstName: String,
        title: String?,
        paidPayers: [GroupPaymentRequest.Payer],
        viewerPayer: GroupPaymentRequest.Payer?,
        cachedPayments: [PaymentRequestTicket.Payment] = [],
        now: Date = .now,
        locale: Locale = .autoupdatingCurrent,
        timeZone: TimeZone = .autoupdatingCurrent
    ) -> PaymentRequestTicket? {
        guard request.collection != nil, let amount = collectionAmount(request) else { return nil }

        let amountText = amount.formatted(minimumFractionDigits: 2)
        let isCreator = viewer != nil && viewer == request.creator
        let isOpen = request.effectiveStatus(at: now) == .open
        let payments = paidPayers.isEmpty ? cachedPayments : paidPayers.compactMap(PaymentRequestTicket.Payment.init)
        let paidCount = request.payerSummary?.paidCount ?? payments.count
        let audience: PaymentRequestTicket.Audience = request.kind == .dm ? .dm : .group
        let isDmPaid = audience == .dm && paidCount >= 1

        let headline: PaymentRequestTicket.Headline
        if !isOpen {
            headline = .closed
        } else {
            headline = .amount(audience == .group ? "\(amountText) each" : amountText)
        }

        let who = isCreator ? "you" : requesterFirstName
        let from = audience == .group ? "From \(who) · anyone in the group" : "From \(who)"

        let status: PaymentRequestTicket.Status
        switch audience {
        case .group: status = .group(paidCount: paidCount, paidPayers: payments.map(\.userID))
        case .dm:    status = .dm(isPaid: isDmPaid)
        }

        // The viewer paid when their own row says so; in a DM the viewer is the one payer, so a
        // paid summary is enough.
        let payment = payments.first { $0.userID == viewer }
        let viewerHasPaid = viewerPayer?.isPaid == true || payment != nil || (!isCreator && isDmPaid)

        let action: PaymentRequestTicket.Action
        if viewer == nil {
            // With no viewer the ticket can't tell the requester from a payer, so it offers nothing.
            action = .none
        } else if isCreator {
            switch audience {
            case .group:
                let total = viewerAmount(Decimal(request.payerSummary?.nativeAmountPaid ?? 0), currency: request.collection?.currency ?? "")
                action = .collected(total: total?.formatted(minimumFractionDigits: 2) ?? "")
            case .dm:
                action = .none
            }
        } else if viewerHasPaid {
            // The request's own amount, not what the row recorded (spec inconsistency 1).
            let paidAt = viewerPayer?.paidAt ?? payment?.paidAt
            let format = Date.FormatStyle(locale: locale, timeZone: timeZone).month(.abbreviated).day()
            let date = isOpen ? nil : paidAt?.formatted(format)
            action = .paid(amount: amountText, paidOn: date)
        } else if isOpen && (audience == .dm ? request.payerSummary != nil : viewerPayer != nil) {
            action = .pay(label: "Pay \(amountText)")
        } else {
            action = .none
        }

        let trimmedTitle = title?.trimmingCharacters(in: .whitespacesAndNewlines)
        return PaymentRequestTicket(
            audience: audience,
            headline: headline,
            title: audience == .dm || trimmedTitle?.isEmpty != false ? nil : trimmedTitle,
            from: from,
            status: status,
            action: action
        )
    }
}

extension PaymentRequestTicket.Status {

    /// The status as drawn: "Nobody's paid yet" or "2 paid" in a group; "Not paid yet" or "Paid"
    /// in a DM.
    public var text: String {
        switch self {
        case .group(let paidCount, _): paidCount == 0 ? "Nobody's paid yet" : "\(paidCount) paid"
        case .dm(let isPaid):          isPaid ? "Paid" : "Not paid yet"
        }
    }
}

extension PaymentRequestTicket {

    /// What VoiceOver reads for the ticket, top to bottom, as one sentence list:
    /// "Request, $46.60 each, Dinner, From Sam · anyone in the group, 1 paid, Pay $46.60".
    public var spokenText: String {
        let actionText: String
        switch action {
        case .pay(let label):              actionText = label
        case .paid(let amount, let paidOn): actionText = ["You paid \(amount)", paidOn].compactMap { $0 }.joined(separator: ", ")
        case .collected(let total):        actionText = "Collected \(total)"
        case .none:                        actionText = ""
        }
        return [Self.label, headline.text, title ?? "", from, status.text, actionText]
            .filter { !$0.isEmpty }
            .joined(separator: ", ")
    }
}

private extension GroupPaymentRequest.Payer {
    var paidAt: Date? {
        guard case .paid(let date, _) = status else { return nil }
        return date
    }
}
