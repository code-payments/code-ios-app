//
//  WithdrawSaleApproval.swift
//  FlipcashCore
//

import Foundation

/// The sales one review approved, as it showed them. Decides whether those sales can still be
/// signed at what the tokens are worth now, always against the review and never a later price.
public struct WithdrawSaleApproval: Sendable {

    /// One approved sale.
    public struct Sale: Equatable, Sendable {
        /// The planner id.
        public let source: String
        /// The exact quantity approved, with what it was worth and delivered in the review.
        public let price: WithdrawSalePrice
        /// The pool's sell fee in the review, in basis points.
        public let sellFeeBps: Int64

        public init(source: String, price: WithdrawSalePrice, sellFeeBps: Int64) {
            self.source = source
            self.price = price
            self.sellFeeBps = sellFeeBps
        }
    }

    /// In the order they are sold.
    public let sales: [Sale]
    /// The rate the review showed amounts at.
    public let rate: Rate

    public init(sales: [Sale], rate: Rate) {
        self.sales = sales
        self.rate = rate
    }

    /// What each sale from `start` on is worth against `sources`, keyed by planner id, or nil when a
    /// fresh review has to approve them.
    ///
    /// Every sale has to deliver its own approved share, at no higher pool fee and at least one
    /// smallest unit. No sale's amount or fee may show higher than in the review, and neither may
    /// the fees together. `signedFees` holds the highest fee, in USDF quarks, each sale may already
    /// have been signed at. Sales before `start` count at it, and one missing there fails the check.
    /// A later sale found there counts at that fee or the fee now, whichever is higher.
    public func prices(
        from start: Int = 0,
        in sources: [String: WithdrawSource],
        signedFees: [String: UInt64] = [:]
    ) -> [WithdrawSalePrice]? {
        var prices: [WithdrawSalePrice] = []
        var fees: UInt64 = 0
        for sale in sales[..<start] {
            guard let signed = signedFees[sale.source], let sum = Self.sum(fees, signed) else { return nil }
            fees = sum
        }
        for sale in sales[start...] {
            guard let source = sources[sale.source], let now = price(sale, in: source) else { return nil }
            // Signing the sale again doesn't take back the reply that was lost, so either may land.
            guard let sum = Self.sum(fees, max(now.feeQuarks, signedFees[sale.source] ?? 0)) else { return nil }
            prices.append(now)
            fees = sum
        }
        var approved: UInt64 = 0
        for sale in sales {
            guard let sum = Self.sum(approved, sale.price.feeQuarks) else { return nil }
            approved = sum
        }
        guard !showsHigher(fees, than: approved) else { return nil }
        return prices
    }

    /// The sum, or nil when it overflows. Kept fees are read back from disk, so any value can appear.
    private static func sum(_ fees: UInt64, _ fee: UInt64) -> UInt64? {
        let (sum, overflow) = fees.addingReportingOverflow(fee)
        return overflow ? nil : sum
    }

    private func price(_ sale: Sale, in source: WithdrawSource) -> WithdrawSalePrice? {
        guard sale.price.tokenQuarks > 0, sale.price.deliveredQuarks > 0,
              source.sellFeeBps <= sale.sellFeeBps,
              source.covers(quarks: sale.price.tokenQuarks, delivering: sale.price.deliveredQuarks),
              let now = source.price(selling: sale.price.tokenQuarks),
              WithdrawPricing.isAtLeastOneUnit(now.soldQuarks, at: rate),
              !showsHigher(now.soldQuarks, than: sale.price.soldQuarks),
              !showsHigher(now.feeQuarks, than: sale.price.feeQuarks) else {
            return nil
        }
        return now
    }

    private func showsHigher(_ quarks: UInt64, than approved: UInt64) -> Bool {
        WithdrawPricing.displayUnits(quarks, at: rate) > WithdrawPricing.displayUnits(approved, at: rate)
    }
}
