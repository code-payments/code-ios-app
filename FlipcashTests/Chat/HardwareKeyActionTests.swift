//
//  HardwareKeyActionTests.swift
//  FlipcashTests
//

import SwiftUI
import Testing
import FlipcashUI
@testable import Flipcash

/// The per-key decisions behind the spec's hardware-keyboard rows. Row numbers match the spec's
/// test table; rows that hinge on UIKit (8, the soft Return) or on Android (20) are not here.
@Suite("Hardware key actions")
struct HardwareKeyActionTests {

    private func resolve(
        _ key: KeyEquivalent,
        _ modifiers: EventModifiers = [],
        phase: KeyPress.Phases = .down,
        marked: Bool = false,
        field: HardwareKeyField,
        handlesEscape: Bool = true
    ) -> HardwareKeyAction {
        HardwareKeyAction.resolve(
            key: key,
            modifiers: modifiers,
            phase: phase,
            hasMarkedText: marked,
            field: field,
            handlesEscape: handlesEscape
        )
    }

    // MARK: - Composer Return

    @Test("Rows 1, 5, 9: Enter submits when the composer can")
    func enterSubmits() {
        #expect(resolve(.return, field: .composer(canSubmit: true)) == .submit)
    }

    @Test("Cmd+Enter submits like Enter")
    func commandEnterSubmits() {
        #expect(resolve(.return, .command, field: .composer(canSubmit: true)) == .submit)
        #expect(resolve(.return, [.command, .shift], field: .composer(canSubmit: true)) == .submit)
    }

    @Test("Rows 3, 4, 6: Enter does nothing and types nothing when the composer can't submit")
    func enterWithNothingToSendIsSwallowed() {
        #expect(resolve(.return, field: .composer(canSubmit: false)) == .consume)
        #expect(resolve(.return, .command, field: .composer(canSubmit: false)) == .consume)
    }

    @Test("Row 2: Shift+Enter breaks the line, whether or not the composer can submit")
    func shiftEnterBreaksLine() {
        #expect(resolve(.return, .shift, field: .composer(canSubmit: true)) == .insertNewline)
        #expect(resolve(.return, .shift, field: .composer(canSubmit: false)) == .insertNewline)
    }

    @Test("Option+Enter is left to the field, which breaks the line itself")
    func optionEnterPassesThrough() {
        #expect(resolve(.return, .option, field: .composer(canSubmit: true)) == .passThrough)
    }

    @Test("Row 7: every key goes to the input method while it holds marked text")
    func markedTextGoesToInputMethod() {
        let composer = HardwareKeyField.composer(canSubmit: true)
        #expect(resolve(.return, marked: true, field: composer) == .passThrough)
        #expect(resolve(.return, .shift, marked: true, field: composer) == .passThrough)
        #expect(resolve(.tab, marked: true, field: composer) == .passThrough)
        #expect(resolve(.escape, marked: true, field: composer) == .passThrough)
        #expect(resolve(.return, marked: true, field: .multiline) == .passThrough)
    }

    @Test("Row 10: a held Enter submits once; its repeats are swallowed")
    func heldEnterSubmitsOnce() {
        let composer = HardwareKeyField.composer(canSubmit: true)
        #expect(resolve(.return, phase: .down, field: composer) == .submit)
        #expect(resolve(.return, phase: .repeat, field: composer) == .consume)
    }

    @Test("Key-up is never acted on")
    func keyUpPassesThrough() {
        #expect(resolve(.return, phase: .up, field: .composer(canSubmit: true)) == .passThrough)
        #expect(resolve(.escape, phase: .up, field: .composer(canSubmit: true)) == .passThrough)
    }

    // MARK: - Tab

    @Test("Rows 11, 16: Tab and Shift+Tab move focus out of a vertical field without typing a tab")
    func tabMovesFocus() {
        for field in [HardwareKeyField.composer(canSubmit: false), .multiline] {
            #expect(resolve(.tab, field: field) == .moveFocus(forward: true))
            #expect(resolve(.tab, .shift, field: field) == .moveFocus(forward: false))
            #expect(resolve(.tab, phase: .repeat, field: field) == .consume)
        }
    }

    @Test("Row 16: Tab in a single-line field is left to the system, which moves focus")
    func singleLineTabPassesThrough() {
        #expect(resolve(.tab, field: .singleLine) == .passThrough)
        #expect(resolve(.tab, .shift, field: .singleLine) == .passThrough)
    }

    // MARK: - Escape

    @Test("Rows 12–14: Escape is handled by a field that handles it")
    func escapeHandled() {
        #expect(resolve(.escape, field: .composer(canSubmit: true)) == .escape)
        #expect(resolve(.escape, field: .singleLine) == .escape)
        #expect(resolve(.escape, field: .multiline) == .escape)
        #expect(resolve(.escape, phase: .repeat, field: .singleLine) == .consume)
    }

    @Test("Row 15: Escape in a sheet's field is left to the system")
    func escapeInSheetPassesThrough() {
        #expect(resolve(.escape, field: .singleLine, handlesEscape: false) == .passThrough)
        #expect(resolve(.escape, field: .composer(canSubmit: true), handlesEscape: false) == .passThrough)
    }

    @Test("Row 12: Escape closes the attach panel first, even mid-edit")
    func escapeClosesAttachPanel() {
        #expect(ConversationComposer.escapeStep(isAttachPanelOpen: true, isEditing: false) == .closeAttachPanel)
        #expect(ConversationComposer.escapeStep(isAttachPanelOpen: true, isEditing: true) == .closeAttachPanel)
    }

    @Test("Row 13: Escape cancels an edit when the panel is closed")
    func escapeCancelsEdit() {
        #expect(ConversationComposer.escapeStep(isAttachPanelOpen: false, isEditing: true) == .cancelEdit)
    }

    @Test("Row 14: Escape drops focus when nothing is open")
    func escapeDropsFocus() {
        #expect(ConversationComposer.escapeStep(isAttachPanelOpen: false, isEditing: false) == .dropFocus)
    }

    // MARK: - Form fields

    @Test("Rows 17, 18: Return in a single-line field is left to its onSubmit")
    func singleLineReturnPassesThrough() {
        #expect(resolve(.return, field: .singleLine) == .passThrough)
    }

    @Test("Row 19: Return in a multi-line form field breaks the line")
    func multilineReturnBreaksLine() {
        #expect(resolve(.return, field: .multiline) == .insertNewline)
        #expect(resolve(.return, .shift, field: .multiline) == .insertNewline)
        #expect(resolve(.return, phase: .repeat, field: .multiline) == .insertNewline)
    }

    @Test("Other keys are never touched")
    func otherKeysPassThrough() {
        #expect(resolve(KeyEquivalent("a"), field: .composer(canSubmit: true)) == .passThrough)
        #expect(resolve(.space, field: .multiline) == .passThrough)
    }
}
