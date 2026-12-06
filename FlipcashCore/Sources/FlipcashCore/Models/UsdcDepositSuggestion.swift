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
public struct UsdcDepositSuggestion: Hashable, Sendable {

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
}

/// Why `suggestUsdcDeposit` can give no figure.
public enum UsdcDepositUnavailable: String, Equatable, Sendable {

    /// The rate isn't finite and above zero, or USD carries a rate other than one.
    case rate

    /// The request amount is negative.
    case amount

    /// A product passed signed 128 bits or a result passed signed 64.
    case range
}

/// What `suggestUsdcDeposit` finds for a collection payment.
public enum UsdcDepositQuote: Equatable, Sendable {

    /// The balances already cover the request.
    case covered

    /// The deposit that lets the balances pay it.
    case suggested(UsdcDepositSuggestion)

    /// No figure can be given.
    case unavailable(UsdcDepositUnavailable)
}

/// The USDC deposit that lets `balances` pay a collection of `amountMicros` in `currency`.
///
/// Runs the collection planner with no minimum top-up. The suggestion is the shortfall ceiled to
/// the minor unit, plus 1% of what the plan sells of community currencies before any deposit, ceiled
/// to the minor unit. A request in USD deposits that amount as USDC; any other currency divides it
/// by `usdRate` (the wire double, request-currency units per 1 USD), adds 0.1%, and ceils to the cent.
///
/// Rounding boundary: every buffer and the USDC amount ceil on exact integers, so an amount that
/// lands on a whole cent stays there; the planner's own half-up rounding is unchanged. Every product
/// is checked inside signed 128 bits; one that overflows, or a result past signed 64, is `.unavailable`.
public func suggestUsdcDeposit(
    amountMicros: Int64,
    currency: CurrencyCode,
    usdRate: Double,
    selected: String?,
    lastPaid: String?,
    dollars: String,
    balances: [CollectionFundingBalance]
) throws(UsdcDepositSuggestionError) -> UsdcDepositQuote {
    guard amountMicros >= 0 else { return .unavailable(.amount) }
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
    guard plan.shortfallMicros > 0 else { return .covered }

    let unit = microsPerMinorUnit(minorDigits: minorDigits)
    guard amountMicros % unit == 0 else { throw .unpayableAmount(amountMicros) }
    guard let rate = UsdRate(exchangeRate: usdRate) else { return .unavailable(.rate) }
    let isUSD = currency == .usd
    if isUSD, rate != .one { return .unavailable(.rate) }

    let live = balances.filter { !isDust($0.fiatMicros, minorUnitMicros: unit) }
    var liveMicros: Int128 = 0
    for balance in live {
        guard let next = checkedAdd(liveMicros, Int128(balance.fiatMicros)) else { return .unavailable(.range) }
        liveMicros = next
    }
    let haveMinor = liveMicros / Int128(unit)
    let topUpMinor = ceilDiv(Int128(plan.shortfallMicros), Int128(unit))
    let addMinor = max(Int128(amountMicros / unit) - haveMinor, 0)

    // The price buffer's base is the sale before the deposit lands: after it, the plan sells less.
    let community = fundingLegs(amountMicros: amountMicros, balances: live, paying: plan.payingCurrency, dollars: dollars)
        .filter { $0.source != dollars }
    let priceBase = community.reduce(Int128(0)) { $0 + Int128($1.soldMicros) }
    guard let bufferNumerator = checkedMul(priceBase, Int128(UsdcDepositSuggestion.priceBufferBps)),
          let priceBuffer = checkedMul(ceilDiv(bufferNumerator, 10_000 * Int128(unit)), Int128(unit)),
          let topUpMicros = checkedMul(topUpMinor, Int128(unit)),
          let local = checkedAdd(topUpMicros, priceBuffer) else { return .unavailable(.range) }

    let usdcCent: Int128 = 10_000
    let usdc: Int128
    if isUSD {
        guard let cents = checkedMul(ceilDiv(local, usdcCent), usdcCent) else { return .unavailable(.range) }
        usdc = cents
    } else {
        let buffered = 10_000 + Int128(UsdcDepositSuggestion.fxBufferBps)
        guard let scaled = checkedMul(local, rate.denominator).flatMap({ checkedMul($0, buffered) }),
              let divisor = checkedMul(rate.numerator, 10_000 * usdcCent),
              let cents = checkedMul(ceilDiv(scaled, divisor), usdcCent) else { return .unavailable(.range) }
        usdc = cents
    }

    guard let haveMinor = Int64(exactly: haveMinor),
          let addMinor = Int64(exactly: addMinor),
          let fees = Int64(exactly: topUpMinor - Int128(addMinor)),
          let priceBufferMicros = Int64(exactly: priceBuffer),
          let usdcMicros = Int64(exactly: usdc) else { return .unavailable(.range) }

    return .suggested(UsdcDepositSuggestion(
        haveMinor: haveMinor,
        addMinor: addMinor,
        conversionFeesMinor: fees,
        priceBufferMicros: priceBufferMicros,
        usdcMicros: usdcMicros,
        sellsCommunityCurrency: !community.isEmpty,
        fxBufferApplied: !isUSD
    ))
}

extension UsdcDepositSuggestion {

