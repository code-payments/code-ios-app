//
//  Regression_6900e1760283b4eb88e9674a.swift
//  Flipcash
//
//  Crash: ExchangedFiat.subtracting(fee:) throws feeLargerThanAmount
//         when USDF withdrawal fee exceeds a small entered amount.
//         The ViewModel guard only covered bonded tokens, allowing USDF
//         withdrawals to reach IntentWithdraw without fee validation.
//
//  Dollars now pass through the v2 amount gate before address entry.
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("Regression: 6900e17 – feeLargerThanAmount crash on USDF withdrawal", .bug("6900e1760283b4eb88e9674a"))
struct Regression_6900e17 {

    @Test("Dollars advance only above the fee", arguments: [
        (1_000_000, "0.46", false),
        (500_000, "5.00", true),
        (0, "0.46", true),
    ] as [(Int64, String, Bool)])
    func feeGate(fee: Int64, amount: String, advances: Bool) {
        let funds = WithdrawEntryFunds(
            currency: .usd, rate: .oneToOne, dollarsQuarks: 100_000_000,
            sources: [], feeMicros: fee, fee: TokenAmount(quarks: UInt64(fee), mint: .usdf)
        )
        var advanced = false
        let model = WithdrawAmountEntryModel(funds: funds) { _ in advanced = true }
        model.enteredAmount = amount
        model.next()
        #expect(advanced == advances)
        #expect(model.dialogItem?.title == (advances ? nil : "Withdrawal Amount Too Small"))
    }
}
