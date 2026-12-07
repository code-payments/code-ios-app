//
//  CollectionLegPreflight.swift
//  FlipcashCore
//

import Foundation

/// The check every collection funding leg passes, priced as the server will sign it, before any
/// leg is kept or started. Android runs the same rule in `CollectionFunder.preflight`.
///
/// The server refuses a transfer that signs under its minimum (one minor unit of the request's
/// currency), and a bonding curve can sign a micro under what was asked. So a leg must sign at
/// least the floor, the minimum plus a hundredth of it. A leg under the floor is raised once; one
/// still under it, or one selling every quark its source holds and worth too little, is excluded.
public enum CollectionLegPreflight {

    /// How many times a leg is priced: as planned, then once raised.
    public static let attempts = 2

    /// How a leg was priced.
    public enum Pricing: Equatable, Sendable {
        /// At the amount asked.
        case asked
        /// At every quark its source holds, because the leg sells all of that source.
        case drain
        /// At every quark its source holds, in place of a leg asking for more quarks than are held
        /// (a balance read ahead of the chain).
        case standIn
    }

    /// What to do with a priced leg.
    public enum Verdict: Equatable, Sendable {
        /// The leg signs at least the floor; send it.
        case clears
        /// Price the leg again at this amount sold and fee.
        case raise(soldMicros: Int64, feeMicros: Int64)
        /// No form of the leg clears, so its source is left out and the plan made again.
        case excluded
    }

    /// The least a leg may sign: `minimumMicros` plus a hundredth of it, so a price that falls a
    /// micro between this check and the leg running still clears the minimum.
    public static func floorMicros(minimumMicros: Int64) -> Int64 {
        minimumMicros + minimumMicros / 100
    }

    /// The verdict on a leg selling `soldMicros` (fee `feeMicros`) that prices to `nativeMicros`,
    /// on its `attempt`th pricing (0 first), where the server's minimum transfer is
    /// `minimumMicros`:
    /// - At or over the floor it clears, unless it stands in for a leg asking more than is held and
    ///   is worth less than that leg by half the minimum or more: the plan would count on value
    ///   that isn't there.
    /// - Priced at every quark held and under the floor, it's excluded: more can't be sold.
    /// - Otherwise under the floor it's raised by the shortfall's share plus a hundredth of the
    ///   minimum, its fee scaled with it, and excluded on its last attempt or when it signs nothing.
    public static func verdict(
        soldMicros: Int64,
        feeMicros: Int64,
        nativeMicros: Int64,
        pricing: Pricing,
        attempt: Int,
        minimumMicros: Int64
    ) -> Verdict {
        let floor = floorMicros(minimumMicros: minimumMicros)
        switch pricing {
        case .drain:
            return nativeMicros >= floor ? .clears : .excluded
        case .standIn:
            let clears = nativeMicros >= floor && nativeMicros >= soldMicros - minimumMicros / 2
            return clears ? .clears : .excluded
        case .asked:
            if nativeMicros >= floor { return .clears }
            guard attempt < attempts - 1, nativeMicros > 0, soldMicros > 0 else { return .excluded }
            let scaled = Int128(soldMicros) * Int128(floor)
            let native = Int128(nativeMicros)
            let sold = (scaled + native - 1) / native + Int128(minimumMicros / 100)
            let fee = Int128(feeMicros) * sold / Int128(soldMicros)
            guard let raisedSold = Int64(exactly: sold), let raisedFee = Int64(exactly: fee) else { return .excluded }
            return .raise(soldMicros: raisedSold, feeMicros: raisedFee)
        }
    }
}

/// The sources funding last excluded for one collection payment, so the sheet, the deposit offer
/// and the address copy leave them out too and show the payment short as funding found it.
public struct CollectionFundingExclusion: Equatable, Sendable {

    /// The payment's amount in the request currency, in micros.
    public let amountMicros: Int64

    /// The request's currency.
    public let currency: CurrencyCode

    /// The id of the currency the payment was to be paid in.
    public let paying: String

    /// Each excluded source's fiat micros when it was excluded, by id.
    public let sources: [String: Int64]

    public init(amountMicros: Int64, currency: CurrencyCode, paying: String, sources: [String: Int64]) {
        self.amountMicros = amountMicros
        self.currency = currency
        self.paying = paying
        self.sources = sources
    }

    /// The ids among `balances` to leave out of a plan for `amountMicros` in `currency`, paid in
    /// `paying`: the excluded sources, while each holds no more than it did when excluded. A
    /// source that has grown is planned again, and another payment leaves nothing out.
    public func leftOut(
        amountMicros: Int64,
        currency: CurrencyCode,
        paying: String,
        balances: [CollectionFundingBalance]
    ) -> Set<String> {
        guard amountMicros == self.amountMicros, currency == self.currency, paying == self.paying else { return [] }
        return Set(balances.compactMap { balance in
            guard let kept = sources[balance.id], balance.fiatMicros <= kept else { return nil }
            return balance.id
        })
    }
}
