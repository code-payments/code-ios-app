//
//  WithdrawFundingPlan.swift
//  FlipcashCore
//

import Foundation

/// How much a Withdraw v2 amount can be, and how it is funded from the user's balances.
///
/// Amounts are integer fiat micros in the display currency, as in ``planCollectionFunding``, so the
/// figures match Android's to the micro. The shared cases are `test-vectors/withdraw_v2.json`.
public struct WithdrawFundingPlan: Equatable, Sendable {

    /// What Money offers before any amount is entered.
    public enum MoneyState: Equatable, Sendable {
        /// Nothing is spendable in any currency.
        case zero
        /// Something is spendable, but no more than the flat withdrawal fee.
        case atOrBelowFee
        /// More than the flat withdrawal fee is spendable.
        case spendable
    }

    /// Whether the entered amount can go ahead.
    public enum Status: Equatable, Sendable {
        /// The amount is within the ceiling and covers the fee plus the smallest unit.
        case ok
        /// The amount is more than the balances can deliver. Checked before ``belowMinimum``.
        case overCeiling
        /// The amount does not cover the flat fee plus one smallest unit.
        case belowMinimum
        /// The plan can't run as built: see ``WithdrawFundingPlan/failure``. Checked after
        /// ``belowMinimum``, and only by ``planWithdrawExecution``.
        case preflightFailed
    }

    /// Why a plan can't run, found before any conversion starts.
    public enum PreflightFailure: Equatable, Sendable {
        /// A conversion would sell less than one smallest unit, which no swap accepts. The sale is
        /// never raised to the minimum or skipped. Checked first.
        case legBelowMinimum(source: String, soldMicros: Int64, minimumMicros: Int64)
        /// The Dollars read at preflight are less than the plan's Dollars row needs.
        case dollarsInsufficient(neededMicros: Int64, refreshedMicros: Int64)
    }

    /// Which review card the plan shows.
    public enum Card: Equatable, Sendable {
        /// Dollars alone fund the withdrawal.
        case dollarsOnly
        /// At least one other currency is converted.
        case mixed
    }

    /// One source's part of the plan.
    public struct Leg: Equatable, Sendable {
        /// The id of the currency the leg draws on.
        public let source: String
        /// Whether the leg converts a currency into Dollars rather than spending Dollars.
        public let conversion: Bool
        /// The amount used of the source's balance, its fee included, in micros.
        public let soldMicros: Int64
        /// The conversion fee taken out of `soldMicros`, in micros.
        public let feeMicros: Int64
        /// What the leg puts toward the withdrawal, in micros.
        public let deliveredMicros: Int64
        /// The conversion fee rate the leg paid, in basis points.
        public let sellFeeBps: Int64
        /// The source's balance before the withdrawal, in micros.
        public let balanceMicros: Int64
        /// Whether the leg uses only part of its balance. Only the last leg can be partial.
        public let partial: Bool
    }

    /// The most that can be entered: the balances in full, before any conversion fee, with dust
    /// left out. The amount entered is the total taken from the balances, so the fees come out of it.
    public let ceilingMicros: Int64
    /// What the send must cover: the flat fee plus one smallest unit. The send is the amount less
    /// the conversion fees, so the amount itself must be at least this much more than those fees.
    public let minimumMicros: Int64
    /// The smallest amount, in whole smallest units, that clears the minimum once its conversion
    /// fees are taken, or nil when no amount up to the ceiling does. It is searched over at most
    /// 10,000 candidates, the same limit as the pricing planner.
    public let minAmountMicros: Int64?
    /// What Money offers for these balances.
    public let moneyState: MoneyState
    /// Whether the entered amount can go ahead.
    public let status: Status
    /// The legs in funding order; empty unless ``status`` is ``Status/ok``.
    public let legs: [Leg]

    /// The review card, or nil unless ``status`` is ``Status/ok``.
    public var card: Card? {
        guard status == .ok else { return nil }
        return legs.contains(where: \.conversion) ? .mixed : .dollarsOnly
    }

    /// What the legs take from the balances, fees included, or nil unless ``status`` is
    /// ``Status/ok``. It equals the amount entered.
    public var grossMicros: Int64? {
        guard status == .ok else { return nil }
        return legs.reduce(0) { $0 + $1.soldMicros }
    }

    /// The sum of the conversion fees, or nil unless ``status`` is ``Status/ok``.
    public var conversionFeeMicros: Int64? {
        guard status == .ok else { return nil }
        return legs.reduce(0) { $0 + $1.feeMicros }
    }

    /// What is signed and moved: the amount less the conversion fees. Nil unless ``status`` is
    /// ``Status/ok``.
    public let sendMicros: Int64?

    /// What arrives in the wallet: the send less the flat fee. Nil unless ``status`` is
    /// ``Status/ok``.
    public let receiveMicros: Int64?

