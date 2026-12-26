//
//  WithdrawReviewModel.swift
//  Flipcash
//

import Foundation
import Observation
import FlipcashCore

/// Withdraw v2 review (§7 R), its Breakdown (§7 C) and the quote refresh (§7 D1).
///
/// The estimate is the client's own plan at current rates, so a refresh plans the same amount
/// again from freshly loaded funds. The new "Estimated to receive" is compared with the one on
/// screen before the refresh, both at the cents the card shows (Q45): up, or down by 1% or less,
/// updates in place (3.5b); a bigger drop redraws the card with the new figures and asks for
/// "Accept New Amount" before any swipe (3.5c). Submitting is a callback; this model sends nothing.
@MainActor
@Observable
final class WithdrawReviewModel {

    /// Where the quote is.
    enum Phase: Equatable {
        /// At rest (3.3/3.4, or 3.1/3.2 for Dollars only).
        case ready
        /// A refresh is running (3.5): the previous estimate stays and the swipe is disabled.
        case refreshing
        /// The new estimate landed in place (3.5b); the "Updated" pill shows for 2 s.
        case updated
        /// The new estimate is more than 1% lower (3.5c). The card already shows the new funds and
        /// plan; the swipe waits for Accept. Both figures are USDC micros at the cents shown.
        case dropped(previousMicros: Int64, newMicros: Int64)
    }

    /// The pill under the card.
    enum Pill: Equatable {
        case updating
        case updated
    }

    /// One Breakdown row (3.7): what is used of a currency's balance, its fee included.
    struct BreakdownRow: Equatable, Identifiable {
        let id: String
        let name: String
        /// What is taken from this currency, such as "$1.10".
        let amount: String
        /// The partly used balance as "$1.10 of $4.50", or nil for a row that takes all of it.
        var partialDetail: String? = nil
        /// The currency's icon, or nil for the monogram.
        var imageURL: URL? = nil
    }

    /// A swipe that arrived after the quote moved on, or while nothing may be submitted.
    struct SwipeRefused: Error {}

    /// How long the "Updated" pill stays.
    static let updatedPillDuration: Duration = .seconds(2)

    /// How long the changed digits roll.
    static let digitRollDuration: Duration = .milliseconds(180)

    let amountMicros: Int64
    let address: PublicKey

    private(set) var funds: WithdrawEntryFunds
    private(set) var plan: WithdrawPricedPlan?
    private(set) var phase: Phase = .ready

    /// Bumped whenever the quote changes, so the swipe is rebuilt at rest and any drag in progress
    /// is cancelled, and a swipe begun before the change can't submit.
    private(set) var swipeArm = 0

    /// Why the amount can't be sent now, or nil: the last quote failed to load, or its plan can't go
    /// ahead. A swipe then submits nothing and shows this again. The next quote that lands clears it.
    private(set) var refusal: WithdrawFailureRoute?

    /// Whether a fee on screen is no longer charged. Only a quote that lands clears it, so a failed
    /// load never re-arms the swipe on the old terms.
    private(set) var needsFreshTerms = false

    private var generation = 0

    /// What this review noted of the kept withdrawal before it read the balances it plans on.
    /// Attached to the terms a swipe submits.
    @ObservationIgnored private var noted: WithdrawInterruptedSwipe.Noted?

    @ObservationIgnored private let keptNote: @MainActor () -> WithdrawInterruptedSwipe.Noted?
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let onRefused: @MainActor (WithdrawFailureRoute) -> Void
    @ObservationIgnored private let onSubmit: @MainActor (WithdrawReviewedTerms, PublicKey) async throws -> Void
    @ObservationIgnored private var pillTask: Task<Void, Never>?

    /// - Parameters:
    ///   - onRefused: Shows why the amount can't be sent: when a refresh first finds out, and again
    ///     on each swipe until a quote lands.
    ///   - onSubmit: Gets the terms on screen and the address when a swipe completes.
    ///   - noted: What the kept withdrawal looked like before `funds` was read.
    ///   - keptNote: Reads that again, before a requote reads its funds.
    init(
        amountMicros: Int64,
        address: PublicKey,
        funds: WithdrawEntryFunds,
        noted: WithdrawInterruptedSwipe.Noted? = nil,
        keptNote: @escaping @MainActor () -> WithdrawInterruptedSwipe.Noted? = { nil },
        clock: any Clock<Duration> = ContinuousClock(),
        onRefused: @escaping @MainActor (WithdrawFailureRoute) -> Void = { _ in },
        onSubmit: @escaping @MainActor (WithdrawReviewedTerms, PublicKey) async throws -> Void
    ) {
        self.amountMicros = amountMicros
        self.address = address
        self.funds = funds
        self.noted = noted
        self.keptNote = keptNote
        self.clock = clock
        self.onRefused = onRefused
        self.onSubmit = onSubmit
        self.plan = funds.plan(amountMicros: amountMicros)
        self.refusal = Self.refusal(amountMicros: amountMicros, funds: funds)
    }

