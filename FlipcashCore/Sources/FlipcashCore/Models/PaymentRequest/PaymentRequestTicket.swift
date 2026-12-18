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
        /// A group's count, with the faces of `paidPayers`, each with a check: "Nobody’s paid yet"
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
    /// `nil` for a split, which keeps the old card.
    public func ticket(
        _ request: GroupPaymentRequest,
        viewer: UserID?,
        requesterFirstName: String,
        title: String?,
        paidPayers: [GroupPaymentRequest.Payer],
        viewerPayer: GroupPaymentRequest.Payer?
    ) -> PaymentRequestTicket? {
        // Interface stub: slice 3 words the group and DM readings.
        nil
    }
}