    /// The conversion legs that sell less than one smallest unit.
    ///
    /// Isolated pending review: the server refuses a swap under one minor unit, so no send can run
    /// such a leg as planned. The raw planner cases keep these legs and leave ``status`` at
    /// ``Status/ok``; what a withdrawal does about them is not decided here.
    public let legsBelowMinimumTransfer: [Leg]

    /// The ids of the balances too small to sell, sorted. Only ``planWithdrawExecution`` fills it.
    public var excludedSources: [String] = []

    /// Why the plan can't run, or nil unless ``status`` is ``Status/preflightFailed``.
    public var failure: PreflightFailure? = nil
}

/// Plans a Withdraw v2 amount of `amountMicros` against `balances`, with the flat
/// `withdrawalFeeMicros` taken from what arrives.
///
/// Dust (under half a smallest unit) is left out first. The ceiling is the balances in full,
/// before any conversion fee. The amount is the total taken from them: a plan spends Dollars first,
/// then the other currencies from the smallest balance to the largest, ties by id, each covering
/// only what is still needed, so only the last leg can be partial. Each conversion's fee comes out
/// of what it sells, half-up to the micro, so the send is the amount less those fees and what
/// arrives is the send less the flat fee.
///
/// Throws on the input ``planCollectionFunding`` rejects, and on a negative fee.
public func planWithdrawFunding(
    amountMicros: Int64,
    minorDigits: Int,
    withdrawalFeeMicros: Int64,
    dollars: String,
    balances: [CollectionFundingBalance]
) throws(CollectionFundingPlanError) -> WithdrawFundingPlan {
    guard amountMicros >= 0 else { throw .negativeAmount(amountMicros) }
    guard (0...6).contains(minorDigits) else { throw .invalidMinorDigits(minorDigits) }
    guard withdrawalFeeMicros >= 0 else { throw .negativeAmount(withdrawalFeeMicros) }
    var seen: Set<String> = []
    for balance in balances {
        guard balance.fiatMicros >= 0 else { throw .negativeBalance(id: balance.id, micros: balance.fiatMicros) }
        guard seen.insert(balance.id).inserted else { throw .duplicateBalance(id: balance.id) }
    }

    let unit = microsPerMinorUnit(minorDigits: minorDigits)
    let live = balances.filter { !isDust($0.fiatMicros, minorUnitMicros: unit) }

    let ceiling = live.reduce(Int64(0)) { $0 + $1.fiatMicros }
    let minimum = withdrawalFeeMicros + unit
    let deliverable = live.reduce(Int64(0)) { total, balance in
        total + spendableMicros(balance, paying: dollars, dollars: dollars)
    }

    let moneyState: WithdrawFundingPlan.MoneyState =
        ceiling == 0 ? .zero : (deliverable <= withdrawalFeeMicros ? .atOrBelowFee : .spendable)

    let minAmount = smallestWithdrawAmount(
        minimumMicros: minimum,
        ceilingMicros: ceiling,
        unit: unit,
        dollars: dollars,
        live: live
    )

    guard amountMicros <= ceiling else {
        return WithdrawFundingPlan(
            ceilingMicros: ceiling,
            minimumMicros: minimum,
            minAmountMicros: minAmount,
            moneyState: moneyState,
            status: .overCeiling,
            legs: [],
            sendMicros: nil,
            receiveMicros: nil,
            legsBelowMinimumTransfer: []
        )
    }

    let legs = withdrawLegs(amountMicros: amountMicros, dollars: dollars, live: live)
    let send = amountMicros - legs.reduce(Int64(0)) { $0 + $1.feeMicros }

    guard send >= minimum else {
        return WithdrawFundingPlan(
            ceilingMicros: ceiling,
            minimumMicros: minimum,
            minAmountMicros: minAmount,
            moneyState: moneyState,
            status: .belowMinimum,
            legs: [],
            sendMicros: nil,
            receiveMicros: nil,
            legsBelowMinimumTransfer: []
        )
    }

    return WithdrawFundingPlan(
        ceilingMicros: ceiling,
        minimumMicros: minimum,
        minAmountMicros: minAmount,
        moneyState: moneyState,
        status: .ok,
        legs: legs,
        sendMicros: send,
        receiveMicros: send - withdrawalFeeMicros,
        legsBelowMinimumTransfer: legs.filter { $0.conversion && $0.soldMicros < unit }
    )
}

