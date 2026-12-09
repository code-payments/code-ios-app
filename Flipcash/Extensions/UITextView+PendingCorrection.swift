//
//  UITextView+PendingCorrection.swift
//  Flipcash
//

import UIKit

extension UITextView {
    /// Applies the correction the keyboard is still holding for the word at the cursor, so `text`
    /// includes it.
    ///
    /// The keyboard commits a correction when the word ends. Reporting a selection change ends it
    /// now, without moving the cursor or resigning focus.
    func acceptPendingCorrection() {
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.selectionDidChange(self)
    }

    /// Replaces the text view's content synchronously after committing any marked text (inline
    /// prediction, glide typing, IME composition).
    ///
    /// SwiftUI's multiline `TextField` pushes binding changes to its backing `UITextView` on a
    /// later render pass, and can coalesce or skip that write under an animated transaction or
    /// active marked text. Syncing the text view directly on submit ensures sent text cannot
    /// linger in the box or concatenate with the next message.
    func replaceTextNow(with newText: String) {
        if (text ?? "") != newText {
            // Set `text` before unmarking: calling `unmarkText()` while the old text is still in
            // place fires `textViewDidChange` with the old text and writes it back into SwiftUI's
            // draft binding after `composer.clear()`.
            text = newText
        }
        if markedTextRange != nil {
            unmarkText()
        }
        // Notify the keyboard that the text/selection moved so auto-cap and predictions reset for
        // the next message without resigning focus.
        inputDelegate?.selectionWillChange(self)
        inputDelegate?.selectionDidChange(self)
    }
}

extension UIApplication {
    /// The text view that is first responder in the key window, or `nil` when no text view has focus.
    var focusedTextView: UITextView? {
        currentKeyWindow?.firstResponderTextView
    }
}

private extension UIView {
    var firstResponderTextView: UITextView? {
        if let textView = self as? UITextView, textView.isFirstResponder { return textView }
        for subview in subviews {
            if let found = subview.firstResponderTextView { return found }
        }
        return nil
    }
}
