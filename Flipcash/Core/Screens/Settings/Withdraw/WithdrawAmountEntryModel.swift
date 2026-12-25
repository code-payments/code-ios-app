//
//  WithdrawAmountEntryModel.swift
//  Flipcash
//

import Foundation
import Observation
import FlipcashCore
import FlipcashUI

/// The Withdraw v2 amount screen: the entered amount, the "Enter up to" hint and when Next goes ahead.
@MainActor
@Observable
final class WithdrawAmountEntryModel {

    /// The screen's title.
    static let title = "Amount to Withdraw"

    /// The keypad's text, as `EnterAmountView` edits it.
    var enteredAmount: String = ""

    /// The dialog on screen, if any.
    var dialogItem: DialogItem?

    /// The balances and fee the amount is planned against.
    private(set) var funds: WithdrawEntryFunds

    @ObservationIgnored private let amountValidator: AmountValidator
    @ObservationIgnored private let onNext: (Int64) -> Void

    /// `onNext` receives the accepted amount in display-currency micros. `amountValidator` is the
    /// keypad parser; tests pass one with a fixed separator.
    init(funds: WithdrawEntryFunds, amountValidator: AmountValidator = AmountValidator(), onNext: @escaping (Int64) -> Void) {
        self.funds = funds
        self.amountValidator = amountValidator
        self.onNext = onNext
    }

    // MARK: - Derived -

    /// The entered amount in display-currency micros, floored; zero when empty or unparseable.
    var amountMicros: Int64 {
        guard let value = amountValidator.validate(enteredAmount), value > 0 else { return 0 }
        var scaled = value * 1_000_000
        var rounded = Decimal()
        NSDecimalRound(&rounded, &scaled, 0, .down)
        guard rounded <= Decimal(Int64.max) else { return Int64.max }
        return NSDecimalNumber(decimal: rounded).int64Value
    }

    /// The plan for the entered amount, or nil when the funds can't be planned.
    var plan: WithdrawPricedPlan? {
        funds.plan(amountMicros: amountMicros)
    }

    /// The ceiling hint, as "Enter up to $254.10": the whole balance before any conversion fee,
    /// floored to the smallest unit.
    var ceilingHint: String {
        "Enter up to \(funds.text(micros: ceilingHintMicros))"
    }

    /// The ceiling in whole smallest units, in micros.
    private var ceilingHintMicros: Int64 {
        (plan?.hintMinorUnits ?? 0) * funds.unitMicros
    }

    /// The minimum hint, shown for a positive amount whose send, the amount less its conversion fees,
    /// is below the flat fee plus one smallest unit. The figure is the smallest amount that passes.
    /// When no amount up to the ceiling passes, it falls back to the fee plus one smallest unit.
    var minimumHint: String? {
        guard amountMicros > 0, let plan, plan.status == .belowMinimum else { return nil }
        let figure = plan.minAmountMicros.map(funds.text(micros:)) ?? funds.ceiledText(micros: plan.minimumMicros)
        return "Minimum withdrawal \(figure)"
    }

    /// The text under the amount.
    var hint: String { minimumHint ?? ceilingHint }

    /// Whether the hint reads in the error colour: over the ceiling, or below the minimum.
    var hintIsError: Bool {
        guard amountMicros > 0, let plan else { return false }
        return plan.status != .ok
    }

    /// Whether Next takes taps: a positive amount no more than the ceiling. A positive amount below
    /// the minimum still goes ahead, so the tap can explain why it can't continue. An amount under the
    /// ceiling whose plan fails preflight goes ahead too; the swipe refuses it.
    var canProceed: Bool {
        guard amountMicros > 0, let plan else { return false }
        return plan.status != .overCeiling
    }

    /// The subtitle `EnterAmountView` draws. The ceiling goes in as a balance so the view prints its
    /// own "Enter up to" line and turns it red when Next is disabled.
    var subtitle: EnterAmountView.Subtitle {
        if let minimumHint { return .error(minimumHint) }
        let value = Decimal(ceilingHintMicros) / 1_000_000
        return .balanceWithLimit(ExchangedFiat(
            nativeAmount: FiatAmount(value: value, currency: funds.currency),
            rate: funds.rate
        ))
    }

    /// The currency and symbol the amount is drawn in, nil for USD and for currencies whose shared
    /// symbol already reads right.
    var displayOverride: EnterAmountView.DisplayOverride? {
        WithdrawEntryFunds.dollarPrefix(for: funds.currency).map {
            EnterAmountView.DisplayOverride(currency: funds.currency, symbol: $0)
        }
    }

    // MARK: - Actions -

    /// Plans the entered amount against `funds` from here on, keeping the amount.
    func update(funds: WithdrawEntryFunds) {
        self.funds = funds
    }

    /// Next: below the minimum it explains and stays; otherwise it hands the amount on.
    func next() {
        guard canProceed, let plan else { return }
        switch plan.status {
        case .belowMinimum:
            dialogItem = Self.tooSmallDialog
        case .ok, .preflightFailed:
            onNext(amountMicros)
        case .overCeiling:
            return
        }
    }

    // MARK: - Copy -

    /// The dialog for a positive amount that can't cover the fee.
    static var tooSmallDialog: DialogItem {
        .error(
            title: "Withdrawal Amount Too Small",
            subtitle: "Your withdrawal amount is too small to cover the fee. Please try a different amount"
        ) {
            .okay(kind: .standard)
        }
    }

    /// The tray Money shows when the balances can't cover the fee (1.1b).
    struct BelowFeeTrayCopy: Equatable, Identifiable {
        let title: String
        let message: String
        let primary: String
        let secondary: String

        var id: String { message }
    }

    /// The 1.1b tray's copy for `feeText`.
    static func belowFeeTray(feeText: String) -> BelowFeeTrayCopy {
        BelowFeeTrayCopy(
            title: "Balance Below Withdrawal Fee",
            message: "You need more than \(feeText) to withdraw to a Solana wallet. Add money to continue.",
            primary: "Add Money",
            secondary: "Not Now"
        )
    }
}
