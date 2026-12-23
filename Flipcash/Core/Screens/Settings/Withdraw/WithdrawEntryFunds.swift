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

    /// The display currency's fraction digits.
    var minorDigits: Int { currency.maximumFractionDigits }

    /// Micros per smallest unit of the display currency.
    var unitMicros: Int64 { Self.unitMicros(minorDigits: minorDigits) }

    /// How `amountMicros` would be funded, or nil when the inputs can't be planned.
    func plan(amountMicros: Int64) -> WithdrawFundingPlan? {
        try? planWithdrawFunding(
            amountMicros: amountMicros,
            minorDigits: minorDigits,
            withdrawalFeeMicros: feeMicros,
            dollars: Self.dollarsID,
            balances: balances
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

    /// `micros` as display text, rounded half-up to the smallest unit, as "$1.50".
    func text(micros: Int64) -> String {
        CollectionFundingDisplay.amountText(micros: micros, currency: currency)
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
        for stored in session.balances {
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

        let fee = session.userFlags?.withdrawalFeeAmount ?? .zero(mint: .usdf)
        guard let feeUsdMicros = microsIfRepresentable(fee.decimalValue),
              let feeFiatMicros = usd.fiatMicros(floorOfUsdMicros: feeUsdMicros) else { return nil }
        let minorDigits = currency.maximumFractionDigits

        return WithdrawEntryFunds(
            currency: currency,
            rate: ratesController.rateForBalanceCurrency(),
            balances: balances,
            feeMicros: roundedHalfUpToUnit(feeFiatMicros, minorDigits: minorDigits)
        )
    }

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
