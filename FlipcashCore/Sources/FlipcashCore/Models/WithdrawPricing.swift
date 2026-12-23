//
//  WithdrawPricing.swift
//  FlipcashCore
//

import Foundation

/// A currency a withdrawal can sell into Dollars, on the reserve it is priced with.
public struct WithdrawSource: Equatable, Sendable {
    /// The planner id, the mint in base58.
    public let id: String
    /// The token quarks held.
    public let tokenQuarks: UInt64
    /// The bonding curve's supply in token quarks, or nil when it isn't known.
    public let supplyQuarks: UInt64?
    /// The pool's sell fee in basis points.
    public let sellFeeBps: Int64

    public init(id: String, tokenQuarks: UInt64, supplyQuarks: UInt64?, sellFeeBps: Int64) {
        self.id = id
        self.tokenQuarks = tokenQuarks
        self.supplyQuarks = supplyQuarks
        self.sellFeeBps = sellFeeBps
    }

    /// What selling `quarks` pays at this reserve and fee, or nil when the curve can't price it.
    ///
    /// The delivered figure is floored once from the exact curve value less the fee, as the chain
    /// pays it. The sold figure is the exact curve value rounded half-up once.
    public func price(selling quarks: UInt64) -> WithdrawSalePrice? {
        guard let supplyQuarks, quarks <= supplyQuarks,
              let tokens = Int(exactly: quarks),
              let supply = Int(exactly: supplyQuarks),
              let bps = Int(exactly: sellFeeBps), (0...10_000).contains(bps),
              let sale = DiscreteBondingCurve().sell(tokenQuarks: tokens, feeBps: bps, supplyQuarks: supply),
              let sold = (sale.grossUSDF.asDecimal() * 1_000_000).integer(.plain, as: UInt64.self),
              let delivered = (sale.netUSDF.asDecimal() * 1_000_000).integer(.down, as: UInt64.self) else {
            return nil
        }
        return WithdrawSalePrice(tokenQuarks: quarks, soldQuarks: sold, deliveredQuarks: delivered)
    }

    /// The sale of the fewest token quarks that delivers at least `need` USDF quarks after the fee,
    /// or nil when the whole balance doesn't. One token quark fewer delivers less than `need`.
    public func smallestSale(delivering need: UInt64) -> WithdrawSalePrice? {
        guard var smallest = price(selling: tokenQuarks), smallest.deliveredQuarks >= need else { return nil }
        // `short` never delivers `need`; `smallest` always does.
        var short: UInt64 = 0
        while smallest.tokenQuarks > short + 1 {
            let middle = short + (smallest.tokenQuarks - short) / 2
            guard let sale = price(selling: middle) else { return nil }
            if sale.deliveredQuarks >= need {
                smallest = sale
            } else {
                short = middle
            }
        }
        return smallest
    }

    /// Whether selling exactly `quarks` still delivers at least `approved` USDF quarks from the
    /// balance held. When it doesn't, the withdrawal needs a sale nobody approved.
    public func covers(quarks: UInt64, delivering approved: UInt64) -> Bool {
        guard quarks <= tokenQuarks, let now = price(selling: quarks) else { return false }
        return now.deliveredQuarks >= approved
    }
}

/// What one sale into Dollars takes and pays, in token quarks and USDF quarks.
public struct WithdrawSalePrice: Equatable, Sendable {
    /// The token quarks the sale takes.
    public let tokenQuarks: UInt64
    /// What those tokens are worth before the pool's fee.
    public let soldQuarks: UInt64
    /// What reaches Dollars after the pool's fee.
    public let deliveredQuarks: UInt64
    /// The pool's fee: what was sold less what is delivered.
    public var feeQuarks: UInt64 { soldQuarks - deliveredQuarks }

    public init(tokenQuarks: UInt64, soldQuarks: UInt64, deliveredQuarks: UInt64) {
        self.tokenQuarks = tokenQuarks
        self.soldQuarks = soldQuarks
        self.deliveredQuarks = deliveredQuarks
    }
}

/// How a withdrawal is funded to the quark: which balances pay, the exact tokens each sale takes
/// and what it delivers. Micros are the same figures in the display currency.
public struct WithdrawPricedPlan: Equatable, Sendable {