/// Sizes the legs that take `amountMicros` from `live`: Dollars first, then the other currencies
/// from the smallest balance to the largest, ties by id. A balance within what is still needed is
/// used whole; the one that is not is the last leg and takes only what remains, so only the last
/// leg can be partial. A conversion's fee is its amount sold times the currency's rate, half-up.
private func withdrawLegs(
    amountMicros: Int64,
    dollars: String,
    live: [CollectionFundingBalance]
) -> [WithdrawFundingPlan.Leg] {
    let ordered = live.sorted { lhs, rhs in
        let lhsDollars = lhs.id == dollars
        let rhsDollars = rhs.id == dollars
        if lhsDollars != rhsDollars { return lhsDollars }
        if lhs.fiatMicros != rhs.fiatMicros { return lhs.fiatMicros < rhs.fiatMicros }
        return lhs.id < rhs.id
    }

    var remaining = amountMicros
    var legs: [WithdrawFundingPlan.Leg] = []
    for balance in ordered where remaining > 0 {
        let sold = min(balance.fiatMicros, remaining)
        let conversion = balance.id != dollars
        let bps = sellFeeBps(balance, dollars: dollars)
        let fee = conversion ? fundingHalfUp(sold, times: bps, over: 10_000) : 0
        legs.append(WithdrawFundingPlan.Leg(
            source: balance.id,
            conversion: conversion,
            soldMicros: sold,
            feeMicros: fee,
            deliveredMicros: sold - fee,
            sellFeeBps: bps,
            balanceMicros: balance.fiatMicros,
            partial: sold < balance.fiatMicros
        ))
        remaining -= sold
    }
    return legs
}

/// The smallest whole-minor-unit amount from the unit at or above `minimumMicros` up to the
/// ceiling whose send still clears the minimum, or nil when none does. Gives up after 10,000
/// candidates.
private func smallestWithdrawAmount(
    minimumMicros: Int64,
    ceilingMicros: Int64,
    unit: Int64,
    dollars: String,
    live: [CollectionFundingBalance]
) -> Int64? {
    let first = (minimumMicros + unit - 1) / unit
    let last = ceilingMicros / unit
    guard first <= last else { return nil }
    for units in first...min(last, first + 9_999) {
        let amount = units * unit
        let fees = withdrawLegs(amountMicros: amount, dollars: dollars, live: live)
            .reduce(Int64(0)) { $0 + $1.feeMicros }
        if amount - fees >= minimumMicros { return amount }
    }
    return nil
}

/// Plans a Withdraw v2 amount the way a send can run it, with `refreshedDollarsMicros` the Dollars
/// balance read before the first conversion (0 with none).
///
/// Only balances that can be sold count: Dollars at or above half a smallest unit, every other
/// currency at or above one smallest unit. The ceiling, the money state and the legs come from
/// ``planWithdrawFunding`` over those balances; the rest are listed in
/// ``WithdrawFundingPlan/excludedSources``. A plan that would otherwise be ``WithdrawFundingPlan/Status/ok``
/// then runs preflight over every leg before anything converts: a conversion selling under one
/// smallest unit fails first, then refreshed Dollars under the plan's Dollars row. A failed
/// preflight has no legs.
///
/// Throws what ``planWithdrawFunding`` throws, checked over every balance, the excluded ones too.
public func planWithdrawExecution(
    amountMicros: Int64,
    minorDigits: Int,
    withdrawalFeeMicros: Int64,
    dollars: String,
    balances: [CollectionFundingBalance],
    refreshedDollarsMicros: Int64
) throws(CollectionFundingPlanError) -> WithdrawFundingPlan {
    // Validates every balance, including the ones left out below.
    _ = try planWithdrawFunding(
        amountMicros: amountMicros,
        minorDigits: minorDigits,
        withdrawalFeeMicros: withdrawalFeeMicros,
        dollars: dollars,
        balances: balances
    )

    let unit = microsPerMinorUnit(minorDigits: minorDigits)
    let sellable: (CollectionFundingBalance) -> Bool = { balance in
        balance.id == dollars
            ? !isDust(balance.fiatMicros, minorUnitMicros: unit)
            : balance.fiatMicros >= unit
    }
    let excluded = balances.filter { !sellable($0) }.map(\.id).sorted()

    var plan = try planWithdrawFunding(
        amountMicros: amountMicros,
        minorDigits: minorDigits,
        withdrawalFeeMicros: withdrawalFeeMicros,
        dollars: dollars,
        balances: balances.filter(sellable)
    )
    plan.excludedSources = excluded
    guard plan.status == .ok else { return plan }

    let failure: WithdrawFundingPlan.PreflightFailure?
    if let short = plan.legs.first(where: { $0.conversion && $0.soldMicros < unit }) {
        failure = .legBelowMinimum(source: short.source, soldMicros: short.soldMicros, minimumMicros: unit)
    } else if let row = plan.legs.first(where: { $0.source == dollars }), refreshedDollarsMicros < row.soldMicros {
        failure = .dollarsInsufficient(neededMicros: row.soldMicros, refreshedMicros: refreshedDollarsMicros)
    } else {
        failure = nil
    }
    guard let failure else { return plan }

    var failed = WithdrawFundingPlan(
        ceilingMicros: plan.ceilingMicros,
        minimumMicros: plan.minimumMicros,
        minAmountMicros: plan.minAmountMicros,
        moneyState: plan.moneyState,
        status: .preflightFailed,
        legs: [],
        sendMicros: nil,
        receiveMicros: nil,
        legsBelowMinimumTransfer: []
    )
    failed.excludedSources = excluded
    failed.failure = failure
    return failed
}
