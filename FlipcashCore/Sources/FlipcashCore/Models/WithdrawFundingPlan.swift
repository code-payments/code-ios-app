//
//  WithdrawFundingPlan.swift
//  FlipcashCore
//

import Foundation

/// The states of a Withdraw v2 plan, which ``WithdrawPricing`` builds as a ``WithdrawPricedPlan``.
public enum WithdrawFundingPlan {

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
        /// The plan can't run as built: see ``WithdrawFundingPlan/PreflightFailure``. Checked after
        /// ``belowMinimum``.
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
}