    /// Why `amountMicros` can't be withdrawn from `funds`, or nil when it can.
    static func refusal(amountMicros: Int64, funds: WithdrawEntryFunds) -> WithdrawFailureRoute? {
        switch funds.plan(amountMicros: amountMicros)?.status {
        case .ok:
            nil
        case .belowMinimum:
            .feeExceedsAmount(onlyDone: funds.moneyState == .atOrBelowFee, feeText: funds.feeText)
        case .overCeiling, .preflightFailed, nil:
            .balanceChanged
        }
    }

    // MARK: - Card -

    /// The plan the card and the Breakdown draw: ``plan``, or for a plan that fails preflight the
    /// same plan before preflight. A swipe on such a plan submits nothing.
    var displayPlan: WithdrawPricedPlan? {
        plan.flatMap { funds.displayPlan(for: $0) }
    }

    /// Which card review shows, or nil when the amount can't be planned.
    var card: WithdrawFundingPlan.Card? { displayPlan?.card }

    /// Whether the quote can refresh: only the mixed card carries an estimate (Q45).
    var isRefreshable: Bool { card == .mixed }

    /// "Withdrawal amount": the amount entered.
    var amountText: String { funds.text(micros: amountMicros) }

    /// "Conversion fees": the sum of the sell fees, taken out of the amount. Read as the amount less
    /// the send, each in whole smallest units, so the rows add up on screen.
    var conversionFeesText: String {
        guard let plan = displayPlan else { return funds.text(usdfQuarks: 0) }
        guard let units = plan.conversionFeeMinorUnits else { return funds.text(usdfQuarks: plan.conversionFeeQuarks) }
        return funds.text(micros: units * funds.unitMicros)
    }

    /// "Less fee": the flat withdrawal fee.
    var feeText: String { funds.feeText }

    /// The result row's label: "You receive" on Dollars only, "Estimated to receive" when anything
    /// converts.
    var receiveLabel: String {
        card == .mixed ? "Estimated to receive" : "You receive"
    }

    /// The estimate on screen in USDC micros: the send, the amount less its conversion fees, less the
    /// exact flat fee.
    var displayedEstimateMicros: Int64? {
        guard displayPlan?.receiveMicros != nil else { return nil }
        return funds.netUsdcMicros(amountMicros: amountMicros)
    }

    /// The result row's value, as "$9.98 USDC".
    var receiveText: String {
        Self.usdcText(displayedEstimateMicros ?? 0)
    }

    /// The address in full.
    var addressText: String { address.base58 }

    /// The conversion fee rate the tray names, as "1%", from the plan's conversion legs.
    var conversionRateText: String {
        let bps = displayPlan?.legs.first(where: \.conversion)?.sellFeeBps ?? Int64(LaunchpadFee.houseSellFeeBps)
        return Self.percentText(bps: bps)
    }

    /// The Breakdown rows: Dollars first, then the other currencies from the smallest balance up.
    /// Each row reads what is taken from that currency before its fee, in whole smallest units, so
    /// the rows add up to the withdrawal amount. Only the last row can be partial, and it reads
    /// "$1.10 of $4.50", the balance's whole value before the fee.
    var breakdownRows: [BreakdownRow] {
        (displayPlan?.legs ?? []).map { leg in
            let used = leg.breakdownMinorUnits.map { funds.text(micros: $0 * funds.unitMicros) }
                ?? funds.text(usdfQuarks: leg.takenQuarks)
            return BreakdownRow(
                id: leg.source,
                name: funds.name(of: leg.source),
                amount: used,
                partialDetail: leg.partial ? "\(used) of \(funds.text(usdfQuarks: leg.balanceQuarks))" : nil,
                imageURL: funds.imageURL(of: leg.source)
            )
        }
    }

    // MARK: - Quote -

    /// The pill under the card, or nil.
    var pill: Pill? {
        switch phase {
        case .refreshing: isRefreshable ? .updating : nil
        case .updated: .updated
        case .ready, .dropped: nil
        }
    }

    /// Whether 3.5c stands: the callout and "Accept New Amount" replace the swipe.
    var requiresAccept: Bool {
        if case .dropped = phase { return true }
        return false
    }

    /// Whether the irreversibility warning shows: on every card except 3.5c.
    var showsWarning: Bool { !requiresAccept }

    /// The 3.5c callout body.
    var dropMessage: String? {
        guard case let .dropped(previous, new) = phase else { return nil }
        return "Updated from \(Self.usdcAmountText(previous)) to \(Self.usdcText(new)) (-\(Self.usdcAmountText(previous - new))). Accept the new amount to continue."
    }

    /// Whether the swipe takes a drag: at rest or just updated. With a ``refusal`` it still does, so
    /// the swipe can say why instead of standing disabled with no reason. While it
    /// ``needsFreshTerms`` it doesn't.
    var canSwipe: Bool {
        switch phase {
        case .ready, .updated: return !needsFreshTerms
        case .refreshing, .dropped: return false
        }
    }

