//
//  HardwareKeyboard.swift
//  FlipcashUI
//

import SwiftUI
import UIKit

/// What a text field does with Return, Tab or Escape from a hardware keyboard.
nonisolated public enum HardwareKeyAction: Equatable, Sendable {
    /// Runs the field's send or save.
    case submit
    /// Puts a line break at the caret.
    case insertNewline
    /// Moves focus to the next field, or the previous one when `forward` is false.
    case moveFocus(forward: Bool)
    /// Runs the field's Escape handling.
    case escape
    /// Swallows the key and changes nothing.
    case consume
    /// Leaves the key to the field and the system.
    case passThrough
}

/// The kind of field a hardware key lands in, which decides what Return does.
nonisolated public enum HardwareKeyField: Equatable, Sendable {
    /// A message composer, whose Return sends when `canSubmit` is true.
    case composer(canSubmit: Bool)
    /// A multi-line form field, whose Return breaks the line.
    case multiline
    /// A single-line field, whose Return is its own `onSubmit`.
    case singleLine
}

nonisolated extension HardwareKeyAction {

    /// The action for `key` pressed with `modifiers` in `field`, given whether the field holds an
    /// input method's uncommitted text and whether the field handles Escape itself.
    public static func resolve(
        key: KeyEquivalent,
        modifiers: EventModifiers,
        phase: KeyPress.Phases,
        hasMarkedText: Bool,
        field: HardwareKeyField,
        handlesEscape: Bool
    ) -> HardwareKeyAction {
        // While an input method is composing, every key belongs to it: Return commits the
        // candidate and Escape cancels it.
        guard !hasMarkedText else { return .passThrough }
        guard phase == .down || phase == .repeat else { return .passThrough }
        let isRepeat = phase == .repeat

        switch key {
        case .return:
            // Option+Return already breaks the line in a vertical field and keeps focus.
            guard !modifiers.contains(.option) else { return .passThrough }
            switch field {
            case .composer(let canSubmit):
                if modifiers.contains(.shift) && !modifiers.contains(.command) {
                    return .insertNewline
                }
                // A held Return sends once: its repeats are swallowed rather than typed.
                if isRepeat { return .consume }
                return canSubmit ? .submit : .consume
            case .multiline:
                return .insertNewline
            case .singleLine:
                return .passThrough
            }
        case .tab:
            switch field {
            case .composer, .multiline:
                // A vertical field types a tab character by default; UIKit only moves focus out of
                // single-line fields.
                return isRepeat ? .consume : .moveFocus(forward: !modifiers.contains(.shift))
            case .singleLine:
                return .passThrough
            }
        case .escape:
            guard handlesEscape else { return .passThrough }
            return isRepeat ? .consume : .escape
        default:
            return .passThrough
        }
    }
}

extension View {

    /// Gives a message composer its hardware-keyboard keys: Return or Cmd+Return runs `submit`
    /// when `canSubmit`, and otherwise does nothing; Shift+Return breaks the line; Tab and
    /// Shift+Tab type nothing and call `onMoveFocus` with whether focus goes forward, keeping focus
    /// when it is `nil`; Escape runs `onEscape`, or is left to the system when it is `nil`.
    ///
    /// Focus stays in the field after Return, including the soft keyboard's, unless `submit`
    /// clears it.
    public func hardwareReturn(
        isFocused: FocusState<Bool>.Binding,
        canSubmit: Bool,
        submit: @escaping () -> Void,
        onMoveFocus: ((_ forward: Bool) -> Void)? = nil,
        onEscape: (() -> Void)? = nil
    ) -> some View {
        modifier(HardwareKeysModifier(
            field: .composer(canSubmit: canSubmit),
            handlesEscape: onEscape != nil,
            refocus: { if isFocused.wrappedValue { isFocused.wrappedValue = true } },
            perform: { action in
                switch action {
                case .submit:                           submit()
                case .moveFocus(let forward):           onMoveFocus?(forward)
                case .escape:                           onEscape?()
                case .insertNewline, .consume, .passThrough: break
                }
            }
        ))
    }

