//
//  RecipientRowPressHighlightTests.swift
//  FlipcashTests
//

import SwiftUI
import Testing
import UIKit
@testable import Flipcash

@MainActor
@Suite("Recipient row press highlight")
struct RecipientRowPressHighlightTests {

    @Test("A recipient row outside a highlighting list row keeps the plain button")
    func environment_default_noPressHandler() {
        #expect(EnvironmentValues().recipientRowPressHandler == nil)
    }

    @Test("Pressing a row draws the fill, and lifting the finger without a tap clears it")
    func showsFill_pressed() {
        #expect(RecipientRowPressHighlight.showsFill(isPressed: true, isOpening: false, isEnabled: true))
        #expect(!RecipientRowPressHighlight.showsFill(isPressed: false, isOpening: false, isEnabled: true))
    }

    @Test("A row opening its chat keeps the fill after the finger lifts")
    func showsFill_opening() {
        #expect(RecipientRowPressHighlight.showsFill(isPressed: false, isOpening: true, isEnabled: true))
    }

    @Test("Select mode never draws the press fill")
    func showsFill_selecting() {
        #expect(!RecipientRowPressHighlight.showsFill(isPressed: true, isOpening: false, isEnabled: false))
        #expect(!RecipientRowPressHighlight.showsFill(isPressed: false, isOpening: true, isEnabled: false))
    }

    @Test("Only a scroll, a swipe, or a context-menu hold ends the press before the finger lifts")
    func touchDown_preventedOnlyByPanAndLongPress() {
        let recognizer = RecipientRowTouchDownRecognizer { _ in }

        #expect(recognizer.canBePrevented(by: UIPanGestureRecognizer()))
        #expect(recognizer.canBePrevented(by: UILongPressGestureRecognizer()))
        #expect(!recognizer.canBePrevented(by: UITapGestureRecognizer()))
        #expect(!recognizer.canPrevent(UIPanGestureRecognizer()))
    }

    @Test("The touch-down recognizer never takes touches from the row or the list")
    func touchDown_passesTouchesThrough() {
        let recognizer = RecipientRowTouchDownRecognizer { _ in }

        #expect(!recognizer.cancelsTouchesInView)
        #expect(!recognizer.delaysTouchesBegan)
        #expect(!recognizer.delaysTouchesEnded)
    }

    @Test("Tapping a row keeps its fill on while the chat opens")
    func handler_setsOpening() {
        let press = RecipientRowPress()
        let handler = RecipientRowPressHandler(press: press, isEnabled: true)

        handler()

        #expect(press.isOpening)
    }

    @Test("Leaving the row clears both the press and the open")
    func press_clear() {
        let press = RecipientRowPress()
        press.isPressed = true
        press.isOpening = true

        press.clear()

        #expect(!press.isPressed)
        #expect(!press.isOpening)
    }

    @Test("Resetting the recognizer releases the press")
    func touchDown_resetReleases() {
        var presses: [Bool] = []
        let recognizer = RecipientRowTouchDownRecognizer { presses.append($0) }

        recognizer.reset()

        #expect(presses == [false])
    }
}
