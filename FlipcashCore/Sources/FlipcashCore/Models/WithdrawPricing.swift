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
        guard let sale = curveSale(selling: quarks),
              let sold = (sale.grossUSDF.asDecimal() * 1_000_000).integer(.plain, as: UInt64.self),
              let delivered = (sale.netUSDF.asDecimal() * 1_000_000).integer(.down, as: UInt64.self) else {
            return nil
        }
        return WithdrawSalePrice(tokenQuarks: quarks, soldQuarks: sold, deliveredQuarks: delivered)
    }

    private func curveSale(selling quarks: UInt64) -> DiscreteBondingCurve.SellEstimation? {
        guard let supplyQuarks, quarks <= supplyQuarks,
              let tokens = Int(exactly: quarks),
              let supply = Int(exactly: supplyQuarks),
              let bps = Int(exactly: sellFeeBps), (0...10_000).contains(bps) else {
            return nil
        }
        return DiscreteBondingCurve().sell(tokenQuarks: tokens, feeBps: bps, supplyQuarks: supply)
    }

    /// What selling `quarks` is worth before the pool's fee, in USDF quarks, exact.
    private func exactWorth(selling quarks: UInt64) -> Decimal? {
        curveSale(selling: quarks).map { $0.grossUSDF.asDecimal() * 1_000_000 }
    }

    /// What selling `quarks` is worth before the pool's fee, in whole USDF quarks, floored.
    func worthQuarks(selling quarks: UInt64) -> UInt64? {
        exactWorth(selling: quarks)?.integer(.down, as: UInt64.self)
    }

    /// The sale of the fewest token quarks whose exact value before the fee reaches `target` USDF
    /// quarks, or nil when the whole balance doesn't. One token quark fewer is worth less than
    /// `target`.
    func smallestSale(worth target: UInt64) -> WithdrawSalePrice? {
        guard target > 0, let whole = exactWorth(selling: tokenQuarks), whole >= Decimal(target) else { return nil }
        // `short` never reaches `target`; `smallest` always does.
        var smallest = tokenQuarks
        var short: UInt64 = 0
        while smallest > short + 1 {
            let middle = short + (smallest - short) / 2
            guard let worth = exactWorth(selling: middle) else { return nil }
            if worth >= Decimal(target) {
                smallest = middle
            } else {
                short = middle
            }
        }
        return price(selling: smallest)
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
        /// What the leg takes from its balance, in USDF quarks. It is ``soldQuarks`` less the
        /// surplus on the last leg, so the legs' taken figures add up to the amount entered.
        public let takenQuarks: UInt64
        /// ``takenQuarks`` in display micros.
        public let takenMicros: Int64
        /// What Breakdown shows for the leg in whole minor units, or nil unless the plan is `ok`
        /// and the amount is whole minor units. The rows add up to the amount.
        public let breakdownMinorUnits: Int64?

        /// The leg's conversion fee in USDF quarks.
        public var feeQuarks: UInt64 { soldQuarks - deliveredQuarks }
        /// Whether some of the balance is left.
        public var partial: Bool { tokenQuarks < heldTokenQuarks }
    }

    /// The entered amount in display micros. It is the total taken from balances.
    public let amountMicros: Int64
    /// The entered amount in USDF quarks: the total taken from balances, conversion fees and the
    /// flat fee included.
    public let amountQuarks: UInt64
    /// The flat withdrawal fee in USDF quarks.
    public let withdrawalFeeQuarks: UInt64
    /// The most a withdrawal can take, in USDF quarks: what every usable balance is worth before
    /// any conversion fee.
    public let ceilingQuarks: UInt64
    /// The ceiling in whole minor units, rounded down: the most the entry hint offers.
    public let hintMinorUnits: Int64
    /// The smallest whole-minor-unit amount that isn't refused as below the minimum, or nil when
    /// none up to the hint is.
    public let minAmountMicros: Int64?
    /// ``amountMicros`` in whole minor units, or nil unless ``status`` is `ok` and the amount is a
    /// whole number of them.
    public let amountMinorUnits: Int64?
    /// ``sendQuarks`` in whole minor units, rounded half-up, or nil as ``amountMinorUnits`` is.
    public let sendMinorUnits: Int64?
    /// What the legs' fees come to in whole minor units: the amount less the send, so it is a
    /// remainder. Nil as ``amountMinorUnits`` is.
    public let conversionFeeMinorUnits: Int64?
    /// ``sendQuarks`` in display micros, or nil unless ``status`` is `ok`.
    public let sendMicros: Int64?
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

    /// What is signed and moved: the amount less the conversion fees.
    public var sendQuarks: UInt64 { amountQuarks - min(amountQuarks, conversionFeeQuarks) }

    /// What arrives in USDC quarks: the send less the flat fee, or nil when the fee isn't covered.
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
    /// The minor digits the currency shows, which set the smallest unit every minimum is measured in.
    public let minorDigits: Int
    /// The most a withdrawal can take, in USDF quarks: usable Dollars plus what every other usable
    /// balance is worth whole before its sell fee. The amount entered is the total taken, so the
    /// fees come out of it.
    public let ceilingQuarks: UInt64
    /// The planner ids of balances too small to use, sorted.
    public let excludedSources: [String]

    private let usableDollars: UInt64
    private let usable: [Balance]
    /// What selling everything delivers to Dollars after the sell fees. Money is empty when this
    /// doesn't cover the flat fee.
    private let ceilingDeliveredQuarks: UInt64

    /// The most candidates the minimum-amount search tries. It stops at the first one that isn't
    /// refused, which is the first or close to it unless fees dominate.
    private static let minimumSearchLimit: Int64 = 10_000

    /// - Parameter sources: Every balance but Dollars.
    /// - Parameter minorDigits: The currency's minor digits. The app leaves it out and reads them
    ///   from the currency; a vector names them per case, so no figure assumes two.
    public init(dollars: String, dollarsQuarks: UInt64, sources: [WithdrawSource], fee: TokenAmount, rate: Rate, minorDigits: Int? = nil) {
        let digits = minorDigits ?? rate.currency.maximumFractionDigits
        let unit = Decimal(microsPerMinorUnit(minorDigits: digits))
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
        self.minorDigits = digits
        self.usableDollars = usesDollars ? dollarsQuarks : 0
        self.usable = usable.sorted {
            ($0.whole.soldQuarks, $0.source.id) < ($1.whole.soldQuarks, $1.source.id)
        }
        self.ceilingQuarks = usable.reduce(usesDollars ? dollarsQuarks : 0) { $0 + $1.whole.soldQuarks }
        self.ceilingDeliveredQuarks = usable.reduce(usesDollars ? dollarsQuarks : 0) { $0 + $1.whole.deliveredQuarks }
        self.excludedSources = excluded.sorted()
    }

    /// The USDF quarks `amountMicros` of the display currency takes from balances in total,
    /// rounded half-up once, or nil when it can't be converted.
    public func amountQuarks(amountMicros: Int64) -> UInt64? {
        guard rate.fx > 0, amountMicros >= 0 else { return nil }
        return ExchangedFiat(
            nativeAmount: FiatAmount(value: Decimal(amountMicros) / 1_000_000, currency: rate.currency),
            rate: rate
        ).onChainAmount.quarks
    }

    /// How `amountMicros` is funded, or nil when it can't be converted.
    ///
    /// The amount entered is the total taken from balances, conversion fees included. Dollars go
    /// first, then the smallest balance. A balance the rest of the amount needs whole is sold
    /// whole; the last one sells the fewest tokens whose value before the fee covers what is left,
    /// and any surplus stays in Dollars.
    ///
    /// - Parameter allowsSmallSales: Whether to return the legs even when a sale is worth less than
    ///   one smallest unit. Such a plan can be drawn, never run.
    public func plan(amountMicros: Int64, allowsSmallSales: Bool = false) -> WithdrawPricedPlan? {
        guard let amount = amountQuarks(amountMicros: amountMicros),
              let ceilingMicros = ((Decimal(ceilingQuarks) + Decimal(string: "0.5")!) * rate.fx).integer(.up, as: Int64.self),
              let minimumMicros = minimumMicros,
              let hint = (Decimal(ceilingQuarks) * rate.fx / Decimal(unitMicros)).integer(.down, as: Int64.self) else {
            return nil
        }

        var status = WithdrawFundingPlan.Status.ok
        var failure: WithdrawFundingPlan.PreflightFailure?
        var rows: [Row] = []
        if amount > ceilingQuarks {
            status = .overCeiling
        } else {
            guard let sized = sizeRows(covering: amount) else { return nil }
            if isBelowMinimum(amountMicros: amountMicros, amount: amount, rows: sized) {
                status = .belowMinimum
            } else {
                rows = sized
                if !allowsSmallSales, let small = rows.first(where: { $0.conversion && !Self.isAtLeastOneUnit($0.sale.soldQuarks, at: rate, minorDigits: minorDigits) }) {
                    status = .preflightFailed
                    failure = .legBelowMinimum(
                        source: small.source,
                        soldMicros: displayMicros(small.sale.soldQuarks),
                        minimumMicros: unitMicros
                    )
                    rows = []
                }
            }
        }

        let isFunded = status == .ok
        let conversionFee = rows.reduce(0) { $0 + $1.sale.feeQuarks }
        let send = amount - min(amount, conversionFee)
        let unit = unitMicros
        // Minor units are pinned only for a funded plan and an amount that is whole minor units.
        let amountUnits: Int64? = isFunded && amountMicros % unit == 0 ? amountMicros / unit : nil
        let sendUnits = amountUnits == nil ? nil : Self.displayUnits(send, at: rate, minorDigits: minorDigits)
        return WithdrawPricedPlan(
            amountMicros: amountMicros,
            amountQuarks: amount,
            withdrawalFeeQuarks: fee.quarks,
            ceilingQuarks: ceilingQuarks,
            hintMinorUnits: hint,
            minAmountMicros: minAmountMicros(hint: hint, minimumMicros: minimumMicros),
            amountMinorUnits: amountUnits,
            sendMinorUnits: sendUnits,
            conversionFeeMinorUnits: amountUnits.flatMap { amountUnits in sendUnits.map { amountUnits - $0 } },
            sendMicros: isFunded ? displayMicros(send) : nil,
            heldDollarsQuarks: dollarsQuarks,
            // An amount rounds to at most the ceiling only while it is strictly below half a quark over.
            ceilingMicros: ceilingQuarks == 0 ? 0 : ceilingMicros - 1,
            minimumMicros: minimumMicros,
            moneyState: ceilingQuarks == 0 ? .zero : ceilingDeliveredQuarks <= fee.quarks ? .atOrBelowFee : .spendable,
            status: status,
            failure: failure,
            legs: legs(from: rows, amountUnits: amountUnits),
            excludedSources: excludedSources,
            grossMicros: isFunded ? displayMicros(rows.reduce(0) { $0 + $1.sale.soldQuarks }) : nil,
            conversionFeeMicros: isFunded ? displayMicros(conversionFee) : nil,
            receiveMicros: isFunded && send > fee.quarks ? displayMicros(send - fee.quarks) : nil
        )
    }

    /// The flat fee plus one smallest unit, in display micros. What the entry says is the least that
    /// can be withdrawn, compared with the amount as typed since the quarks it converts to can
    /// round to just below it.
    private var minimumMicros: Int64? {
        (Decimal(fee.quarks) * rate.fx + Decimal(unitMicros)).integer(.up, as: Int64.self)
    }

    /// Whether the amount is refused as too small to send after the conversion fees come out of it.
    private func isBelowMinimum(amountMicros: Int64, amount: UInt64, rows: [Row]) -> Bool {
        guard let minimumMicros else { return true }
        let conversionFee = rows.reduce(0) { $0 + $1.sale.feeQuarks }
        // The minimum is exact: rounding the flat fee up to a micro first would refuse an amount that
        // reaches the fee plus one unit once the conversion fees are counted at the rate.
        let owed = (Decimal(fee.quarks) + Decimal(conversionFee)) * rate.fx + Decimal(unitMicros)
        return Decimal(amountMicros) < owed || amount <= fee.quarks + conversionFee
    }

    /// The smallest whole-minor-unit amount, from the minimum up to the hint, that isn't refused as
    /// below the minimum, or nil when none is. A closed form misses it because the fees depend on
    /// which balances the amount sells, so each candidate is sized.
    private func minAmountMicros(hint: Int64, minimumMicros: Int64) -> Int64? {
        let unit = unitMicros
        let first = (minimumMicros + unit - 1) / unit
        guard first <= hint else { return nil }
        let last = min(hint, first + Self.minimumSearchLimit - 1)
        for units in first...last {
            let amountMicros = units * unit
            guard let amount = amountQuarks(amountMicros: amountMicros), amount <= ceilingQuarks,
                  let rows = sizeRows(covering: amount) else { continue }
            if !isBelowMinimum(amountMicros: amountMicros, amount: amount, rows: rows) { return amountMicros }
        }
        return nil
    }

    /// One balance's sale before display figures are drawn from it.
    private struct Row {
        let source: String
        let conversion: Bool
        let held: UInt64
        let balance: UInt64
        let sellFeeBps: Int64
        let sale: WithdrawSalePrice
        /// What the row takes from its balance: the sale before its fee, less any surplus.
        let taken: UInt64
    }

    /// Sizes the sales for `amount` USDF quarks taken in total, Dollars first. A balance worth no
    /// more than what is left is sold whole; otherwise the fewest tokens whose value before the fee
    /// reaches what is left are sold, and the surplus stays in Dollars.
    private func sizeRows(covering amount: UInt64) -> [Row]? {
        var need = amount
        var rows: [Row] = []
        if usableDollars > 0, need > 0 {
            let used = min(usableDollars, need)
            rows.append(Row(
                source: dollars, conversion: false, held: usableDollars, balance: usableDollars, sellFeeBps: 0,
                sale: WithdrawSalePrice(tokenQuarks: used, soldQuarks: used, deliveredQuarks: used), taken: used
            ))
            need -= used
        }
        for balance in usable where need > 0 {
            let sale: WithdrawSalePrice
            let taken: UInt64
            if balance.whole.soldQuarks <= need {
                sale = balance.whole
                taken = sale.soldQuarks
            } else {
                guard let smallest = balance.source.smallestSale(worth: need) else { return nil }
                sale = smallest
                taken = need
            }
            rows.append(Row(
                source: balance.source.id, conversion: true, held: balance.source.tokenQuarks,
                balance: balance.whole.soldQuarks, sellFeeBps: balance.source.sellFeeBps, sale: sale, taken: taken
            ))
            need -= taken
        }
        return need == 0 ? rows : nil
    }

    /// The legs as Breakdown shows them. Each row's minor units are the rounded running total of
    /// what is taken less the one before, so the rows add up to the amount; the last row takes
    /// whatever rounding leaves.
    private func legs(from rows: [Row], amountUnits: Int64?) -> [WithdrawPricedPlan.Leg] {
        var taken: UInt64 = 0
        var previousUnits: Int64 = 0
        return rows.enumerated().map { index, row in
            taken += row.taken
            var breakdown: Int64?
            if let amountUnits {
                let units = index == rows.count - 1 ? amountUnits : Self.displayUnits(taken, at: rate, minorDigits: minorDigits)
                breakdown = units - previousUnits
                previousUnits = units
            }
            return WithdrawPricedPlan.Leg(
                source: row.source,
                conversion: row.conversion,
                tokenQuarks: row.sale.tokenQuarks,
                heldTokenQuarks: row.held,
                balanceQuarks: row.balance,
                soldQuarks: row.sale.soldQuarks,
                deliveredQuarks: row.sale.deliveredQuarks,
                sellFeeBps: row.sellFeeBps,
                balanceMicros: displayMicros(row.balance),
                soldMicros: displayMicros(row.sale.soldQuarks),
                feeMicros: displayMicros(row.sale.feeQuarks),
                deliveredMicros: displayMicros(row.sale.deliveredQuarks),
                takenQuarks: row.taken,
                takenMicros: displayMicros(row.taken),
                breakdownMinorUnits: breakdown
            )
        }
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
    public static func displayUnits(_ usdfQuarks: UInt64, at rate: Rate, minorDigits: Int? = nil) -> Int64 {
        (Decimal(usdfQuarks) * rate.fx / unit(of: rate, minorDigits: minorDigits)).integer(.plain, as: Int64.self) ?? .max
    }

    /// Whether `usdfQuarks` is worth one smallest unit of `rate`'s currency before any rounding.
    static func isAtLeastOneUnit(_ usdfQuarks: UInt64, at rate: Rate, minorDigits: Int? = nil) -> Bool {
        Decimal(usdfQuarks) * rate.fx >= unit(of: rate, minorDigits: minorDigits)
    }

    private var unitMicros: Int64 { microsPerMinorUnit(minorDigits: minorDigits) }

    private static func unit(of rate: Rate, minorDigits: Int? = nil) -> Decimal {
        Decimal(microsPerMinorUnit(minorDigits: minorDigits ?? rate.currency.maximumFractionDigits))
    }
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
