//
//  WithdrawEntryFunds.swift
//  Flipcash
//

import Foundation
import FlipcashCore
import FlipcashStore

/// The balances and flat fee a Withdraw v2 amount is planned against, all in the display currency.
///
/// Built from the session once per screen, so the entry models stay pure and testable.
nonisolated struct WithdrawEntryFunds: Equatable, Sendable {

    /// The planner id of the Dollars balance.
    static let dollarsID = PublicKey.usdf.base58

    /// The display currency every figure is in.
    let currency: CurrencyCode

    /// The display currency's rate, carried for the amount screen's subtitle.
    let rate: Rate

    /// Every balance restated in the display currency, Dollars included.
    let balances: [CollectionFundingBalance]

    /// The flat withdrawal fee in the display currency, rounded half-up to the smallest unit.
    let feeMicros: Int64

    /// The flat withdrawal fee as the server charges it, in USDF quarks. Signing and the USDC
    /// figures use this, not the rounded ``feeMicros``.
    let fee: TokenAmount

    /// Each balance's token quarks by planner id.
    var holdings: [String: UInt64] = [:]

    /// Each balance's currency name by planner id, for the Breakdown rows.
    var names: [String: String] = [:]

    /// The name a Breakdown row shows for `id`: "Dollars" for Dollars, else the currency's name.
    func name(of id: String) -> String {
        id == Self.dollarsID ? "Dollars" : (names[id] ?? id)
    }

    /// The display currency's fraction digits.
    var minorDigits: Int { currency.maximumFractionDigits }

    /// Micros per smallest unit of the display currency.
    var unitMicros: Int64 { Self.unitMicros(minorDigits: minorDigits) }

    /// The Dollars balance held now, or 0 with none.
    var dollarsMicros: Int64 {
        balances.first { $0.id == Self.dollarsID }?.fiatMicros ?? 0
    }

    /// How `amountMicros` would be funded as a send can run it, or nil when the inputs can't be
    /// planned. Balances too small to sell are left out of the ceiling and the legs. Preflight
    /// checks the Dollars row against `refreshedDollarsMicros`, the Dollars held now unless given.
    func plan(amountMicros: Int64, refreshedDollarsMicros: Int64? = nil) -> WithdrawFundingPlan? {
        try? planWithdrawExecution(
            amountMicros: amountMicros,
            minorDigits: minorDigits,
            withdrawalFeeMicros: feeMicros,
            dollars: Self.dollarsID,
            balances: balances,
            refreshedDollarsMicros: refreshedDollarsMicros ?? dollarsMicros
        )
    }

    /// The plan review draws for `plan`: `plan` itself, or for one that fails preflight, the same
    /// amount planned over the same sellable balances without the preflight checks, so review
    /// shows the card a swipe would try. Nil when there is nothing to draw.
    func displayPlan(for plan: WithdrawFundingPlan, amountMicros: Int64) -> WithdrawFundingPlan? {
        switch plan.status {
        case .ok:
            return plan
        case .preflightFailed:
            let sellable = balances.filter { !plan.excludedSources.contains($0.id) }
            let unchecked = try? planWithdrawFunding(
                amountMicros: amountMicros,
                minorDigits: minorDigits,
                withdrawalFeeMicros: feeMicros,
                dollars: Self.dollarsID,
                balances: sellable
            )
            return unchecked?.status == .ok ? unchecked : nil
        case .overCeiling, .belowMinimum:
            return nil
        }
    }

    /// The USDF quarks a send of `amountMicros` takes from Dollars at ``rate``, fee included,
    /// rounded as the signed amount is. Nil without a usable rate.
    func amountQuarks(_ amountMicros: Int64) -> UInt64? {
        guard rate.fx > 0, amountMicros >= 0 else { return nil }
        return ExchangedFiat(
            nativeAmount: FiatAmount(value: Decimal(amountMicros) / 1_000_000, currency: currency),
            rate: rate
        ).onChainAmount.quarks
    }

    /// The USDC micros that arrive when `amountMicros` leaves Dollars: the signed amount less the
    /// exact fee, not the displayed amounts converted back. Nil when the fee isn't covered.
    func netUsdcMicros(amountMicros: Int64) -> Int64? {
        guard let amount = amountQuarks(amountMicros), amount > fee.quarks else { return nil }
        return Int64(exactly: amount - fee.quarks)
    }

    /// The terms a swipe on `plan` authorizes, or nil when they can't be signed.
    func reviewedTerms(plan: WithdrawFundingPlan) -> WithdrawReviewedTerms? {
        let amountMicros = plan.legs.reduce(0) { $0 + $1.deliveredMicros }
        guard let amount = amountQuarks(amountMicros), amount > fee.quarks else { return nil }
        return WithdrawReviewedTerms(
            plan: plan,
            currency: currency,
            fx: rate.fx,
            amountMicros: amountMicros,
            amountQuarks: amount,
            feeQuarks: fee.quarks,
            feeMicros: feeMicros
        )
    }

    /// What Money offers for these balances before any amount is entered.
    var moneyState: WithdrawFundingPlan.MoneyState {
        plan(amountMicros: 0)?.moneyState ?? .zero
    }

    /// Whether Money's Withdraw button takes taps: disabled only when nothing is spendable.
    var isWithdrawEnabled: Bool {
        moneyState != .zero
    }

    /// `micros` as display text, rounded half-up to the smallest unit, as "$1.50", or "CA$1.50" for
    /// a dollar currency other than USD, so a CAD figure never reads as US dollars beside a USDC
    /// one (Q22).
    func text(micros: Int64) -> String {
        let text = CollectionFundingDisplay.amountText(micros: micros, currency: currency)
        guard let prefix = Self.dollarPrefix(for: currency) else { return text }
        if let range = text.range(of: "$") {
            return text.replacingCharacters(in: range, with: prefix)
        }
        // The shared formatter prints no symbol when no locale gives a one-character one (HKD).
        return prefix + text
    }

    /// The symbol that tells a dollar currency apart from US dollars, where the shared formatter
    /// would print a bare "$" or no symbol: the en_US symbol when it names the dollar, as "CA$",
    /// "A$" or "HK$", else for a bare "$" the code's first two letters before it, as "SG$". Nil
    /// for USD and for currencies that aren't dollars.
    static func dollarPrefix(for currency: CurrencyCode) -> String? {
        guard currency != .usd else { return nil }
        let code = currency.rawValue.uppercased()
        let formatter = NumberFormatter()
        formatter.locale = Locale(identifier: "en_US")
        formatter.numberStyle = .currency
        formatter.currencyCode = code
        let named = formatter.currencySymbol.flatMap { $0.count > 1 && $0.hasSuffix("$") ? $0 : nil }
        switch currency.singleCharacterCurrencySymbols {
        case "$": return named ?? "\(code.prefix(2))$"
        case nil: return named
        default: return nil
        }
    }

    /// `micros` as display text, rounded down to the smallest unit, so a ceiling never reads higher
    /// than an amount it accepts.
    func flooredText(micros: Int64) -> String {
        text(micros: micros - micros % unitMicros)
    }

    /// The flat fee as display text.
    var feeText: String { text(micros: feeMicros) }

    // MARK: - Session -

    /// The funds the session holds now, or nil when a balance or the fee can't be restated in the
    /// display currency. Balances are restated the way `PaymentRequestPayment` restates them for
    /// collection funding: USD micros floored, then times the wire rate, floored to the micro.
    @MainActor
    static func current(session: Session, ratesController: RatesController) -> WithdrawEntryFunds? {
        let currency = ratesController.balanceCurrency
        let wire: Double? = currency == .usd ? 1 : ratesController.rate(for: currency)?.wireValue
        guard let wire, let usd = UsdRate(exchangeRate: wire) else { return nil }

        var balances: [CollectionFundingBalance] = []
        var names: [String: String] = [:]
        var holdings: [String: UInt64] = [:]
        for stored in session.balances {
            names[stored.mint.base58] = stored.name
            holdings[stored.mint.base58] = stored.quarks
            guard let usdMicros = microsIfRepresentable(stored.usdf.value),
                  let fiatMicros = usd.fiatMicros(floorOfUsdMicros: usdMicros) else { return nil }
            balances.append(CollectionFundingBalance(
                id: stored.mint.base58,
                fiatMicros: fiatMicros,
                sellFeeBps: Int64(stored.mint == .usdf ? LaunchpadFee.dollarsFeeBps : LaunchpadFee.poolSellFeeBps(stored.sellFeeBps))
            ))
        }
        if !balances.contains(where: { $0.id == dollarsID }) {
            balances.append(CollectionFundingBalance(id: dollarsID, fiatMicros: 0, sellFeeBps: 0))
        }

        // Without the flags the fee is unknown, and a review must never show or sign it as zero.
        guard let fee = session.userFlags?.withdrawalFeeAmount,
              let feeUsdMicros = microsIfRepresentable(fee.decimalValue),
              let feeFiatMicros = usd.fiatMicros(floorOfUsdMicros: feeUsdMicros) else { return nil }
        let minorDigits = currency.maximumFractionDigits

        return WithdrawEntryFunds(
            currency: currency,
            rate: ratesController.rateForBalanceCurrency(),
            balances: balances,
            feeMicros: roundedHalfUpToUnit(feeFiatMicros, minorDigits: minorDigits),
            fee: fee,
            holdings: holdings,
            names: names
        )
    }

    /// The funds after fetching balances again, for a review refresh. Rates come from the rates
    /// controller's live stream. Throws when the balances can't be fetched or restated.
    @MainActor
    static func refreshed(session: Session, ratesController: RatesController) async throws -> WithdrawEntryFunds {
        try await session.fetchBalance()
        guard let funds = current(session: session, ratesController: ratesController) else {
            throw RefreshFailed()
        }
        return funds
    }

    /// The balances or the fee couldn't be restated in the display currency.
    struct RefreshFailed: Error {}

    /// Micros per smallest unit for `minorDigits` fraction digits.
    static func unitMicros(minorDigits: Int) -> Int64 {
        var unit: Int64 = 1
        for _ in 0..<max(0, 6 - minorDigits) { unit *= 10 }
        return unit
    }

    /// `micros` rounded half-up to the smallest unit, as the shipped flow rounds the displayed fee.
    static func roundedHalfUpToUnit(_ micros: Int64, minorDigits: Int) -> Int64 {
        let unit = unitMicros(minorDigits: minorDigits)
        return (micros + unit / 2) / unit * unit
    }

    /// `value` in micros, floored, or nil past 64 bits. A copy of `PaymentRequestPayment`'s helper.
    private static func microsIfRepresentable(_ value: Decimal) -> Int64? {
        var scaled = value * 1_000_000
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .down)
        guard rounded.isFinite, rounded >= Decimal(Int64.min), rounded <= Decimal(Int64.max) else { return nil }
        return NSDecimalNumber(decimal: rounded).int64Value
    }
}
