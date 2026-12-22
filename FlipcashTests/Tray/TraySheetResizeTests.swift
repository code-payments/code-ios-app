//
//  TraySheetResizeTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
@testable import FlipcashUI

/// How the invisible sheet's detent follows a card that changes height. A shrinking card keeps the
/// taller detent until its spring settles, so the sheet never clips it, except while the keyboard
/// is up: a held detent too tall to sit above the keyboard takes the sheet to full height and full
/// width, which shows as a backdrop reaching the status bar until the held shrink pops it back.
@Suite("Tray sheet resize")
struct TraySheetResizeTests {

    @Test("A growing card shows the taller detent at once, with nothing held")
    func growthShowsAtOnce() {
        let plan = TraySheetResize.plan(to: 600, overshoot: 0, shown: 300, keyboardIsUp: false)
        #expect(plan == TraySheetResize(showNow: 600, shrinkLater: nil))
    }

    @Test("A shrinking card keeps the taller detent until its spring settles")
    func shrinkIsHeld() {
        let plan = TraySheetResize.plan(to: 280, overshoot: 0, shown: 620, keyboardIsUp: false)
        #expect(plan == TraySheetResize(showNow: nil, shrinkLater: 280))
    }

    @Test("A bouncy growth shows room for the overshoot, then shrinks to the card")
    func overshootIsHeld() {
        let plan = TraySheetResize.plan(to: 600, overshoot: 12, shown: 300, keyboardIsUp: false)
        #expect(plan == TraySheetResize(showNow: 612, shrinkLater: 600))
    }

    @Test("With the keyboard up, a shrinking card shrinks the detent at once")
    func shrinkWithKeyboardIsImmediate() {
        let plan = TraySheetResize.plan(to: 280, overshoot: 0, shown: 620, keyboardIsUp: true)
        #expect(plan == TraySheetResize(showNow: 280, shrinkLater: nil))
    }

    @Test("With the keyboard up, a growing card waits for the keyboard to leave, with no overshoot")
    func growthWithKeyboardWaitsForKeyboard() {
        let plan = TraySheetResize.plan(to: 600, overshoot: 12, shown: 300, keyboardIsUp: true)
        #expect(plan == TraySheetResize(showNow: nil, shrinkLater: nil, growOnKeyboardHide: 600))
    }

    @Test("A card already at the shown height changes nothing")
    func sameHeightChangesNothing() {
        let plan = TraySheetResize.plan(to: 300, overshoot: 0, shown: 300, keyboardIsUp: true)
        #expect(plan == TraySheetResize(showNow: nil, shrinkLater: nil))
    }

    @Test("A keyboard that arrives during a held shrink flushes it")
    func keyboardFlushesHeldShrink() {
        #expect(TraySheetResize.heightOnKeyboard(card: 280, shown: 620, isUp: true) == 280)
    }

    @Test("A keyboard that leaves, or nothing held, changes nothing")
    func keyboardWithoutHeldShrinkChangesNothing() {
        #expect(TraySheetResize.heightOnKeyboard(card: 280, shown: 620, isUp: false) == nil)
        #expect(TraySheetResize.heightOnKeyboard(card: 280, shown: 280, isUp: true) == nil)
    }

    @Test("A keyboard that leaves while a growth waits shows the taller card")
    func keyboardLeavingShowsWaitingGrowth() {
        #expect(TraySheetResize.heightOnKeyboard(card: 620, shown: 280, isUp: false) == 620)
    }

    @Test("A keyboard that leaves with the detent at the card changes nothing")
    func keyboardLeavingAtCardHeightChangesNothing() {
        #expect(TraySheetResize.heightOnKeyboard(card: 280, shown: 280, isUp: false) == nil)
    }
}
