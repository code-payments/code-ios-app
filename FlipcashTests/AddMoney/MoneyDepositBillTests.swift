//
//  MoneyDepositBillTests.swift
//  FlipcashTests
//

import Foundation
import Testing
@testable import Flipcash
import FlipcashCore

@Suite("Money deposit bill rate")
struct MoneyDepositBillTests {

    @Test("A usable wire rate restates the bill in the balance currency")
    func usableRate() {
        let bill = MoneyDepositBill.rate(display: .cad, wireRate: 1.4325)
        #expect(bill.currency == .cad)
        #expect(bill.usdRate == 1.4325)
    }

    @Test("A USD balance restates at one")
    func usdBalance() {
        let bill = MoneyDepositBill.rate(display: .usd, wireRate: 1)
        #expect(bill.currency == .usd)
        #expect(bill.usdRate == 1)
    }

    @Test("No rate held restates at USD 1:1")
    func noRate() {
        let bill = MoneyDepositBill.rate(display: .cad, wireRate: nil)
        #expect(bill.currency == .usd)
        #expect(bill.usdRate == 1)
    }

    @Test(
        "A rate that is zero, not finite, or past the quote's range restates at USD 1:1",
        arguments: [0.0, -1.0, Double.nan, Double.infinity, 1e300]
    )
    func unusableRate(_ rate: Double) {
        let bill = MoneyDepositBill.rate(display: .cad, wireRate: rate)
        #expect(bill.currency == .usd)
        #expect(bill.usdRate == 1)
    }
}
