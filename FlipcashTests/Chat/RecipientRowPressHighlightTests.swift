//
//  RecipientRowPressHighlightTests.swift
//  FlipcashTests
//

import SwiftUI
import Testing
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
}
