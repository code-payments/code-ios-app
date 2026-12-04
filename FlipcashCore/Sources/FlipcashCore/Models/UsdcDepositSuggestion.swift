//
//  UsdcDepositSuggestion.swift
//  FlipcashCore
//

import Foundation

/// How much USDC a payer who can't cover a collection payment is asked to deposit, and the figures
/// the Select Payment Method sheet and the Deposit USDC card draw for it.
///
/// Pinned by `test-vectors/deposit_suggestion.json`; Android's `suggestUsdcDeposit` computes the
/// same values. Request-currency values are fiat micros; `usdcMicros` is USDC's own base unit.
public struct UsdcDepositSuggestion: Equatable, Sendable {

    /// The face value of every non-dust balance, floored to the request currency's minor unit.
    public let haveMinor: Int64

    /// The request amount less `haveMinor`, at least zero, in minor units.
    public let addMinor: Int64

    /// What the plan loses to sell fees on top of `addMinor`, in minor units.
    public let conversionFeesMinor: Int64

    /// The allowance for community-currency price moves, in request-currency micros: a whole
    /// number of minor units, zero when the plan sells no community currency.
    public let priceBufferMicros: Int64

    /// The USDC to deposit, in USDC micros: a whole number of cents.
    public let usdcMicros: Int64

    /// Whether the plan, before the deposit, sells any currency other than Dollars.
    public let sellsCommunityCurrency: Bool

    /// Whether the exchange-rate buffer was added, as for every request not in USD.
    public let fxBufferApplied: Bool

    /// Whether the card asks for exactly what the request needs rather than a buffered suggestion.
    public var isExact: Bool { !fxBufferApplied && priceBufferMicros == 0 }

    /// The added share of a non-USD deposit that covers exchange-rate moves (Q1), in basis points.
    public static let fxBufferBps: Int64 = 10

    /// The share of the community currencies sold that covers price moves (Q2), in basis points.
    public static let priceBufferBps: Int64 = 100
}

/// Input `suggestUsdcDeposit` refuses.
public enum UsdcDepositSuggestionError: Error, Equatable, Sendable {
    case plan(CollectionFundingPlanError)
    case unpayableAmount(Int64)
    case invalidRate(Decimal)
}

/// The USDC deposit that lets `balances` pay a collection of `amountMicros` in `currency`, or `nil`
/// when the balances already cover it.
///
/// Runs the collection planner with no minimum top-up. The suggestion is the shortfall ceiled to
/// the minor unit, plus 1% of what the plan sells of community currencies before any deposit, ceiled
/// to the minor unit. A request in USD deposits that amount as USDC; any other currency divides it
/// by `usdRate` (request-currency units per 1 USD), adds 0.1%, and ceils to the cent.
///
/// Rounding boundary: every buffer and the USDC amount ceil on exact integers, so an amount that
/// lands on a whole cent stays there; the planner's own half-up rounding is unchanged.
public func suggestUsdcDeposit(
    amountMicros: Int64,
    currency: CurrencyCode,
    usdRate: Decimal,
    selected: String?,
    lastPaid: String?,
    dollars: String,
    balances: [CollectionFundingBalance]
) throws(UsdcDepositSuggestionError) -> UsdcDepositSuggestion? {
    let minorDigits = currency.maximumFractionDigits
    let plan: CollectionFundingPlan
    do {
        plan = try planCollectionFunding(
            amountMicros: amountMicros,
            minorDigits: minorDigits,
            minimumTopUpMicros: 0,
            selected: selected,
            lastPaid: lastPaid,
            dollars: dollars,
            balances: balances
        )
    } catch {
        throw .plan(error)
    }
    guard plan.shortfallMicros > 0 else { return nil }

    let unit = microsPerMinorUnit(minorDigits: minorDigits)
    guard amountMicros % unit == 0 else { throw .unpayableAmount(amountMicros) }
    guard let rate = Rational(usdRate), rate.numerator > 0 else { throw .invalidRate(usdRate) }
    let isUSD = currency == .usd
    if isUSD, rate.numerator != rate.denominator { throw .invalidRate(usdRate) }

    let live = balances.filter { !isDust($0.fiatMicros, minorUnitMicros: unit) }
    let haveMinor = live.reduce(Int64(0)) { $0 + $1.fiatMicros } / unit
    let topUpMinor = ceilDiv(Int128(plan.shortfallMicros), Int128(unit))
    let addMinor = max(amountMicros / unit - haveMinor, 0)

    // The price buffer's base is the sale before the deposit lands: after it, the plan sells less.
    let community = fundingLegs(amountMicros: amountMicros, balances: live, paying: plan.payingCurrency, dollars: dollars)
        .filter { $0.source != dollars }
    let priceBase = community.reduce(Int64(0)) { $0 + $1.soldMicros }
    let priceBuffer = ceilDiv(
        Int128(priceBase) * Int128(UsdcDepositSuggestion.priceBufferBps),
        10_000 * Int128(unit)
    ) * Int128(unit)
    let local = Int128(topUpMinor) * Int128(unit) + priceBuffer

    let usdcCent: Int128 = 10_000
    let usdc: Int128
    if isUSD {
        usdc = ceilDiv(local, usdcCent) * usdcCent
    } else {
        usdc = ceilDiv(
            local * rate.denominator * (10_000 + Int128(UsdcDepositSuggestion.fxBufferBps)),
            rate.numerator * 10_000 * usdcCent
        ) * usdcCent
    }

    return UsdcDepositSuggestion(
        haveMinor: haveMinor,
        addMinor: addMinor,
        conversionFeesMinor: Int64(topUpMinor) - addMinor,
        priceBufferMicros: Int64(priceBuffer),
        usdcMicros: Int64(usdc),
        sellsCommunityCurrency: !community.isEmpty,
        fxBufferApplied: !isUSD
    )
}

