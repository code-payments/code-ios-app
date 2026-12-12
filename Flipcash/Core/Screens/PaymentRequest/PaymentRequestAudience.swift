//
//  PaymentRequestAudience.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashCore

/// Who a new request asks to pay: the members of a private group, or the other member of a tip DM. It picks the create call's `kind` and the copy of the money-actions sheet and the Request flow.
enum PaymentRequestAudience: Hashable {
    /// The members of a private group.
    case group
    /// The other member of a tip DM, addressed by their first name.
    case counterpart(firstName: String)

    /// The audience "$" asks in a DM, or nil when "$" should go straight to send. A DM gets the
    /// Request/Send sheet only when it is a tip DM the server knows (`conversation` is loaded, so the
    /// app holds its chat id), the app encrypts it, and a DM seal can be built (`canSeal`), since
    /// the request widget is only ever sent sealed. A contact DM keeps today's contact send.
    /// `title` is the name the chat is shown under; with no name for the counterpart that is
    /// `Conversation.fallbackCounterpartName`, whose first word is used.
    static func dm(in conversation: Conversation?, title: String, canSeal: Bool = true) -> PaymentRequestAudience? {
        guard let conversation,
              conversation.type == .tipDm,
              E2eePolicy.shouldEncrypt(conversation),
              canSeal else { return nil }
        return .counterpart(firstName: firstName(of: title))
    }

    /// The create call's `kind` for this audience.
    var kind: GroupPaymentRequest.Kind {
        switch self {
        case .group:       .groupChat
        case .counterpart: .dm
        }
    }

    // MARK: - Copy -

    var requestRowSubtitle: String {
        switch self {
        case .group:                      "Collect money from people in the group"
        case .counterpart(let firstName): "Ask \(firstName) to pay you"
        }
    }

    var sendRowSubtitle: String {
        switch self {
        case .group:                      "Send money to someone in the group, or multiple people"
        case .counterpart(let firstName): "Send money to \(firstName)"
        }
    }

    var amountTitle: String {
        switch self {
        case .group:       "Amount Per Person"
        case .counterpart: "Request Amount"
        }
    }

    /// The confirm's title for `amount`, already formatted.
    func confirmTitle(amount: String) -> String {
        switch self {
        case .group:                      "Request \(amount) each?"
        case .counterpart(let firstName): "Request \(amount) from \(firstName)?"
        }
    }

    /// The confirm's subtitle; a DM's confirm has none.
    var confirmSubtitle: String? {
        switch self {
        case .group:       "You will receive and hold the money collected"
        case .counterpart: nil
        }
    }

    /// The body of the alert a `DENIED` create raises.
    var deniedBody: String {
        switch self {
        case .group:       "You can't request money in this group."
        case .counterpart: "You can't request money in this chat."
        }
    }

    /// The first word of a display name.
    private static func firstName(of name: String) -> String {
        name.split(separator: " ").first.map(String.init) ?? name
    }
}