    /// `usdcMicros` restated in the request currency at `usdRate` (the wire double), rounded half-up
    /// to the micro: what a landed deposit adds to Dollars when the planner runs again. `nil` when the
    /// rate is unusable or the result passes signed 64 bits.
    public static func landedMicros(usdcMicros: Int64, usdRate: Double) -> Int64? {
        guard let rate = UsdRate(exchangeRate: usdRate),
              let scaled = checkedMul(Int128(usdcMicros), rate.numerator) else { return nil }
        let (quotient, remainder) = scaled.quotientAndRemainder(dividingBy: rate.denominator)
        guard let twice = checkedMul(remainder, 2) else { return nil }
        return Int64(exactly: quotient + (twice >= rate.denominator ? 1 : 0))
    }

    /// `usdcMicros` restated in the request currency at `usdRate` (the wire double), rounded half-even
    /// to the minor unit: the amount the "You deposited" bill draws. `nil` when the rate is unusable
    /// or the result passes signed 64 bits.
    public static func depositedMinor(usdcMicros: Int64, usdRate: Double, currency: CurrencyCode) -> Int64? {
        guard let rate = UsdRate(exchangeRate: usdRate),
              let numerator = checkedMul(Int128(usdcMicros), rate.numerator),
              let denominator = checkedMul(rate.denominator, Int128(microsPerMinorUnit(minorDigits: currency.maximumFractionDigits)))
        else { return nil }
        let (quotient, remainder) = numerator.quotientAndRemainder(dividingBy: denominator)
        guard let twice = checkedMul(remainder, 2) else { return nil }
        let roundsUp = twice > denominator || (twice == denominator && quotient % 2 == 1)
        return Int64(exactly: quotient + (roundsUp ? 1 : 0))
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

/// A request currency's rate per US dollar as the exact fraction of the double the server sent.
///
/// The double is read as its shortest round-trip decimal (`Double.description`), never through
/// `Decimal(Double)`, which rounds differently, so Swift and Kotlin hold the same fraction.
public struct UsdRate: Hashable, Sendable {

    /// The fraction's numerator, above zero.
    public let numerator: Int128

    /// The fraction's denominator, above zero, in lowest terms with `numerator`.
    public let denominator: Int128

    /// One request unit per US dollar: USD itself.
    public static let one = UsdRate(numerator: 1, denominator: 1)

    private init(numerator: Int128, denominator: Int128) {
        self.numerator = numerator
        self.denominator = denominator
    }

    /// `nil` unless `exchangeRate` is finite and above zero, and its fraction fits in signed 128 bits.
    public init?(exchangeRate: Double) {
        guard exchangeRate.isFinite, exchangeRate > 0 else { return nil }
        self.init(decimalText: exchangeRate.description)
    }

    /// `nil` when `text` isn't `digits[.digits][e[+-]digits]` or its fraction passes signed 128 bits.
    private init?(decimalText text: String) {
        var mantissa = Substring(text)
        var exponent = 0
        if let marker = text.firstIndex(where: { $0 == "e" || $0 == "E" }) {
            mantissa = text[..<marker]
            guard let value = Int(text[text.index(after: marker)...]) else { return nil }
            exponent = value
        }
        let parts = mantissa.split(separator: ".", omittingEmptySubsequences: false)
        guard parts.count <= 2 else { return nil }
        let fraction = parts.count == 2 ? parts[1] : ""
        var digits: Int128 = 0
        for character in parts[0] + fraction {
            guard let digit = character.asciiValue, (48...57).contains(digit),
                  let shifted = checkedMul(digits, 10),
                  let next = checkedAdd(shifted, Int128(digit - 48)) else { return nil }
            digits = next
        }
        guard digits > 0 else { return nil }
        let scale = fraction.count - exponent
        var numerator = digits
        var denominator: Int128 = 1
        if scale >= 0 {
            guard let power = Self.powerOfTen(scale) else { return nil }
            denominator = power
        } else {
            guard let power = Self.powerOfTen(-scale),
                  let scaled = checkedMul(digits, power) else { return nil }
            numerator = scaled
        }
        let divisor = gcd(numerator, denominator)
        self.init(numerator: numerator / divisor, denominator: denominator / divisor)
    }

    /// `usdMicros` of US dollars restated in the request currency, floored to the micro; `nil` when
    /// `usdMicros` is negative or the result passes signed 64 bits.
    public func fiatMicros(floorOfUsdMicros usdMicros: Int64) -> Int64? {
        guard usdMicros >= 0, let scaled = checkedMul(Int128(usdMicros), numerator) else { return nil }
        return Int64(exactly: scaled / denominator)
    }

    private static func powerOfTen(_ exponent: Int) -> Int128? {
        var result: Int128 = 1
        for _ in 0..<exponent {
            guard let next = checkedMul(result, 10) else { return nil }
            result = next
        }
        return result
    }
}

private func checkedMul(_ a: Int128, _ b: Int128) -> Int128? {
    let (product, overflow) = a.multipliedReportingOverflow(by: b)
    return overflow ? nil : product
}

private func checkedAdd(_ a: Int128, _ b: Int128) -> Int128? {
    let (sum, overflow) = a.addingReportingOverflow(b)
    return overflow ? nil : sum
}

private func gcd(_ a: Int128, _ b: Int128) -> Int128 {
    var (a, b) = (a, b)
    while b != 0 { (a, b) = (b, a % b) }
    return a
}

/// `⌈numerator / denominator⌉` for a non-negative numerator and positive denominator.
private func ceilDiv(_ numerator: Int128, _ denominator: Int128) -> Int128 {
    let (quotient, remainder) = numerator.quotientAndRemainder(dividingBy: denominator)
    return remainder > 0 ? quotient + 1 : quotient
}