extension UsdcDepositSuggestion {

    /// `usdcMicros` restated in the request currency at `usdRate`, rounded half-up to the micro: what
    /// a landed deposit adds to Dollars when the planner runs again.
    public static func landedMicros(usdcMicros: Int64, usdRate: Decimal) -> Int64? {
        guard let rate = Rational(usdRate) else { return nil }
        let scaled = Int128(usdcMicros) * rate.numerator
        let (quotient, remainder) = scaled.quotientAndRemainder(dividingBy: rate.denominator)
        return Int64(quotient + (2 * remainder >= rate.denominator ? 1 : 0))
    }

    /// `usdcMicros` restated in the request currency at `usdRate`, rounded half-even to the minor
    /// unit: the amount the "You deposited" bill draws.
    public static func depositedMinor(usdcMicros: Int64, usdRate: Decimal, currency: CurrencyCode) -> Int64? {
        guard let rate = Rational(usdRate) else { return nil }
        let unit = Int128(microsPerMinorUnit(minorDigits: currency.maximumFractionDigits))
        let numerator = Int128(usdcMicros) * rate.numerator
        let denominator = rate.denominator * unit
        let (quotient, remainder) = numerator.quotientAndRemainder(dividingBy: denominator)
        let twice = 2 * remainder
        let roundsUp = twice > denominator || (twice == denominator && quotient % 2 == 1)
        return Int64(quotient + (roundsUp ? 1 : 0))
    }
}

// MARK: - Display -

extension UsdcDepositSuggestion {

    /// The Deposit USDC card's label: "Needed to pay this request" when no buffer applies,
    /// "Suggested deposit" otherwise.
    public var cardLabel: String {
        isExact ? "Needed to pay this request" : "Suggested deposit"
    }

    /// The Deposit USDC card's amount, as "$4.08 USDC".
    public var cardAmount: String {
        "\(CollectionFundingDisplay.amountText(micros: usdcMicros, currency: .usd)) USDC"
    }

    /// The card's breakdown of the buffer and fees in the request currency, shown only when the plan
    /// sells a community currency.
    public func includesLine(currency: CurrencyCode) -> String? {
        guard sellsCommunityCurrency else { return nil }
        let buffer = CollectionFundingDisplay.amountText(micros: priceBufferMicros, currency: currency)
        guard conversionFeesMinor > 0 else {
            return "Includes \(buffer) for potential price changes"
        }
        let fees = Self.minorText(conversionFeesMinor, currency: currency)
        return "Includes \(fees) for conversion fees and \(buffer) for potential price changes"
    }

    /// The Select Payment Method sheet's line above its rows; `nil` when the payer holds nothing.
    public func balanceLine(currency: CurrencyCode) -> String? {
        guard haveMinor > 0 else { return nil }
        let have = Self.minorText(haveMinor, currency: currency)
        let add = Self.minorText(addMinor, currency: currency)
        let fees = Self.minorText(conversionFeesMinor, currency: currency)
        if conversionFeesMinor == 0 {
            return "You have \(have). Add \(add) to pay."
        }
        if addMinor == 0 {
            return "You have \(have). Add \(fees) of conversion fees to pay."
        }
        return "You have \(have). Add \(add) plus \(fees) of conversion fees to pay."
    }

    private static func minorText(_ minor: Int64, currency: CurrencyCode) -> String {
        CollectionFundingDisplay.amountText(
            micros: minor * microsPerMinorUnit(minorDigits: currency.maximumFractionDigits),
            currency: currency
        )
    }
}

// MARK: - Exact Arithmetic -

/// A positive decimal as an exact fraction.
private struct Rational {
    let numerator: Int128
    let denominator: Int128

    /// Digits a rate may carry in all, so the suggestion's products stay inside `Int128`.
    /// `Decimal(Double)` gives at most 17 significant digits plus leading fraction zeros.
    private static let maxDigits = 24

    /// `nil` when `value` isn't positive or carries more than `maxDigits` digits.
    init?(_ value: Decimal) {
        guard value > 0, value.isFinite else { return nil }
        // `Decimal.description` is locale-independent: plain digits and at most one ".".
        let text = value.description
        let parts = text.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }
        let whole = parts[0]
        let fraction = parts.count == 2 ? parts[1] : ""
        guard whole.count + fraction.count <= Self.maxDigits,
              (whole + fraction).allSatisfy({ $0.isASCII && $0.isNumber }) else { return nil }
        var numerator: Int128 = 0
        for digit in whole + fraction {
            numerator = numerator * 10 + Int128(digit.asciiValue! - 48)
        }
        var denominator: Int128 = 1
        for _ in 0..<fraction.count { denominator *= 10 }
        let divisor = gcd(numerator, denominator)
        self.numerator = numerator / divisor
        self.denominator = denominator / divisor
    }
}

private func gcd(_ a: Int128, _ b: Int128) -> Int128 {
    var (a, b) = (a, b)
    while b != 0 { (a, b) = (b, a % b) }
    return a
}

/// `⌈numerator / denominator⌉` for a non-negative numerator and positive denominator.
private func ceilDiv(_ numerator: Int128, _ denominator: Int128) -> Int128 {
    (numerator + denominator - 1) / denominator
}
