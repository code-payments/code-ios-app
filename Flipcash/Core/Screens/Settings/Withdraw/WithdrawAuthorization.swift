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
    /// The amount entered, in USDF quarks: the most the withdrawal takes, conversion fees included.
    let amountQuarks: UInt64
    /// What the review says is sent, in USDF quarks: ``amountQuarks`` less the conversion fees.
    let sendQuarks: UInt64
    /// ``sendQuarks`` in display micros.
    let sendMicros: Int64
    /// The flat withdrawal fee in USDF quarks.
    let feeQuarks: UInt64
    /// The flat withdrawal fee as displayed, in display micros.
    let feeMicros: Int64
    /// What the review noted about the kept withdrawal before it read the balances these terms were
    /// priced from. A swipe on a review made after the last sale landed may sell more than the first
    /// approval left; see ``WithdrawInterruptedSwipe``.
    var noted: WithdrawInterruptedSwipe.Noted?

    /// What arrives in USDC quarks: the send less the flat fee.
    var netQuarks: UInt64 { sendQuarks - feeQuarks }
}

/// The exact quantities one swipe signs: every sale's token quarks, the send, its fee and the rate
/// they were priced at. Priced as a whole before the first sale, kept with the attempt, and checked
/// again before each signature. A sale is signed at what its tokens are worth then, as long as
/// nothing the review showed would read higher.
nonisolated struct WithdrawAuthorization: Codable, Equatable, Sendable {

    /// One sale of a currency into Dollars.
    struct Sell: Codable, Equatable, Sendable {
        /// The source's mint in base58, the planner id.
        let source: String
        /// What the review said the sale takes, fee included, in USDF quarks. Every later price is
        /// compared with this one.
        let soldQuarks: UInt64
        /// The token quarks the review priced, never fewer or more.
        let quarks: UInt64
        /// The USDF quarks the review said the sale delivers after its fee.
        let netQuarks: UInt64
        /// The pool fee the review priced at. A sale may run at a lower fee, never a higher one.
        let sellFeeBps: Int64
    }

    /// What the sales would trade against now, keyed by mint in base58.
    struct Market: Sendable {
        /// The proofs held for each currency, and for Dollars.
        let pins: [String: VerifiedState]
        let sellFeeBps: [String: Int64]
        let holdings: [String: UInt64]
    }

    /// The oldest a rate or reserve proof may be when it is signed. The server refuses either one
    /// past this, which is sooner than ``VerifiedState/isStale``.
    static let maxProofAge: TimeInterval = 10 * 60

    /// The display currency's code.
    let currency: String
    /// Units of the display currency per US dollar, as `Decimal.description`.
    let fx: String
    let sells: [Sell]
    /// The amount entered, in display micros.
    let amountMicros: Int64
    /// The USDF quarks the send signs, which a build before the conversion fees came out of the amount
    /// also stored as the amount entered. Compare it with a send, never with ``enteredQuarks``.
    let amountQuarks: UInt64
    /// The flat withdrawal fee in USDF quarks.
    let feeQuarks: UInt64
    /// The amount entered in USDF quarks, or nil on a record from a build that kept no tag. With it,
    /// ``amountQuarks`` is the send and the conversion fees came out of this amount.
    var enteredQuarks: UInt64? = nil
    /// The send in display micros, or nil on a record from a build that kept no tag.
    var sendMicros: Int64? = nil
    /// The Dollars the review counted on, in USDF quarks, or nil on a record from a build that kept none.
    var dollarsQuarks: UInt64? = nil
    /// ``amountIncludesFees`` on a record written under these rules, and nil before them.
    var terms: String? = nil
    /// The USDF quarks the send signs when the Dollars held once every sale finished came to less than
    /// ``amountQuarks``, the send the review approved, or nil when it signs ``amountQuarks``. Kept before
    /// the send's call, so a relaunch signs the same amount, and never written over ``amountQuarks``,
    /// which a build before this field reads as the approved send.
    private(set) var signedSendQuarks: UInt64? = nil
    /// The highest conversion fee each sale may have been signed at, in USDF quarks, keyed by source.
    /// A signed call whose reply was lost can still land, so a cheaper retry never lowers it.
    private(set) var signedFeeQuarks: [String: UInt64] = [:]
    /// The Dollars each signed sale was priced to deliver after its fee, in USDF quarks, keyed by source:
    /// its `expected_delivered`. It is the price at the fresh supply read just before the sale was
    /// signed, which can differ from the ``Sell/netQuarks`` the review showed. Nil on a record from a
    /// build that kept none, which reads ``Sell/netQuarks``.
    private(set) var signedDeliveredQuarks: [String: UInt64]? = nil
    /// The highest figure each sale was signed to deliver, keyed by source. A sale signed twice at
    /// different prices can credit either one, so the credit-lag hold waits for this one, while
    /// ``signedDeliveredQuarks`` keeps B7's lower figure. Nil on a record from a build that kept none.
    private(set) var signedHighestDeliveredQuarks: [String: UInt64]? = nil

    /// What arrives in USDC quarks: the send it signs less the flat fee.
    var netQuarks: UInt64 { sendQuarks - feeQuarks }

    /// Writes this authorization as a build that kept no tag did: the send is the amount, and nothing
    /// reads it as one whose amount includes the fees. It keeps ``sendMicros`` and ``dollarsQuarks``,
    /// which the record's reading doesn't depend on: the send is signed at its own display figure, not
    /// at the amount entered.
    mutating func dropTags() {
        terms = nil
        enteredQuarks = nil
    }

    /// The USDF quarks the send signs: what the wallet held once every sale finished, up to the send the
    /// review approved.
    var sendQuarks: UInt64 { signedSendQuarks.map { min($0, amountQuarks) } ?? amountQuarks }

    /// Signs `quarks` of Dollars in the send, never more than the send the review approved.
    mutating func keepSend(_ quarks: UInt64) {
        signedSendQuarks = quarks < amountQuarks ? quarks : nil
    }

    /// The tag a record written under the rule that conversion fees come out of the amount carries.
    static let amountIncludesFees = "amount_includes_fees"

    // MARK: - Signed fees -

    /// Counts `fees`, keyed by source, among those the sales may have been signed at.
    mutating func keepSignedFees(_ fees: [String: UInt64]) {
        signedFeeQuarks.merge(fees, uniquingKeysWith: max)
    }

    /// Counts `delivered`, keyed by source, among the figures the sales may have been signed at. A sale
    /// signed twice (the sale, then its funding) keeps the lower one, the safe side of B7's tolerance,
    /// and also the higher one in ``signedHighestDeliveredQuarks``.
    mutating func keepSignedDelivered(_ delivered: [String: UInt64]) {
        var highest = signedHighestDeliveredQuarks ?? signedDeliveredQuarks ?? [:]
        highest.merge(delivered, uniquingKeysWith: max)
        signedHighestDeliveredQuarks = highest
        var kept = signedDeliveredQuarks ?? [:]
        kept.merge(delivered, uniquingKeysWith: min)
        signedDeliveredQuarks = kept
    }

    /// The most `source`'s sale was signed to deliver, or `fallback` while none is kept. The credit-lag
    /// hold expects this much, since a sale signed at either price can be the one that lands.
    func highestDelivered(of source: String, fallback: UInt64) -> UInt64 {
        signedHighestDeliveredQuarks?[source] ?? signedDeliveredQuarks?[source] ?? fallback
    }

    /// What `sell` was priced to deliver when it was signed, or the review's figure while none is kept.
    func expectedDelivered(of sell: Sell) -> UInt64 {
        signedDeliveredQuarks?[sell.source] ?? sell.netQuarks
    }

    /// Whether the fee each of `sells` may have been signed at is kept and possible. A fee is never
    /// more than the sale it comes out of.
    func hasSignedFees(for sells: some Sequence<Sell>) -> Bool {
        sells.allSatisfy { sell in signedFeeQuarks[sell.source].map { $0 <= sell.soldQuarks } ?? false }
    }

    // MARK: - Pricing -

    /// Freezes the reviewed quantities after checking every one against `funds`, `pins` and
    /// `sellFeeBps`, keyed by mint in base58, or throws before anything is sold when the swipe can't
    /// be run as reviewed. Throws ``WithdrawTransportError/feeChanged`` only when a fee is all that
    /// changed.
    ///
    /// Nothing is sized here. A sale that now needs even one more token quark is refused, since only
    /// a fresh review and swipe can approve it.
    static func price(
        terms: WithdrawReviewedTerms,
        funds: WithdrawEntryFunds,
        pins: [String: VerifiedState],
        sellFeeBps: [String: Int64]
    ) throws -> WithdrawAuthorization {
        guard funds.currency == terms.currency,
              funds.rate.fx == terms.fx,
              terms.sendQuarks > terms.feeQuarks else {
            throw WithdrawTransportError.quoteChanged
        }

        let authorization = WithdrawAuthorization(
            currency: terms.currency.rawValue,
            fx: terms.fx.description,
            sells: terms.plan.legs.filter(\.conversion).map { leg in
                Sell(
                    source: leg.source,
                    soldQuarks: leg.soldQuarks,
                    quarks: leg.tokenQuarks,
                    netQuarks: leg.deliveredQuarks,
                    sellFeeBps: leg.sellFeeBps
                )
            },
            amountMicros: terms.amountMicros,
            amountQuarks: terms.sendQuarks,
            feeQuarks: terms.feeQuarks,
            enteredQuarks: terms.amountQuarks,
            sendMicros: terms.sendMicros,
            dollarsQuarks: terms.plan.legs.filter { !$0.conversion }.reduce(0) { $0 + $1.deliveredQuarks },
            terms: Self.amountIncludesFees
        )
        let dollars = funds.holdings[WithdrawEntryFunds.dollarsID] ?? 0
        // The sales were sized to the Dollars reviewed. Any other balance, such as one an earlier
        // sale already paid into, needs other sales, so it needs a fresh review.
        guard authorization.sells.isEmpty || dollars == terms.plan.heldDollarsQuarks,
              total(dollars: dollars, sells: authorization.sells) >= terms.sendQuarks else {
            throw WithdrawTransportError.quoteChanged
        }
        if !authorization.sells.isEmpty {
            // B7: each sale is priced at its approved quantity, and the swipe stops only on a net that
            // fell past 1%, a fee that rose, or a wallet that holds less than approved.
            _ = try authorization.signableDecision(
                from: 0,
                market: Market(pins: pins, sellFeeBps: sellFeeBps, holdings: funds.holdings),
                flatFeeQuarks: funds.fee.quarks
            )
        }
        guard funds.fee.quarks == terms.feeQuarks else { throw WithdrawTransportError.feeChanged }
        return authorization
    }

    /// The approval the review made, as B7 reads it.
    func approval() throws -> WithdrawApproval {
        guard let fx = Decimal(string: fx), let code = try? CurrencyCode(currencyCode: currency) else {
            throw WithdrawTransportError.quoteChanged
        }
        let entered = enteredQuarks ?? amountQuarks
        let net = amountQuarks > feeQuarks ? amountQuarks - feeQuarks : 0
        let dollars = dollarsQuarks ?? {
            let sold = sells.reduce(0) { $0 + $1.netQuarks }
            return amountQuarks > sold ? amountQuarks - sold : 0
        }()
        var legs: [WithdrawApproval.Leg] = []
        if dollars > 0 {
            legs.append(.init(source: WithdrawEntryFunds.dollarsID, conversion: false, tokenQuarks: dollars, deliveredQuarks: dollars, sellFeeBps: 0))
        }
        legs += sells.map {
            .init(source: $0.source, conversion: true, tokenQuarks: $0.quarks, deliveredQuarks: $0.netQuarks, sellFeeBps: $0.sellFeeBps)
        }
        return WithdrawApproval(
            amountMicros: amountMicros, amountQuarks: entered, sendQuarks: amountQuarks, withdrawalFeeQuarks: feeQuarks,
            signedNetQuarks: net, signedNetCents: Int64((net + 5_000) / 10_000), fx: fx,
            minorDigits: code.maximumFractionDigits, legs: legs
        )
    }

    /// B7's decision for the sales from `start` on, the ones before it having finished at the net the
    /// review approved. Returns it only when the swipe goes ahead. Throws
    /// ``WithdrawTransportError/feeChanged`` when fresh terms would settle it (a net that fell past 1%,
    /// a fee that rose) and nothing was sold, and ``WithdrawTransportError/quoteChanged`` otherwise.
    func signableDecision(from start: Int, market: Market, flatFeeQuarks: UInt64) throws -> WithdrawApprovalDecision {
        _ = try pin(for: WithdrawEntryFunds.dollarsID, in: market)
        var sources: [WithdrawSource] = []
        for sell in sells[start...] {
            guard let supply = try pin(for: sell.source, in: market).supplyFromBonding,
                  let sellFeeBps = market.sellFeeBps[sell.source] else {
                throw WithdrawTransportError.rateUnavailable
            }
            sources.append(WithdrawSource(
                id: sell.source, tokenQuarks: market.holdings[sell.source] ?? 0, supplyQuarks: supply, sellFeeBps: sellFeeBps
            ))
        }
        // A kept attempt is read back from disk, where a sale could deliver more than it sold.
        guard sells.allSatisfy({ $0.netQuarks <= $0.soldQuarks && $0.quarks > 0 && $0.netQuarks > 0 }) else {
            throw WithdrawTransportError.quoteChanged
        }
        let decision = try approval().decide(
            completed: sells[..<start].map { ($0.source, expectedDelivered(of: $0)) },
            dollars: nil,
            flatFeeQuarks: flatFeeQuarks,
            sources: sources
        )
        switch decision.verdict {
        case .sendApproved: return decision
        case .freshApproval where decision.route == .requote: throw WithdrawTransportError.feeChanged
        default: throw WithdrawTransportError.quoteChanged
        }
    }

    /// The proof to price and sign `id` with, at the reviewed rate and new enough for the server.
    private func pin(for id: String, in market: Market) throws -> VerifiedState {
        guard let pin = market.pins[id], pin.age <= Self.maxProofAge else { throw WithdrawTransportError.rateUnavailable }
        guard matches(pin.rate) else { throw WithdrawTransportError.quoteChanged }
        return pin
    }

    private static func total(dollars: UInt64, sells: some Sequence<Sell>) -> UInt64 {
        sells.reduce(dollars) { sum, sell in
            let (next, overflow) = sum.addingReportingOverflow(sell.netQuarks)
            return overflow ? .max : next
        }
    }

    // MARK: - Signing -

    /// A sale's amount to sign, the proof it was priced with, and the conversion fee it takes.
    struct SignedSale: Sendable {
        let amount: ExchangedFiat
        let pin: VerifiedState
        let feeQuarks: UInt64
        /// What the sale is priced to deliver after that fee: its `expected_delivered`.
        let deliveredQuarks: UInt64
    }

    /// The amount to sign for `sell`: its approved quarks at what they are worth in `market`. Throws
    /// when it, or any sale after it, can no longer run as reviewed.
    func signedSale(_ sell: Sell, market: Market, flatFeeQuarks: UInt64) throws -> SignedSale {
        guard let index = sells.firstIndex(of: sell) else { throw WithdrawTransportError.quoteChanged }
        guard let mint = try? PublicKey(base58: sell.source) else { throw WithdrawTransportError.rateUnavailable }
        let decision = try signableDecision(from: index, market: market, flatFeeQuarks: flatFeeQuarks)
        guard let now = decision.rows[index].nowPrice, decision.rows[index].sellTokenQuarks == sell.quarks else {
            throw WithdrawTransportError.quoteChanged
        }
        let pin = try pin(for: sell.source, in: market)
        return SignedSale(
            amount: ExchangedFiat(
                onChainAmount: TokenAmount(quarks: sell.quarks, mint: mint),
                nativeAmount: WithdrawPricing.displayAmount(now.soldQuarks, at: pin.rate),
                currencyRate: pin.rate
            ),
            pin: pin,
            feeQuarks: now.feeQuarks,
            deliveredQuarks: now.deliveredQuarks
        )
    }

    /// The amount to sign for the send, fee included. Throws when it isn't the authorized amount
    /// to the quark, when `pin` is too old, when `fee` is unknown, or when `holdings` of Dollars don't
    /// cover it, and ``WithdrawTransportError/feeChanged`` when `fee` is all that changed.
    func signedSend(pin: VerifiedState, fee: TokenAmount?, holdings: UInt64) throws -> ExchangedFiat {
        guard pin.age <= Self.maxProofAge else { throw WithdrawTransportError.rateUnavailable }
        guard matches(pin.rate), let fee, amountQuarks > feeQuarks else {
            throw WithdrawTransportError.quoteChanged
        }
        let send = sendQuarks
        guard send > feeQuarks, holdings >= send else { throw WithdrawTransportError.quoteChanged }
        // A lower send is worth its own display amount, converted the way the review converts a send.
        // A record from a build before the conversion fees came out of the amount sent the amount.
        let nativeMicros = send < amountQuarks
            ? WithdrawPricing.displayMicros(send, at: pin.rate)
            : sendMicros ?? amountMicros
        if sendMicros == nil {
            // Stored before the send had its own figure: the display amount must still be these quarks.
            let stored = ExchangedFiat(
                nativeAmount: FiatAmount(value: Decimal(amountMicros) / 1_000_000, currency: pin.rate.currency),
                rate: pin.rate
            )
            guard stored.onChainAmount.quarks == amountQuarks else { throw WithdrawTransportError.quoteChanged }
        }
        let amount = ExchangedFiat(
            onChainAmount: TokenAmount(quarks: send, mint: .usdf),
            nativeAmount: FiatAmount(value: Decimal(nativeMicros) / 1_000_000, currency: pin.rate.currency),
            currencyRate: pin.rate
        )
        guard fee.quarks == feeQuarks else { throw WithdrawTransportError.feeChanged }
        return amount
    }

    private func matches(_ rate: Rate) -> Bool {
        rate.currency.rawValue == currency && rate.fx.description == fx
    }
}
