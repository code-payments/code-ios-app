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

    /// The balances and the flat fee, priced once, so amount entry, review and the swipe share one
    /// ceiling and one set of quantities.
    let pricing: WithdrawPricing

    /// The flat withdrawal fee in the display currency, rounded half-up to the smallest unit.
    let feeMicros: Int64

    /// The flat withdrawal fee as the server charges it, in USDF quarks. Signing and the USDC
    /// figures use this, not the rounded ``feeMicros``.
    let fee: TokenAmount

    /// Each balance's token quarks by planner id, for the balances the server answered.
    var holdings: [String: UInt64]

    /// Each balance's currency name by planner id, for the Breakdown rows.
    var names: [String: String]

    /// Each balance's currency icon by planner id, for the balances that have one. Dollars carries the
    /// icon the app shows for them elsewhere.
    var imageURLs: [String: URL]

    /// - Parameters:
    ///   - dollarsQuarks: The Dollars held, in USDF quarks.
    ///   - sources: Every balance but Dollars.
    ///   - holdings: What the server answered, or nil for exactly these balances.
    init(
        currency: CurrencyCode,
        rate: Rate,
        dollarsQuarks: UInt64,
        sources: [WithdrawSource],
        feeMicros: Int64,
        fee: TokenAmount,
        holdings: [String: UInt64]? = nil,
        names: [String: String] = [:],
        imageURLs: [String: URL] = [:]
    ) {
        self.currency = currency
        self.rate = rate
        self.pricing = WithdrawPricing(dollars: Self.dollarsID, dollarsQuarks: dollarsQuarks, sources: sources, fee: fee, rate: rate)
        self.feeMicros = feeMicros
        self.fee = fee
        self.holdings = holdings ?? Dictionary(
            [(Self.dollarsID, dollarsQuarks)] + sources.map { ($0.id, $0.tokenQuarks) },
            uniquingKeysWith: { $1 }
        )
        self.names = names
        self.imageURLs = imageURLs
    }

    /// The name a Breakdown row shows for `id`: "Dollars" for Dollars, else the currency's name.
    func name(of id: String) -> String {
        id == Self.dollarsID ? "Dollars" : (names[id] ?? id)
    }

    /// The icon a Breakdown row shows for `id`, or nil when the currency has none, which the row
    /// draws as its monogram.
    func imageURL(of id: String) -> URL? {
        imageURLs[id]
    }

    /// The display currency's fraction digits.
    var minorDigits: Int { currency.maximumFractionDigits }

    /// Micros per smallest unit of the display currency.
    var unitMicros: Int64 { Self.unitMicros(minorDigits: minorDigits) }

    /// How `amountMicros` would be funded as a send can run it, or nil when it can't be converted.
    func plan(amountMicros: Int64) -> WithdrawPricedPlan? {
        pricing.plan(amountMicros: amountMicros)
    }

    /// The plan review draws for `plan`: `plan` itself, or for one that fails preflight, the same
    /// amount planned without the preflight checks, so review shows the card a swipe would try. Nil
    /// when there is nothing to draw.
    func displayPlan(for plan: WithdrawPricedPlan) -> WithdrawPricedPlan? {
        switch plan.status {
        case .ok:
            return plan
        case .preflightFailed:
            let unchecked = pricing.plan(amountMicros: plan.amountMicros, allowsSmallSales: true)
            return unchecked?.status == .ok ? unchecked : nil
        case .overCeiling, .belowMinimum:
            return nil
        }
    }

    /// The USDF quarks `amountMicros` takes from balances in total at ``rate``, conversion fees and
    /// the flat fee included, rounded as the signed amount is. Nil without a usable rate.
    func amountQuarks(_ amountMicros: Int64) -> UInt64? {
        pricing.amountQuarks(amountMicros: amountMicros)
    }

    /// The USDC micros that arrive for `amountMicros`: the amount less its conversion fees (the send),
    /// less the exact flat fee, not the displayed amounts converted back. Nil when the fee isn't
    /// covered.
    func netUsdcMicros(amountMicros: Int64) -> Int64? {
        guard let plan = plan(amountMicros: amountMicros),
              let net = displayPlan(for: plan)?.netQuarks else { return nil }
        return Int64(exactly: net)
    }

    /// The terms a swipe on `plan` authorizes, or nil when they can't be signed.
    func reviewedTerms(plan: WithdrawPricedPlan) -> WithdrawReviewedTerms? {
        guard plan.status == .ok, plan.netQuarks != nil, let sendMicros = plan.sendMicros else { return nil }
        return WithdrawReviewedTerms(
            plan: plan,
            currency: currency,
            fx: rate.fx,
            amountMicros: plan.amountMicros,
            // What the amount entered takes at most. The send is this less the conversion fees.
            amountQuarks: plan.amountQuarks,
            sendQuarks: plan.sendQuarks,
            sendMicros: sendMicros,
            feeQuarks: plan.withdrawalFeeQuarks,
            feeMicros: feeMicros
        )
    }

    /// What Money offers for these balances before any amount is entered.
    var moneyState: WithdrawFundingPlan.MoneyState {
        plan(amountMicros: 0)?.moneyState ?? .zero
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

    /// `usdfQuarks` as display text, rounded half-up once from their exact value at ``rate``, as the
    /// approval compares them. Rounding to micros first can show one smallest unit more.
    func text(usdfQuarks: UInt64) -> String {
        let units = WithdrawPricing.displayUnits(usdfQuarks, at: rate)
        let (micros, overflow) = units.multipliedReportingOverflow(by: unitMicros)
        return text(micros: overflow ? .max : micros)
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

    /// `micros` as display text, rounded up to the smallest unit, so a minimum never reads lower
    /// than an amount it accepts.
    func ceiledText(micros: Int64) -> String {
        text(micros: (micros + unitMicros - 1) / unitMicros * unitMicros)
    }

    /// The flat fee as display text.
    var feeText: String { text(micros: feeMicros) }

    /// The same funds with only the Dollars to spend, for while no currency may be converted. The
    /// ceiling, the hint and every plan then stop at the Dollars held.
    var dollarsOnly: WithdrawEntryFunds {
        WithdrawEntryFunds(
            currency: currency,
            rate: rate,
            dollarsQuarks: pricing.dollarsQuarks,
            sources: [],
            feeMicros: feeMicros,
            fee: fee,
            holdings: holdings,
            names: names,
            imageURLs: imageURLs
        )
    }

    /// What a withdrawal may spend of these funds while `conversions` holds.
    func spendable(under conversions: WithdrawConversions) -> WithdrawEntryFunds {
        switch conversions {
        case .available: self
        case .paused: dollarsOnly
        }
    }

    // MARK: - Session -

    /// The funds the session holds now, or nil when the rate or the fee is unknown. A currency with
    /// no known supply can't be priced, so it counts as too small to use.
    ///
    /// - Parameter pins: The states sales are signed with, by mint. Their rate and supply win over
    ///   the stored ones, so a review is priced on the reserve its swipe is checked against.
    @MainActor
    static func current(
        session: Session,
        ratesController: RatesController,
        pins: [PublicKey: VerifiedState] = [:]
    ) -> WithdrawEntryFunds? {
        let currency = ratesController.balanceCurrency
        let rate = pins[.usdf]?.rate ?? ratesController.rateForBalanceCurrency()
        let wire: Double? = currency == .usd ? 1 : rate.wireValue
        // Without the flags the fee is unknown, and a review must never show or sign it as zero.
        guard rate.currency == currency, let wire, let usd = UsdRate(exchangeRate: wire),
              let fee = session.userFlags?.withdrawalFeeAmount,
              let feeUsdMicros = Int64(exactly: fee.quarks),
              let feeFiatMicros = usd.fiatMicros(floorOfUsdMicros: feeUsdMicros) else { return nil }

        var dollarsQuarks: UInt64 = 0
        var sources: [WithdrawSource] = []
        var names: [String: String] = [:]
        var imageURLs: [String: URL] = [:]
        var holdings: [String: UInt64] = [:]
        for stored in session.balances {
            names[stored.mint.base58] = stored.name
            imageURLs[stored.mint.base58] = stored.imageURL
            holdings[stored.mint.base58] = stored.quarks
            if stored.mint == .usdf {
                dollarsQuarks = stored.quarks
            } else {
                sources.append(WithdrawSource(
                    id: stored.mint.base58,
                    tokenQuarks: stored.quarks,
                    supplyQuarks: pins[stored.mint]?.supplyFromBonding ?? stored.supplyFromBonding,
                    sellFeeBps: Int64(LaunchpadFee.poolSellFeeBps(stored.sellFeeBps))
                ))
            }
        }

        return WithdrawEntryFunds(
            currency: currency,
            rate: rate,
            dollarsQuarks: dollarsQuarks,
            sources: sources,
            feeMicros: roundedHalfUpToUnit(feeFiatMicros, minorDigits: currency.maximumFractionDigits),
            fee: fee,
            holdings: holdings,
            names: names,
            imageURLs: imageURLs
        )
    }

    /// The funds after fetching the balances, the pools and the flat fee again, priced on the
    /// states sales are signed with. A review and its swipe both read this, so they can't disagree
    /// about where a figure came from. Throws when a fetch fails, or ``WithdrawTransportError`` when
    /// the answers can't be priced.
    ///
    /// - Parameters:
    ///   - calls: Where the fetches go, or nil for `session` itself.
    ///   - fetchHoldings: Fetches and stores the balances and returns the quarks answered for each
    ///     mint, or nil for the session's own fetch.
    @MainActor
    static func refreshed(
        session: Session,
        ratesController: RatesController,
        calls: (any WithdrawSessionCalls)? = nil,
        fetchHoldings: (@MainActor () async throws -> [PublicKey: UInt64])? = nil
    ) async throws -> WithdrawEntryFunds {
        let calls = calls ?? session
        _ = try await calls.refreshUserFlags()
        let fetched = if let fetchHoldings {
            try await fetchHoldings()
        } else {
            try await calls.fetchHoldings()
        }

        var pins: [PublicKey: VerifiedState] = [:]
        for mint in Set(session.balances.map(\.mint)).union([.usdf]) {
            pins[mint] = await ratesController.currentPinnedState(for: ratesController.balanceCurrency, mint: mint)
        }
        guard var funds = current(session: session, ratesController: ratesController, pins: pins) else {
            throw WithdrawTransportError.rateUnavailable
        }

        let answered = Dictionary(uniqueKeysWithValues: fetched.map { ($0.key.base58, $0.value) })
        // A row that wasn't stored, or that another fetch wrote, would mix two moments' balances.
        guard answered.allSatisfy({ mint, quarks in funds.holdings[mint] ?? 0 == quarks }) else {
            throw WithdrawTransportError.quoteChanged
        }
        for (mint, quarks) in funds.holdings where answered[mint] == nil {
            guard quarks == 0 else { throw WithdrawTransportError.quoteChanged }
            // Without the server's own answer, a cached zero is no evidence that a sale debited it.
            funds.holdings[mint] = nil
        }
        return funds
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
}