    /// Gives a field its hardware-keyboard focus keys, with focus held in `focus`: Escape clears
    /// focus and keeps the text, unless `escapeDropsFocus` is false. A multi-line field also
    /// breaks the line on Return and keeps focus, and swallows Tab, since a lone field has no
    /// other field to move to.
    public func hardwareKeyboardFocus(
        _ focus: FocusState<Bool>.Binding,
        isMultiline: Bool = false,
        escapeDropsFocus: Bool = true
    ) -> some View {
        modifier(HardwareKeysModifier(
            field: isMultiline ? .multiline : .singleLine,
            handlesEscape: escapeDropsFocus,
            refocus: isMultiline ? { if focus.wrappedValue { focus.wrappedValue = true } } : nil,
            perform: { action in
                switch action {
                case .escape:                           focus.wrappedValue = false
                case .submit, .moveFocus, .insertNewline, .consume, .passThrough: break
                }
            }
        ))
    }

    /// Gives the field focused at `value` its hardware-keyboard focus keys, with focus held in
    /// `focus`: Escape clears focus and keeps the text, unless `escapeDropsFocus` is false. A
    /// multi-line field also breaks the line on Return and keeps focus, and Tab and Shift+Tab move
    /// to `next` and `previous` instead of typing a tab character.
    public func hardwareKeyboardFocus<Value: Hashable>(
        _ focus: FocusState<Value?>.Binding,
        equals value: Value,
        previous: Value? = nil,
        next: Value? = nil,
        isMultiline: Bool = false,
        escapeDropsFocus: Bool = true
    ) -> some View {
        modifier(HardwareKeysModifier(
            field: isMultiline ? .multiline : .singleLine,
            handlesEscape: escapeDropsFocus,
            refocus: isMultiline ? { if focus.wrappedValue == value { focus.wrappedValue = value } } : nil,
            perform: { action in
                switch action {
                case .escape:
                    focus.wrappedValue = nil
                case .moveFocus(let forward):
                    if let target = forward ? next : previous {
                        focus.wrappedValue = target
                    }
                case .submit, .insertNewline, .consume, .passThrough:
                    break
                }
            }
        ))
    }
}

private struct HardwareKeysModifier: ViewModifier {

    let field: HardwareKeyField
    let handlesEscape: Bool
    /// Puts focus back after `onSubmit`, which a vertical field fires on Return before it resigns,
    /// unless the submit itself let focus go.
    let refocus: (() -> Void)?
    let perform: (HardwareKeyAction) -> Void

    @State private var locator = FocusedInputLocator()

    func body(content: Content) -> some View {
        content
            .onKeyPress(keys: [.return, .tab, .escape], phases: [.down, .repeat]) { press in
                let input = locator.focusedInput
                let action = HardwareKeyAction.resolve(
                    key: press.key,
                    modifiers: press.modifiers,
                    phase: press.phase,
                    hasMarkedText: input?.markedTextRange != nil,
                    field: field,
                    handlesEscape: handlesEscape
                )
                switch action {
                case .passThrough:
                    return .ignored
                case .consume:
                    return .handled
                case .insertNewline:
                    guard let input else { return .ignored }
                    input.insertText("\n")
                    return .handled
                case .submit, .moveFocus, .escape:
                    perform(action)
                    return .handled
                }
            }
            // Handling Return on key-down doesn't stop a vertical field from firing `onSubmit` and
            // resigning as the key comes up. Taking focus back in the same pass keeps it, with no
            // unfocused frame between.
            .onSubmit { refocus?() }
            .background {
                FocusedInputProbe(locator: locator)
                    .frame(width: 0, height: 0)
                    .accessibilityHidden(true)
            }
    }
}

/// Finds the focused text field or text view in the window a probe sits in. A window reached
/// through the probe works in the share extension, where `UIApplication.shared` is unavailable.
@MainActor
private final class FocusedInputLocator {

    weak var anchor: UIView?

    var focusedInput: (any UIView & UITextInput)? {
        anchor?.window.flatMap(Self.firstResponderInput(in:))
    }

    private static func firstResponderInput(in view: UIView) -> (any UIView & UITextInput)? {
        if view.isFirstResponder, let input = view as? any UIView & UITextInput { return input }
        for subview in view.subviews {
            if let found = firstResponderInput(in: subview) { return found }
        }
        return nil
    }
}

private struct FocusedInputProbe: UIViewRepresentable {

    let locator: FocusedInputLocator

    func makeUIView(context: Context) -> UIView {
        let view = UIView()
        view.isUserInteractionEnabled = false
        locator.anchor = view
        return view
    }

    func updateUIView(_ view: UIView, context: Context) {
        locator.anchor = view
    }
}
