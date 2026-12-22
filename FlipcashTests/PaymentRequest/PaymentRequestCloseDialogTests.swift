//
//  PaymentRequestCloseDialogTests.swift
//  FlipcashTests
//

import Testing
import FlipcashUI
@testable import Flipcash

@MainActor
@Suite("Request details close confirmation")
struct PaymentRequestCloseDialogTests {

    @Test("The ••• button opens the Close Request? confirmation, not a menu")
    func confirmation_isNotAnOptionsMenu() {
        let item = DialogItem.closePaymentRequest {}

        #expect(item.title == "Close Request?")
        #expect(item.subtitle == "This will stop payments. Anyone who hasn't paid will be marked Didn't pay. Payments already made won't be affected.")
    }

    @Test("Close Request confirms, with Cancel after it")
    func confirmation_actions() {
        let item = DialogItem.closePaymentRequest {}

        #expect(item.actions.map(\.title) == ["Close Request", "Cancel"])
    }

    @Test("Only Close Request runs the close; Cancel does not")
    func confirmation_closeRunsHandlerCancelDoesNot() {
        var closes = 0
        let item = DialogItem.closePaymentRequest { closes += 1 }

        item.actions[1].action()
        #expect(closes == 0)

        item.actions[0].action()
        #expect(closes == 1)
    }
}
