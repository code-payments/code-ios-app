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
        let amount: String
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
    private(set) var plan: WithdrawFundingPlan?
    private(set) var phase: Phase = .ready

    /// Bumped whenever the quote changes, so the swipe is rebuilt at rest and any drag in progress
    /// is cancelled, and a swipe begun before the change can't submit.
    private(set) var swipeArm = 0

    /// Whether the last refreshed plan can't go ahead. The swipe stays disabled; what review shows
    /// for it belongs to the failure trays.
    private(set) var isBlocked = false

    private var generation = 0

    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let onSubmit: @MainActor (WithdrawReviewedTerms, PublicKey) async throws -> Void
    @ObservationIgnored private var pillTask: Task<Void, Never>?

    init(
        amountMicros: Int64,
        address: PublicKey,
        funds: WithdrawEntryFunds,
        clock: any Clock<Duration> = ContinuousClock(),
        onSubmit: @escaping @MainActor (WithdrawReviewedTerms, PublicKey) async throws -> Void
    ) {
        self.amountMicros = amountMicros
        self.address = address
        self.funds = funds
        self.clock = clock
        self.onSubmit = onSubmit
        self.plan = funds.plan(amountMicros: amountMicros)
    }

    // MARK: - Card -

    /// The plan the card and the Breakdown draw: ``plan``, or for a plan that fails preflight the
    /// same plan before preflight. The swipe stays disabled on such a plan.
    var displayPlan: WithdrawFundingPlan? {
        plan.flatMap { funds.displayPlan(for: $0, amountMicros: amountMicros) }
    }

    /// Which card review shows, or nil when the amount can't be planned.
    var card: WithdrawFundingPlan.Card? { displayPlan?.card }

    /// Whether the quote can refresh: only the mixed card carries an estimate (Q45).
    var isRefreshable: Bool { card == .mixed }

    /// "Withdrawal amount": the amount entered.
    var amountText: String { funds.text(micros: amountMicros) }

    /// "Conversion fees": the sum of the sell fees, paid on top of the amount.
    var conversionFeesText: String { funds.text(micros: displayPlan?.conversionFeeMicros ?? 0) }

    /// "Less fee": the flat withdrawal fee.
    var feeText: String { funds.feeText }

    /// The result row's label: "You receive" on Dollars only, "Estimated to receive" when anything
    /// converts.
    var receiveLabel: String {
        card == .mixed ? "Estimated to receive" : "You receive"
    }

    /// The estimate on screen in USDC micros: the signed amount less the exact flat fee.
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
    /// Only the last row can be partial, and it reads "$1.10 of $4.50".
    var breakdownRows: [BreakdownRow] {
        (displayPlan?.legs ?? []).map { leg in
            let used = funds.text(micros: leg.soldMicros)
            return BreakdownRow(
                id: leg.source,
                name: funds.name(of: leg.source),
                amount: leg.partial ? "\(used) of \(funds.text(micros: leg.balanceMicros))" : used
            )
        }
    }

    // MARK: - Quote -

    /// The pill under the card, or nil.
    var pill: Pill? {
        switch phase {
        case .refreshing: .updating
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

    /// Whether the swipe takes a drag: at rest or just updated, with a plan that can go ahead.
    var canSwipe: Bool {
        guard plan?.status == .ok, !isBlocked else { return false }
        switch phase {
        case .ready, .updated: return true
        case .refreshing, .dropped: return false
        }
    }

    /// Plans the amount again from `load`'s funds and lands the new estimate. Does nothing on a
    /// Dollars-only review, during a refresh, or while 3.5c waits for Accept. When `load` throws,
    /// the previous estimate stays and the swipe re-enables.
    func refresh(load: @MainActor () async throws -> WithdrawEntryFunds) async {
        guard isRefreshable, !isBlocked else { return }
        switch phase {
        case .refreshing, .dropped: return
        case .ready, .updated: break
        }
        guard let shown = displayedEstimateMicros else { return }
        let previous = Self.displayedCents(shown)

        generation += 1
        let run = generation
        pillTask?.cancel()
        phase = .refreshing
        swipeArm += 1

        let fresh: WithdrawEntryFunds
        do {
            fresh = try await load()
        } catch {
            guard run == generation else { return }
            phase = .ready
            return
        }
        guard run == generation else { return }

        guard let freshPlan = fresh.plan(amountMicros: amountMicros),
              freshPlan.status == .ok,
              let freshReceive = fresh.netUsdcMicros(amountMicros: amountMicros) else {
            phase = .ready
            isBlocked = true
            return
        }

        let estimate = Self.displayedCents(freshReceive)
        swipeArm += 1
        funds = fresh
        plan = freshPlan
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
        guard arm == swipeArm, canSwipe, let plan, let terms = funds.reviewedTerms(plan: plan) else {
            throw SwipeRefused()
        }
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