    /// One balance's share of the withdrawal, in the order Breakdown lists them.
    public struct Leg: Equatable, Sendable {
        /// The planner id.
        public let source: String
        /// Whether the balance is sold into Dollars first. False only for Dollars.
        public let conversion: Bool
        /// The quarks taken from the balance: token quarks for a sale, USDF quarks for Dollars.
        public let tokenQuarks: UInt64
        /// The quarks the balance held when priced.
        public let heldTokenQuarks: UInt64
        /// What the whole balance is worth before any fee, in USDF quarks.
        public let balanceQuarks: UInt64
        /// What the leg takes before its fee, in USDF quarks.
        public let soldQuarks: UInt64
        /// What the leg adds to Dollars after its fee, in USDF quarks.
        public let deliveredQuarks: UInt64
        /// The pool's sell fee in basis points, 0 for Dollars.
        public let sellFeeBps: Int64
        /// ``balanceQuarks`` in display micros.
        public let balanceMicros: Int64
        /// ``soldQuarks`` in display micros.
        public let soldMicros: Int64
        /// The leg's conversion fee in display micros.
        public let feeMicros: Int64
        /// ``deliveredQuarks`` in display micros.
        public let deliveredMicros: Int64

        /// The leg's conversion fee in USDF quarks.
        public var feeQuarks: UInt64 { soldQuarks - deliveredQuarks }
        /// Whether some of the balance is left.
        public var partial: Bool { tokenQuarks < heldTokenQuarks }
    }

    /// The entered amount in display micros. It is what leaves Dollars, whatever the sales deliver.
    public let amountMicros: Int64
    /// The entered amount in USDF quarks, the flat fee included.
    public let sendQuarks: UInt64
    /// The flat withdrawal fee in USDF quarks.
    public let withdrawalFeeQuarks: UInt64
    /// The most a withdrawal can send, in USDF quarks.
    public let ceilingQuarks: UInt64
    /// The Dollars held when priced, in USDF quarks, including a balance too small to use.
    public let heldDollarsQuarks: UInt64
    /// The largest amount in display micros that ``ceilingQuarks`` covers.
    public let ceilingMicros: Int64
    /// The flat fee plus one smallest unit, in display micros. Smaller amounts are refused.
    public let minimumMicros: Int64
    /// What Money offers before any amount is entered.
    public let moneyState: WithdrawFundingPlan.MoneyState
    public let status: WithdrawFundingPlan.Status
    /// Why the plan can't run when ``status`` is `preflightFailed`, else nil.
    public let failure: WithdrawFundingPlan.PreflightFailure?
    /// The balances that pay, Dollars first, then smallest first. Empty unless ``status`` is `ok`.
    public let legs: [Leg]
    /// The planner ids of balances too small to use, sorted.
    public let excludedSources: [String]
    /// Everything the legs take, in display micros, or nil unless ``status`` is `ok`.
    public let grossMicros: Int64?
    /// The legs' conversion fees, in display micros, or nil unless ``status`` is `ok`.
    public let conversionFeeMicros: Int64?
    /// ``netQuarks`` in display micros, or nil unless ``status`` is `ok`.
    public let receiveMicros: Int64?

    /// The review card to show, or nil unless ``status`` is `ok`.
    public var card: WithdrawFundingPlan.Card? {
        guard status == .ok else { return nil }
        return legs.contains(where: \.conversion) ? .mixed : .dollarsOnly
    }

    /// What arrives in USDC quarks: the amount less the flat fee, or nil when the fee isn't covered.
    public var netQuarks: UInt64? {
        sendQuarks > withdrawalFeeQuarks ? sendQuarks - withdrawalFeeQuarks : nil
    }

    /// The legs' conversion fees, in USDF quarks.
    public var conversionFeeQuarks: UInt64 { legs.reduce(0) { $0 + $1.feeQuarks } }

    /// What the legs deliver beyond ``sendQuarks``. It stays in Dollars.
    public var surplusQuarks: UInt64 {
        let delivered = legs.reduce(0) { $0 + $1.deliveredQuarks }
        return delivered > sendQuarks ? delivered - sendQuarks : 0
    }
}

/// Prices withdrawals from one set of balances, so the ceiling on amount entry is the ceiling the
/// review and the swipe are held to.
///
/// The shared cases are `pricing_cases` in `test-vectors/withdraw_v2.json`.
public struct WithdrawPricing: Equatable, Sendable {

    private struct Balance: Equatable, Sendable {
        let source: WithdrawSource
        let whole: WithdrawSalePrice
    }

    /// The planner id of the Dollars balance.
    public let dollars: String
    /// The Dollars held, in USDF quarks.
    public let dollarsQuarks: UInt64
    /// The flat withdrawal fee.
    public let fee: TokenAmount
    /// The display currency's rate.
    public let rate: Rate
    /// The most a withdrawal can send, in USDF quarks: usable Dollars plus what selling every other
    /// usable balance whole delivers.
    public let ceilingQuarks: UInt64
    /// The planner ids of balances too small to use, sorted.
    public let excludedSources: [String]

