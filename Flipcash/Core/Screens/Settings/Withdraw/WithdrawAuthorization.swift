//
//  WithdrawAuthorization.swift
//  Flipcash
//

import Foundation
import FlipcashCore

/// The exact terms the review showed when the swipe committed. Everything signed afterwards is
/// checked against these, so a rate or fee that moves can't change what the person approved.
nonisolated struct WithdrawReviewedTerms: Equatable, Sendable {
    /// Which balances pay, with the exact tokens each sale takes and what they were worth.
    let plan: WithdrawPricedPlan
    let currency: CurrencyCode
    /// Units of ``currency`` per US dollar.
    let fx: Decimal
    /// The amount leaving Dollars, in display micros.
    let amountMicros: Int64
    /// The amount leaving Dollars, in USDF quarks.
    let amountQuarks: UInt64
    /// The flat withdrawal fee in USDF quarks.
    let feeQuarks: UInt64
    /// The flat withdrawal fee as displayed, in display micros.
    let feeMicros: Int64

    /// What arrives in USDC quarks.
    var netQuarks: UInt64 { amountQuarks - feeQuarks }
}

/// The exact quantities one swipe signs: every sale's token quarks, the send, its fee and the rate
/// they were priced at. Priced as a whole before the first sale, kept with the attempt, and checked
/// again before each signature.
nonisolated struct WithdrawAuthorization: Codable, Equatable, Sendable {

    /// One sale of a currency into Dollars.
    struct Sell: Codable, Equatable, Sendable {
        /// The source's mint in base58, the planner id.
        let source: String
        /// What the review said the sale takes, fee included, in display micros. Signed as the
        /// sale's value.
        let soldMicros: Int64
        /// The token quarks the review priced, never fewer or more.
        let quarks: UInt64
        /// The USDF quarks the review said the sale delivers after its fee.
        let netQuarks: UInt64
        let sellFeeBps: Int64
    }

    /// The display currency's code.
    let currency: String
    /// Units of the display currency per US dollar, as `Decimal.description`.
    let fx: String
    let sells: [Sell]
    /// The amount leaving Dollars, in display micros.
    let amountMicros: Int64
    /// The amount leaving Dollars, in USDF quarks.
    let amountQuarks: UInt64
    /// The flat withdrawal fee in USDF quarks.
    let feeQuarks: UInt64
    /// Each source's quarks before the first sale, Dollars included, keyed by mint in base58.
    /// Settlement is proven against these.
    let holdingsBefore: [String: UInt64]

    /// What arrives in USDC quarks.
    var netQuarks: UInt64 { amountQuarks - feeQuarks }

    // MARK: - Pricing -

    /// Freezes the reviewed quantities after checking every one against `funds` and `pins`, keyed
    /// by mint in base58, or throws before anything is sold when the swipe can't be run as reviewed.
    ///
    /// Nothing is sized here. A sale that now needs even one more token quark is refused, since only
    /// a fresh review and swipe can approve it.
    static func price(
        terms: WithdrawReviewedTerms,
        funds: WithdrawEntryFunds,
        pins: [String: VerifiedState]
    ) throws -> WithdrawAuthorization {
        guard funds.currency == terms.currency,
              funds.rate.fx == terms.fx,
              funds.fee.quarks == terms.feeQuarks,
              terms.amountQuarks > terms.feeQuarks else {
            throw WithdrawTransportError.quoteChanged
        }

        let dollarsID = WithdrawEntryFunds.dollarsID
        let conversions = terms.plan.legs.filter(\.conversion)
        for id in [dollarsID] + conversions.map(\.source) {
            guard let pin = pins[id], !pin.isStale else { throw WithdrawTransportError.rateUnavailable }
            guard pin.rate.currency == terms.currency, pin.rate.fx == terms.fx else {
                throw WithdrawTransportError.quoteChanged
            }
        }

        let sells = try conversions.map { leg in
            let sell = Sell(
                source: leg.source,
                soldMicros: leg.soldMicros,
                quarks: leg.tokenQuarks,
                netQuarks: leg.deliveredQuarks,
                sellFeeBps: leg.sellFeeBps
            )
            guard let pin = pins[leg.source] else { throw WithdrawTransportError.rateUnavailable }
            try check(sell, pin: pin, holdings: funds.holdings[leg.source] ?? 0)
            return sell
        }
        let dollars = funds.holdings[dollarsID] ?? 0
        // The sales were sized to the Dollars reviewed. Any other balance, such as one an earlier
        // sale already paid into, needs other sales, so it needs a fresh review.
        guard sells.isEmpty || dollars == terms.plan.heldDollarsQuarks,
              total(dollars: dollars, sells: sells) >= terms.amountQuarks else {
            throw WithdrawTransportError.quoteChanged
        }

        var before = [dollarsID: dollars]
        for sell in sells { before[sell.source] = funds.holdings[sell.source] ?? 0 }
        return WithdrawAuthorization(
            currency: terms.currency.rawValue,
            fx: terms.fx.description,
            sells: sells,
            amountMicros: terms.amountMicros,
            amountQuarks: terms.amountQuarks,
            feeQuarks: terms.feeQuarks,
            holdingsBefore: before
        )
    }

    /// Throws unless selling exactly the approved quarks still pays at least what was approved, at
    /// the approved fee, for what the review said it was worth.
    private static func check(_ sell: Sell, pin: VerifiedState, holdings: UInt64) throws {
        guard let supply = pin.supplyFromBonding else { throw WithdrawTransportError.rateUnavailable }
        let source = WithdrawSource(id: sell.source, tokenQuarks: holdings, supplyQuarks: supply, sellFeeBps: sell.sellFeeBps)
        guard sell.quarks > 0, sell.netQuarks > 0,
              let now = source.price(selling: sell.quarks),
              source.covers(quarks: sell.quarks, delivering: sell.netQuarks) else {
            throw WithdrawTransportError.quoteChanged
        }
        let unit = WithdrawEntryFunds.unitMicros(minorDigits: pin.rate.currency.maximumFractionDigits)
        let worth = WithdrawPricing.displayMicros(now.soldQuarks, at: pin.rate)
        // The approved value is the one signed, so it must still round to what the tokens are worth.
        guard sell.soldMicros >= unit, worth >= unit, 2 * abs(worth - sell.soldMicros) < unit else {
            throw WithdrawTransportError.quoteChanged
        }
    }

    private static func total(dollars: UInt64, sells: some Sequence<Sell>) -> UInt64 {
        sells.reduce(dollars) { sum, sell in
            let (next, overflow) = sum.addingReportingOverflow(sell.netQuarks)
            return overflow ? .max : next
        }
    }

    // MARK: - Signing -

    /// The amount to sign for `sell`: its approved quarks at their approved value, never fewer or
    /// more. Throws when `holdings` don't cover them or `pin` no longer pays what was approved.
    func signedSale(_ sell: Sell, pin: VerifiedState, holdings: UInt64) throws -> ExchangedFiat {
        guard sells.contains(sell), matches(pin.rate) else { throw WithdrawTransportError.quoteChanged }
        guard let mint = try? PublicKey(base58: sell.source) else { throw WithdrawTransportError.rateUnavailable }
        try Self.check(sell, pin: pin, holdings: holdings)
        return ExchangedFiat(
            onChainAmount: TokenAmount(quarks: sell.quarks, mint: mint),
            nativeAmount: FiatAmount(value: Decimal(sell.soldMicros) / 1_000_000, currency: pin.rate.currency),
            currencyRate: pin.rate
        )
    }

    /// The amount to sign for the send, fee included. Throws when it isn't the authorized amount
    /// to the quark, when `fee` is unknown or changed, or when `holdings` of Dollars don't cover it.
    func signedSend(pin: VerifiedState, fee: TokenAmount?, holdings: UInt64) throws -> ExchangedFiat {
        guard matches(pin.rate), let fee, fee.quarks == feeQuarks, amountQuarks > feeQuarks else {
            throw WithdrawTransportError.quoteChanged
        }
        let amount = ExchangedFiat(
            nativeAmount: FiatAmount(value: Decimal(amountMicros) / 1_000_000, currency: pin.rate.currency),
            rate: pin.rate
        )
        guard amount.onChainAmount.quarks == amountQuarks, holdings >= amountQuarks else {
            throw WithdrawTransportError.quoteChanged
        }
        return amount
    }

    private func matches(_ rate: Rate) -> Bool {
        rate.currency.rawValue == currency && rate.fx.description == fx
    }
}