    /// Stops the swipe until fresh terms land, because a fee on screen is no longer charged.
    func requireFreshTerms() {
        needsFreshTerms = true
    }

    /// Plans the amount again from `load`'s funds and lands the new estimate. Does nothing on a
    /// Dollars-only review that isn't waiting for fresh terms, during a refresh, or while 3.5c waits
    /// for Accept. When `load` throws or
    /// the new plan can't go ahead, the previous figures stay under a ``refusal``.
    func refresh(load: @MainActor () async throws -> WithdrawEntryFunds) async {
        guard isRefreshable || needsFreshTerms else { return }
        switch phase {
        case .refreshing, .dropped: return
        case .ready, .updated: break
        }
        let wasRefused = refusal != nil
        await requote(load: load)
        if let refusal, !wasRefused { onRefused(refusal) }
    }

    /// Plans the amount again whatever the card and phase are, for a tray's "Try Again" or "Review
    /// Again". The new estimate lands as a refresh's does; a Dollars-only card, which carries no
    /// estimate, just shows its new figures. The caller reads ``refusal``.
    func requote(load: @MainActor () async throws -> WithdrawEntryFunds) async {
        let previous = Self.displayedCents(displayedEstimateMicros ?? 0)
        let hadEstimate = isRefreshable

        generation += 1
        let run = generation
        pillTask?.cancel()
        phase = .refreshing
        swipeArm += 1

        let notedBeforeLoad = keptNote()
        let fresh: WithdrawEntryFunds
        do {
            fresh = try await load()
        } catch {
            guard run == generation else { return }
            phase = .ready
            refusal = .rateUnavailable
            return
        }
        guard run == generation else { return }

        let freshRefusal = Self.refusal(amountMicros: amountMicros, funds: fresh)
        guard freshRefusal == nil,
              let freshPlan = fresh.plan(amountMicros: amountMicros),
              let freshReceive = fresh.netUsdcMicros(amountMicros: amountMicros) else {
            phase = .ready
            refusal = freshRefusal ?? .balanceChanged
            return
        }

        let estimate = Self.displayedCents(freshReceive)
        swipeArm += 1
        refusal = nil
        needsFreshTerms = false
        funds = fresh
        noted = notedBeforeLoad
        plan = freshPlan
        guard hadEstimate || isRefreshable else {
            phase = .ready
            return
        }
        switch WithdrawQuoteLanding(previousMicros: previous, newMicros: estimate) {
        case .updated:
            phase = .updated
            schedulePillEnd(run: run)
        case .dropped:
            phase = .dropped(previousMicros: previous, newMicros: estimate)
        }
    }

    /// "Accept New Amount": the card already shows the new figures, so this only re-arms the swipe,
    /// at rest, for a fresh drag.
    func acceptNewAmount() {
        guard case .dropped = phase else { return }
        phase = .ready
        swipeArm += 1
    }

    /// The swipe finished. Refused unless `arm` is the swipe on screen now and the review can be
    /// submitted; otherwise hands the exact terms on screen to `onSubmit`.
    func commitSwipe(arm: Int) async throws {
        guard arm == swipeArm, canSwipe else { throw SwipeRefused() }
        guard refusal == nil, let plan, var terms = funds.reviewedTerms(plan: plan) else {
            onRefused(refusal ?? .balanceChanged)
            throw SwipeRefused()
        }
        terms.noted = noted
        try await onSubmit(terms, address)
    }

    private func schedulePillEnd(run: Int) {
        let clock = self.clock
        pillTask = Task { [weak self] in
            do {
                try await clock.sleep(for: Self.updatedPillDuration)
            } catch {
                return
            }
            guard let self, self.generation == run, self.phase == .updated else { return }
            self.phase = .ready
        }
    }

    // MARK: - Text -

    /// `micros` of USDC rounded half-up to the cent, the precision the card shows, so a sub-cent
    /// move that leaves the figure unchanged on screen never counts as a drop (Q45).
    static func displayedCents(_ micros: Int64) -> Int64 {
        (micros + 5_000) / 10_000 * 10_000
    }

    /// `micros` of USDC as "$9.50", rounded half-up to the cent.
    static func usdcAmountText(_ micros: Int64) -> String {
        CollectionFundingDisplay.amountText(micros: micros, currency: .usd)
    }

    /// `micros` of USDC as "$9.50 USDC".
    static func usdcText(_ micros: Int64) -> String {
        "\(usdcAmountText(micros)) USDC"
    }

    /// `bps` as a percentage with no trailing zeros, as "1%" or "2.5%".
    static func percentText(bps: Int64) -> String {
        let whole = bps / 100
        let rest = bps % 100
        guard rest != 0 else { return "\(whole)%" }
        let fraction = rest % 10 == 0 ? "\(rest / 10)" : String(format: "%02lld", rest)
        return "\(whole).\(fraction)%"
    }
}