    private let usableDollars: UInt64
    private let usable: [Balance]

    /// - Parameter sources: Every balance but Dollars.
    public init(dollars: String, dollarsQuarks: UInt64, sources: [WithdrawSource], fee: TokenAmount, rate: Rate) {
        let unit = Self.unit(of: rate)
        var excluded: [String] = []
        var usable: [Balance] = []
        for source in sources where source.tokenQuarks > 0 {
            // A sale below the smallest unit is one no swap accepts, so its balance can't count.
            if let whole = source.price(selling: source.tokenQuarks), Decimal(whole.soldQuarks) * rate.fx >= unit {
                usable.append(Balance(source: source, whole: whole))
            } else {
                excluded.append(source.id)
            }
        }
        // Dollars aren't sold, so they count from half a unit, where they stop showing as zero.
        let usesDollars = Decimal(dollarsQuarks) * rate.fx * 2 >= unit
        if !usesDollars, dollarsQuarks > 0 { excluded.append(dollars) }

        self.dollars = dollars
        self.dollarsQuarks = dollarsQuarks
        self.fee = fee
        self.rate = rate
        self.usableDollars = usesDollars ? dollarsQuarks : 0
        self.usable = usable.sorted {
            ($0.whole.soldQuarks, $0.source.id) < ($1.whole.soldQuarks, $1.source.id)
        }
        self.ceilingQuarks = usable.reduce(usesDollars ? dollarsQuarks : 0) { $0 + $1.whole.deliveredQuarks }
        self.excludedSources = excluded.sorted()
    }

    /// The USDF quarks `amountMicros` of the display currency takes from Dollars, rounded half-up
    /// once as the signed amount is, or nil when it can't be converted.
    public func sendQuarks(amountMicros: Int64) -> UInt64? {
        guard rate.fx > 0, amountMicros >= 0 else { return nil }
        return ExchangedFiat(
            nativeAmount: FiatAmount(value: Decimal(amountMicros) / 1_000_000, currency: rate.currency),
            rate: rate
        ).onChainAmount.quarks
    }

    /// How `amountMicros` is funded, or nil when it can't be converted.
    ///
    /// Dollars go first, then the smallest balance. A balance the rest of the amount needs whole is
    /// sold whole; the last one sells the fewest tokens that cover what is left after its fee.
    ///
    /// - Parameter allowsSmallSales: Whether to return the legs even when a sale is worth less than
    ///   one smallest unit. Such a plan can be drawn, never run.
    public func plan(amountMicros: Int64, allowsSmallSales: Bool = false) -> WithdrawPricedPlan? {
        guard let send = sendQuarks(amountMicros: amountMicros),
              let ceilingMicros = ((Decimal(ceilingQuarks) + Decimal(string: "0.5")!) * rate.fx).integer(.up, as: Int64.self) else {
            return nil
        }
        // What the entry says is the least that can be withdrawn. The entered amount is compared
        // with it as typed, since the quarks it converts to can round to just below it.
        guard let minimumMicros = (Decimal(fee.quarks) * rate.fx + Self.unit(of: rate)).integer(.up, as: Int64.self) else {
            return nil
        }

        var status = WithdrawFundingPlan.Status.ok
        var failure: WithdrawFundingPlan.PreflightFailure?
        var legs: [WithdrawPricedPlan.Leg] = []
        if send > ceilingQuarks {
            status = .overCeiling
        } else if amountMicros < minimumMicros || send <= fee.quarks {
            status = .belowMinimum
        } else {
            guard let funded = self.legs(covering: send) else { return nil }
            legs = funded
            if !allowsSmallSales, let small = legs.first(where: { $0.conversion && !Self.isAtLeastOneUnit($0.soldQuarks, at: rate) }) {
                status = .preflightFailed
                failure = .legBelowMinimum(
                    source: small.source,
                    soldMicros: small.soldMicros,
                    minimumMicros: Self.unitMicros(of: rate)
                )
                legs = []
            }
        }

        let isFunded = status == .ok
        return WithdrawPricedPlan(
            amountMicros: amountMicros,
            sendQuarks: send,
            withdrawalFeeQuarks: fee.quarks,
            ceilingQuarks: ceilingQuarks,
            heldDollarsQuarks: dollarsQuarks,
            // An amount rounds to at most the ceiling only while it is strictly below half a quark over.
            ceilingMicros: ceilingQuarks == 0 ? 0 : ceilingMicros - 1,
            minimumMicros: minimumMicros,
            moneyState: ceilingQuarks == 0 ? .zero : ceilingQuarks <= fee.quarks ? .atOrBelowFee : .spendable,
            status: status,
            failure: failure,
            legs: legs,
            excludedSources: excludedSources,
            grossMicros: isFunded ? displayMicros(legs.reduce(0) { $0 + $1.soldQuarks }) : nil,
            conversionFeeMicros: isFunded ? displayMicros(legs.reduce(0) { $0 + $1.feeQuarks }) : nil,
            receiveMicros: isFunded && send > fee.quarks ? displayMicros(send - fee.quarks) : nil
        )
    }

