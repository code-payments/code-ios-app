//
//  ComposerClearTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import SwiftUI
import UIKit
import FlipcashCore
@testable import Flipcash

/// Verifies that clearing the composer on send empties the underlying `UITextView` synchronously
/// without dismissing the keyboard, so a second message typed immediately afterwards cannot
/// concatenate onto the sent one.
@MainActor
@Suite("Composer clear on send")
struct ComposerClearTests {

    @Test("Typing immediately after clearing does not concatenate onto the sent message")
    func immediateNextKeystrokeAfterClear_doesNotConcatenate() async throws {
        let host = try AttachPanelHost()
        defer { host.tearDown() }
        await host.settle()

        let textView = try #require(Self.textView(in: host.window))
        textView.becomeFirstResponder()
        await host.settle()

        textView.insertText("first message")
        await host.settle()
        #expect(host.composer.draft == "first message")

        // Mirror submit(): clear the model and sync the focused text view immediately, then type
        // a second message before SwiftUI's deferred updateUIView pass can run.
        host.composer.clear()
        textView.replaceTextNow(with: host.composer.draft)
        #expect(textView.text == "")

        textView.insertText("second message")
        await host.settle()

        #expect(textView.text == "second message")
        #expect(host.composer.draft == "second message")
    }

    @Test("Clearing while marked text is active unmarks and empties the text view without hiding the keyboard")
    func clearWithMarkedText_emptiesTextViewWithoutKeyboardHide() async throws {
        let host = try AttachPanelHost()
        defer { host.tearDown() }
        await host.settle()

        let textView = try #require(Self.textView(in: host.window))
        textView.becomeFirstResponder()
        await host.settle()

        textView.setMarkedText("first message", selectedRange: NSRange(location: 13, length: 0))
        await host.settle()
        #expect(textView.markedTextRange != nil)

        var hideCount = 0
        let hideToken = NotificationCenter.default.addObserver(
            forName: UIResponder.keyboardWillHideNotification, object: nil, queue: nil
        ) { _ in hideCount += 1 }
        defer { NotificationCenter.default.removeObserver(hideToken) }

        host.composer.clear()
        textView.replaceTextNow(with: host.composer.draft)

        #expect(textView.markedTextRange == nil)
        #expect(textView.text == "")
        #expect(textView.isFirstResponder)

        await host.settle()
        #expect(host.composer.draft == "")
        #expect(textView.text == "")
        #expect(hideCount == 0)
    }

    @Test("Ending an edit syncs the stashed draft into the text view immediately")
    func endEditing_syncsStashedDraft() async throws {
        let host = try AttachPanelHost()
        defer { host.tearDown() }
        await host.settle()

        let textView = try #require(Self.textView(in: host.window))
        textView.becomeFirstResponder()
        await host.settle()

        textView.insertText("unsent draft")
        await host.settle()
        #expect(host.composer.draft == "unsent draft")

        host.composer.beginEditing(messageID: MessageID(value: 7), stableID: "7", currentText: "original")
        await host.settle()
        #expect(textView.text == "original")

        host.composer.endEditing()
        textView.replaceTextNow(with: host.composer.draft)

        #expect(textView.text == "unsent draft")
        await host.settle()
        #expect(host.composer.draft == "unsent draft")
        #expect(textView.text == "unsent draft")
    }

    // MARK: - Helpers

    private static func textView(in view: UIView) -> UITextView? {
        if let textView = view as? UITextView { return textView }
        return view.subviews.lazy.compactMap(textView(in:)).first
    }
}
