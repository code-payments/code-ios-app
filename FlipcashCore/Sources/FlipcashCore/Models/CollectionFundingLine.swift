//
//  CollectionFundingLine.swift
//  FlipcashCore
//

import Foundation

/// What fills the Pay tray's slot when the pay rail is available, as each `collection_funding.json`
/// case's `display.slot` names it.
///
/// The tray's own slot (`PaymentRequestPayTraySlot` in the app) adds the cases the vectors don't
/// draw: Add Money when no rail is available, Pay Another Way over the limit, and Try Again while a
/// top-up is pending.
public enum CollectionFundingSlot: String, Hashable, Sendable, Decodable {

    /// The balances cover the amount, so the viewer swipes to pay.
    case swipeToPay = "swipe_to_pay"

    /// A top-up is needed, so the platform pay button takes the slot and its sheet confirms.
    case payButton = "pay_button"
}

/// The en-US strings the Pay tray draws under the amount for a funding plan: the funding line, the
/// slot, and the red short note.
///
/// Matches `collection_funding.json`'s `display.funding_line`, `display.slot` and
/// `display.short_by`.
public struct CollectionFundingLine: Hashable, Sendable {

    /// The rail's name on this platform, as "{rail} adds $5.00, the minimum" reads it.
    public static let railName = "Apple Pay"

    /// The funding line, zero to two strings, as "Uses $7.90 of your Dollars (no fee)" then
    /// "Apple Pay adds $5.00, the minimum"; empty when the paying currency covers the amount alone.
    public let lines: [String]

    /// What takes the slot when the rail is available.
    public let slot: CollectionFundingSlot

    /// How far short the balances fall, as "You’re $7.90 short"; `nil` when nothing is short.
    public let shortBy: String?

    /// The funding line as one VoiceOver element, as "Uses 7 dollars 90 cents of your Dollars, no
    /// fee."; empty when ``lines`` is.
    public let accessibilityLabel: String

    public init(lines: [String], slot: CollectionFundingSlot, shortBy: String?, accessibilityLabel: String) {
        self.lines = lines
        self.slot = slot
        self.shortBy = shortBy
        self.accessibilityLabel = accessibilityLabel
    }

    /// The strings for `plan`, whose amounts are in `currency`.
    ///
    /// - Parameters:
    ///   - dollars: the id of the Dollars currency.
    ///   - names: each currency's name by id; a currency missing from it is called by its id, and
    ///     Dollars by ``CollectionFundingDisplay/dollarsName``.
    public init(plan: CollectionFundingPlan, currency: CurrencyCode, dollars: String, names: [String: String]) {
        // Interface stub: slice 4 builds the line grammar and the short note against the vectors.
        self.init(
            lines: [],
            slot: plan.topUpMicros > 0 ? .payButton : .swipeToPay,
            shortBy: nil,
            accessibilityLabel: ""
        )
    }
}