    private func legs(covering send: UInt64) -> [WithdrawPricedPlan.Leg]? {
        var need = send
        var legs: [WithdrawPricedPlan.Leg] = []
        if usableDollars > 0, need > 0 {
            let used = min(usableDollars, need)
            legs.append(leg(
                source: dollars, conversion: false, held: usableDollars, balance: usableDollars, sellFeeBps: 0,
                sale: WithdrawSalePrice(tokenQuarks: used, soldQuarks: used, deliveredQuarks: used)
            ))
            need -= used
        }
        for balance in usable where need > 0 {
            let sale: WithdrawSalePrice
            if balance.whole.deliveredQuarks <= need {
                sale = balance.whole
            } else {
                guard let smallest = balance.source.smallestSale(delivering: need) else { return nil }
                sale = smallest
            }
            legs.append(leg(
                source: balance.source.id, conversion: true, held: balance.source.tokenQuarks,
                balance: balance.whole.soldQuarks, sellFeeBps: balance.source.sellFeeBps, sale: sale
            ))
            need -= min(need, sale.deliveredQuarks)
        }
        return need == 0 ? legs : nil
    }

    private func leg(
        source: String, conversion: Bool, held: UInt64, balance: UInt64, sellFeeBps: Int64, sale: WithdrawSalePrice
    ) -> WithdrawPricedPlan.Leg {
        WithdrawPricedPlan.Leg(
            source: source,
            conversion: conversion,
            tokenQuarks: sale.tokenQuarks,
            heldTokenQuarks: held,
            balanceQuarks: balance,
            soldQuarks: sale.soldQuarks,
            deliveredQuarks: sale.deliveredQuarks,
            sellFeeBps: sellFeeBps,
            balanceMicros: displayMicros(balance),
            soldMicros: displayMicros(sale.soldQuarks),
            feeMicros: displayMicros(sale.feeQuarks),
            deliveredMicros: displayMicros(sale.deliveredQuarks)
        )
    }

    private func displayMicros(_ usdfQuarks: UInt64) -> Int64 {
        Self.displayMicros(usdfQuarks, at: rate)
    }

    /// `usdfQuarks` in micros of `rate`'s currency, rounded half-up once.
    public static func displayMicros(_ usdfQuarks: UInt64, at rate: Rate) -> Int64 {
        (displayAmount(usdfQuarks, at: rate).value * 1_000_000).integer(.plain, as: Int64.self) ?? .max
    }

    /// `usdfQuarks` in `rate`'s currency, exact.
    public static func displayAmount(_ usdfQuarks: UInt64, at rate: Rate) -> FiatAmount {
        FiatAmount.usd(TokenAmount(quarks: usdfQuarks, mint: .usdf).decimalValue).converting(to: rate)
    }

    /// `usdfQuarks` in whole smallest units of `rate`'s currency, rounded half-up once from the
    /// exact value.
    public static func displayUnits(_ usdfQuarks: UInt64, at rate: Rate) -> Int64 {
        (Decimal(usdfQuarks) * rate.fx / unit(of: rate)).integer(.plain, as: Int64.self) ?? .max
    }

    /// Whether `usdfQuarks` is worth one smallest unit of `rate`'s currency before any rounding.
    static func isAtLeastOneUnit(_ usdfQuarks: UInt64, at rate: Rate) -> Bool {
        Decimal(usdfQuarks) * rate.fx >= unit(of: rate)
    }

    private static func unitMicros(of rate: Rate) -> Int64 {
        microsPerMinorUnit(minorDigits: rate.currency.maximumFractionDigits)
    }

    private static func unit(of rate: Rate) -> Decimal { Decimal(unitMicros(of: rate)) }
}

private extension Decimal {
    /// The value rounded to a whole number in `mode`, or nil when `Integer` can't hold it.
    func integer<Integer: FixedWidthInteger>(_ mode: NSDecimalNumber.RoundingMode, as type: Integer.Type) -> Integer? {
        guard isFinite else { return nil }
        var value = self
        var rounded = Decimal()
        NSDecimalRound(&rounded, &value, 0, mode)
        return Integer(NSDecimalNumber(decimal: rounded).stringValue)
    }
}
