//
//  WithdrawAuthorization.swift
//  Flipcash
//

import Foundation
import struct BigDecimal.BigDecimal
import FlipcashCore

/// The exact terms the review showed when the swipe committed. Everything signed afterwards is
/// checked against these, so a rate or fee that moves can't change what the person approved.
nonisolated struct WithdrawReviewedTerms: Equatable, Sendable {
    let plan: WithdrawFundingPlan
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
        /// What the review said the sale takes, fee included, in display micros.
        let soldMicros: Int64
        /// The token quarks the sale takes.
        let quarks: UInt64
        /// The USDF quarks the sale delivers after its fee.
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

    /// Prices every sale and the send against `funds` and `pins`, keyed by mint in base58, or
    /// throws before anything is sold when the swipe can't be run as reviewed.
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
            try price(leg, terms: terms, unitMicros: funds.unitMicros, holdings: funds.holdings[leg.source] ?? 0, pins: pins)
        }
        let dollars = funds.holdings[dollarsID] ?? 0
        // One quark short is refused too: selling more than was reviewed needs a fresh review.
        guard total(dollars: dollars, sells: sells) >= terms.amountQuarks else {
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

    private static func price(
        _ leg: WithdrawFundingPlan.Leg,
        terms: WithdrawReviewedTerms,
        unitMicros: Int64,
        holdings: UInt64,
        pins: [String: VerifiedState]
    ) throws -> Sell {
        guard let mint = try? PublicKey(base58: leg.source),
              let pin = pins[leg.source],
              let supply = pin.supplyFromBonding else {
            throw WithdrawTransportError.rateUnavailable
        }
        guard let quarks = tokenQuarks(worth: leg.soldMicros, rate: pin.rate, supply: supply), quarks <= holdings else {
            throw WithdrawTransportError.quoteChanged
        }
        guard quarks > 0, quarks <= supply,
              let net = netQuarks(of: quarks, feeBps: leg.sellFeeBps, supply: supply), net > 0,
              nativeMicros(of: quarks, mint: mint, rate: pin.rate, supply: supply) >= unitMicros else {
            throw WithdrawTransportError.quoteChanged
        }
        return Sell(
            source: leg.source,
            soldMicros: leg.soldMicros,
            quarks: quarks,
            netQuarks: net,
            sellFeeBps: leg.sellFeeBps
        )
    }

    /// The most token quarks worth no more than `micros` of display currency, or nil when the curve
    /// can't price it. Floored, since a rounded quantity could sell more than was reviewed.
    private static func tokenQuarks(worth micros: Int64, rate: Rate, supply: UInt64) -> UInt64? {
        guard let supply = Int(exactly: supply), let valuation = DiscreteBondingCurve().tokensForValueExchange(
            fiat: BigDecimal(Decimal(micros) / 1_000_000),
            fiatRate: BigDecimal(rate.fx),
            supplyQuarks: supply
        ) else {
            return nil
        }
        let quarks = (valuation.tokens.asDecimal() * Decimal(DiscreteBondingCurve.quarksPerToken)).rounded(.down)
        guard quarks >= 0, quarks <= Decimal(UInt64.max) else { return nil }
        return NSDecimalNumber(decimal: quarks).uint64Value
    }

    private static func total(dollars: UInt64, sells: some Sequence<Sell>) -> UInt64 {
        sells.reduce(dollars) { sum, sell in
            let (next, overflow) = sum.addingReportingOverflow(sell.netQuarks)
            return overflow ? .max : next
        }
    }

    /// The USDF quarks a sale delivers after its fee, floored as the chain pays it, or nil when the
    /// curve can't price it.
    private static func netQuarks(of quarks: UInt64, feeBps: Int64, supply: UInt64) -> UInt64? {
        guard let tokens = Int(exactly: quarks), let bps = Int(exactly: feeBps), let supply = Int(exactly: supply),
              let estimate = DiscreteBondingCurve().sell(tokenQuarks: tokens, feeBps: bps, supplyQuarks: supply) else {
            return nil
        }
        let net = (estimate.netUSDF.asDecimal() * 1_000_000).rounded(.down)
        guard net >= 0, net <= Decimal(UInt64.max) else { return nil }
        return NSDecimalNumber(decimal: net).uint64Value
    }

    /// What `quarks` are worth in display micros before the sale's fee, rounded half-up.
    private static func nativeMicros(of quarks: UInt64, mint: PublicKey, rate: Rate, supply: UInt64) -> Int64 {
        let value = native(of: quarks, mint: mint, rate: rate, supply: supply).value * 1_000_000
        return NSDecimalNumber(decimal: value).int64Value
    }

    private static func native(of quarks: UInt64, mint: PublicKey, rate: Rate, supply: UInt64) -> FiatAmount {
        let gross = ExchangedFiat.compute(
            onChainAmount: TokenAmount(quarks: quarks, mint: mint),
            rate: rate,
            supplyQuarks: supply
        ).nativeAmount
        return FiatAmount(value: (gross.value * 1_000_000).rounded(.plain) / 1_000_000, currency: gross.currency)
    }

    // MARK: - Signing -

    /// The pin to sign with: `latest` when it still carries the authorized rate, else the pin the
    /// authorization was priced with while the server still accepts it.
    func signingPin(latest: VerifiedState?, priced: VerifiedState?) throws -> VerifiedState {
        for pin in [latest, priced] {
            if let pin, !pin.isStale, matches(pin.rate) { return pin }
        }
        throw WithdrawTransportError.rateUnavailable
    }

    /// The amount to sign for `sell`: its authorized quarks, never fewer or more. Throws when
    /// `holdings` don't cover them or `pin` prices them below what was authorized.
    func signedSale(_ sell: Sell, pin: VerifiedState, holdings: UInt64) throws -> ExchangedFiat {
        guard sells.contains(sell), matches(pin.rate) else { throw WithdrawTransportError.quoteChanged }
        guard let mint = try? PublicKey(base58: sell.source), let supply = pin.supplyFromBonding else {
            throw WithdrawTransportError.rateUnavailable
        }
        let unit = WithdrawEntryFunds.unitMicros(minorDigits: pin.rate.currency.maximumFractionDigits)
        guard sell.quarks <= holdings, sell.quarks <= supply,
              let net = Self.netQuarks(of: sell.quarks, feeBps: sell.sellFeeBps, supply: supply),
              net >= sell.netQuarks,
              Self.nativeMicros(of: sell.quarks, mint: mint, rate: pin.rate, supply: supply) >= unit else {
            throw WithdrawTransportError.quoteChanged
        }
        return ExchangedFiat(
            onChainAmount: TokenAmount(quarks: sell.quarks, mint: mint),
            nativeAmount: Self.native(of: sell.quarks, mint: mint, rate: pin.rate, supply: supply),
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

nonisolated private extension Decimal {
    func rounded(_ mode: NSDecimalNumber.RoundingMode) -> Decimal {
        var value = self
        var result = Decimal()
        NSDecimalRound(&result, &value, 0, mode)
        return result
    }
}
