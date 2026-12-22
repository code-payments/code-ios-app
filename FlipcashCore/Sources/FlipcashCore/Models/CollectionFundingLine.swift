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
/// Matches `collection_funding.json`'s `display.funding_line`, `display.slot`, `display.short_by`,
/// `display.funding_spoken` and `display.short_spoken`. Amounts round half-up to the minor unit,
/// except the short note's, which rounds up.
public struct CollectionFundingLine: Hashable, Sendable {

    /// The rail's name on this platform, as "{rail} adds $5.00, the minimum" reads it.
    public static let railName = "Apple Pay"

    /// The funding line, zero to two strings, as "Uses $7.90 of your Dollars (no fee)" then
    /// "Apple Pay adds $5.00, the minimum"; empty when the paying currency covers the amount alone.
    public let lines: [String]

    /// What takes the slot when the rail is available.
    public let slot: CollectionFundingSlot

    /// How far short the balances fall, as "You’re $7.90 short"; `nil` when nothing is short, and
    /// when nothing is held, since the request's note then stays.
    public let shortBy: String?

    /// The funding line as one VoiceOver element, as "Uses 7 dollars 90 cents of your Dollars, no
    /// fee."; empty when ``lines`` is. Only US dollars are spelled out: another currency reads the
    /// line as shown, "~" said as "about " and "<" as "less than ".
    public let accessibilityLabel: String

    /// ``shortBy`` for VoiceOver, as "You’re 7 dollars 90 cents short."; `nil` when ``shortBy`` is.
    public let shortSpoken: String?

    public init(lines: [String], slot: CollectionFundingSlot, shortBy: String?, accessibilityLabel: String, shortSpoken: String? = nil) {
        self.lines = lines
        self.slot = slot
        self.shortBy = shortBy
        self.accessibilityLabel = accessibilityLabel
        self.shortSpoken = shortSpoken
    }

    /// The strings for `plan`, whose amounts are in `currency`.
    ///
    /// - Parameters:
    ///   - balances: the balances the plan was made from, for what each held before it.
    ///   - minimumTopUpMicros: the least the rail adds, as the plan was made with; a top-up of
    ///     exactly this reads "the minimum".
    ///   - dollars: the id of the Dollars currency.
    ///   - names: each currency's name by id; a currency missing from it is called by its id, and
    ///     Dollars by ``CollectionFundingDisplay/dollarsName``.
    public init(
        plan: CollectionFundingPlan,
        balances: [CollectionFundingBalance],
        minimumTopUpMicros: Int64,
        currency: CurrencyCode,
        dollars: String,
        names: [String: String]
    ) {
        func name(_ id: String) -> String {
            names[id] ?? (id == dollars ? CollectionFundingDisplay.dollarsName : id)
        }
        func money(_ micros: Int64) -> String {
            CollectionFundingDisplay.amountText(micros: micros, currency: currency)
        }

        let digits = currency.maximumFractionDigits
        let spellsOut = currency == .usd && digits == 2
        // What VoiceOver says for an amount: spelled out in US dollars, else the shown text.
        func said(_ micros: Int64) -> String {
            spellsOut ? Self.spokenMoney(cents: roundedMinorUnits(micros, minorDigits: digits)) : money(micros)
        }
        // A US fee's amount spelled out, as "about 10 cents"; `nil` for no fee.
        func saidFee(_ feeMicros: Int64) -> String? {
            switch CollectionFundingFeeKind(feeMicros: feeMicros, conversion: true, minorDigits: digits) {
            case .none, .zero: return nil
            case .underMinorUnit: return "less than 1 cent"
            case .exact(let minorUnits): return Self.spokenMoney(cents: minorUnits)
            case .approximate(let minorUnits): return "about " + Self.spokenMoney(cents: minorUnits)
            }
        }
        let toppedUp = plan.topUpMicros > 0
        let nothingHeld = plan.shortfallMicros == plan.amountMicros
        let held = Dictionary(balances.map { ($0.id, $0.fiatMicros) }, uniquingKeysWith: { first, _ in first })

        // The balances other than the paying one. A Dollars leg shows only what the balance gives,
        // since the top-up's part is the rail's line, and is used up only when it takes every held
        // micro. Any other balance is used up when what stays of it displays as zero.
        let used: [(name: String, micros: Int64, feeMicros: Int64, drained: Bool)] = plan.legs.compactMap { leg in
            guard leg.source != plan.payingCurrency else { return nil }
            let micros: Int64
            let drained: Bool
            if leg.source == dollars {
                micros = leg.dollarsSplit?.fromBalanceMicros ?? leg.soldMicros
                drained = micros == held[dollars, default: 0]
            } else {
                micros = leg.soldMicros
                let left = held[leg.source, default: 0] - micros
                drained = left >= 0 && roundedMinorUnits(left, minorDigits: digits) == 0
            }
            guard micros > 0 else { return nil }
            return (name(leg.source), micros, leg.feeMicros, drained)
        }

        var lines: [String] = []
        var spoken: [String] = []
        if used.count == 1, let only = used.first {
            let fee = Self.feeWords(feeMicros: only.feeMicros, plural: false, currency: currency)
            let all = toppedUp && only.drained
            let uses = all ? "Uses all your \(only.name)" : "Uses \(money(only.micros)) of your \(only.name)"
            lines.append("\(uses) (\(fee))")
            if spellsOut {
                let saidUses = all ? uses : "Uses \(said(only.micros)) of your \(only.name)"
                spoken.append("\(saidUses), \(saidFee(only.feeMicros).map { "fee of \($0)" } ?? "no fee").")
            } else {
                spoken.append(Self.sayingSymbols("\(uses), \(fee)."))
            }
        } else if used.count > 1 {
            let feeMicros = used.reduce(0) { $0 + $1.feeMicros }
            let fee = Self.feeWords(feeMicros: feeMicros, plural: true, currency: currency)
            let uses = "Uses \(used.count) other balances"
            lines.append("\(uses) (\(fee))")
            spoken.append(spellsOut
                ? "\(uses), \(saidFee(feeMicros).map { "\($0) in fees" } ?? "no fees")."
                : Self.sayingSymbols("\(uses), \(fee)."))
        }

        // Nothing held and the rail adds exactly the payment: the pay button says it all.
        if toppedUp && !(nothingHeld && plan.topUpMicros == plan.amountMicros) {
            let minimum = plan.topUpMicros == minimumTopUpMicros ? ", the minimum" : ""
            lines.append("\(Self.railName) adds \(money(plan.topUpMicros))\(minimum)")
            spoken.append("\(Self.railName) adds \(said(plan.topUpMicros))\(minimum).")
        }

        let shortBy: String?
        let shortSpoken: String?
        if toppedUp && !nothingHeld {
            let short = ceilMicros(plan.shortfallMicros, toMinorDigits: digits)
            shortBy = "You’re \(money(short)) short"
            shortSpoken = "You’re \(said(short)) short."
        } else {
            shortBy = nil
            shortSpoken = nil
        }

        self.init(
            lines: lines,
            slot: toppedUp ? .payButton : .swipeToPay,
            shortBy: shortBy,
            accessibilityLabel: spoken.joined(separator: " "),
            shortSpoken: shortSpoken
        )
    }

    // MARK: - Spoken -

    /// US cents spelled out for VoiceOver: "7 dollars 90 cents", "1 dollar", "51 cents",
    /// "1,250 dollars"; a zero part is dropped, and "0 cents" is said only for zero.
    public static func spokenMoney(cents: Int64) -> String {
        let dollars = cents / 100
        let rest = cents % 100
        var parts: [String] = []
        if dollars != 0 {
            parts.append(dollars == 1 ? "1 dollar" : "\(dollars.formatted(.number.locale(Locale(identifier: "en_US")))) dollars")
        }
        if rest != 0 {
            parts.append(rest == 1 ? "1 cent" : "\(rest) cents")
        }
        return parts.isEmpty ? "0 cents" : parts.joined(separator: " ")
    }

    /// Shown text as VoiceOver should say it when it isn't spelled out: "~" as "about " and "<" as
    /// "less than ".
    static func sayingSymbols(_ text: String) -> String {
        text.replacingOccurrences(of: "~", with: "about ").replacingOccurrences(of: "<", with: "less than ")
    }

    // MARK: - Currency Menu -

    /// What paying in a currency costs, for its row in the currency menu: "no fee", "~$0.51 fee", or
    /// "Apple Pay adds $7.90" when `plan`, made with that currency selected, needs a top-up.
    public static func menuCost(plan: CollectionFundingPlan, currency: CurrencyCode) -> String {
        guard plan.topUpMicros == 0 else {
            return "\(railName) adds \(CollectionFundingDisplay.amountText(micros: plan.topUpMicros, currency: currency))"
        }
        return feeWords(feeMicros: plan.totalFeeMicros, plural: false, currency: currency)
    }

    /// Each of `currencies`' ``menuCost(plan:currency:)``, by id, from a plan made with that currency
    /// selected. The other inputs are `planCollectionFunding`'s.
    public static func menuCosts(
        for currencies: [String],
        amountMicros: Int64,
        minimumTopUpMicros: Int64,
        dollars: String,
        balances: [CollectionFundingBalance],
        currency: CurrencyCode
    ) throws(CollectionFundingPlanError) -> [String: String] {
        var costs: [String: String] = [:]
        for id in currencies {
            let plan = try planCollectionFunding(
                amountMicros: amountMicros,
                minorDigits: currency.maximumFractionDigits,
                minimumTopUpMicros: minimumTopUpMicros,
                selected: id,
                lastPaid: nil,
                dollars: dollars,
                balances: balances
            )
            costs[id] = menuCost(plan: plan, currency: currency)
        }
        return costs
    }

    // MARK: - Fees -

    /// The fee inside a funding line's parentheses: "no fee", "<$0.01 fee", "$0.04 fee" or
    /// "~$0.51 fee"; with `plural`, "no fees" or "~$0.10 in fees". Funding-line legs all convert.
    static func feeWords(feeMicros: Int64, plural: Bool, currency: CurrencyCode) -> String {
        let kind = CollectionFundingFeeKind(feeMicros: feeMicros, conversion: true, minorDigits: currency.maximumFractionDigits)
        guard let fee = CollectionFundingDisplay.feeText(kind, currency: currency) else {
            return plural ? "no fees" : "no fee"
        }
        return plural ? "\(fee) in fees" : "\(fee) fee"
    }
}
