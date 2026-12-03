//
//  HardwareKeyboardSmokeTests.swift
//  FlipcashUITests
//

import XCTest

/// Return from a hardware keyboard sends from the composer, Shift+Return breaks the line, and
/// Return with nothing to send types nothing. Escape can't be sent through XCUITest, so its rows
/// are covered by `HardwareKeyActionTests` alone.
///
/// `typeKey("\n")` is the key that arrives as a hardware Return; `typeKey(.return)` never reaches
/// the field.
///
/// **Prerequisites:** the `FLIPCASH_UI_TEST_ACCESS_KEY` account (XCTests) has a tip DM with Brandon
/// McAnsh. Every send goes there and nowhere else; without it, each test skips rather than fails.
@MainActor
final class HardwareKeyboardSmokeTests: BaseUITestCase {

    override var requiresAuthentication: Bool { true }

    private var conversation: ConversationUIScreen { ConversationUIScreen(app: app) }

    /// Rows 1 and 9: Return sends the draft, empties the field, and leaves focus in it, so the next
    /// keystrokes land in the composer without a tap.
    func testReturn_sendsAndKeepsFocus() throws {
        try openConversation()

        let message = Self.uniqueText("hw return")
        waitUntilHittableAndTap(conversation.messageField)
        conversation.messageField.typeText(message)
        conversation.messageField.typeKey("\n", modifierFlags: [])

        conversation.assertMessageDelivered(message)
        conversation.assertComposerCleared(of: message)

        let next = Self.uniqueText("still focused")
        app.typeText(next)
        XCTAssertEqual(
            conversation.draftValue, next,
            "Expected the composer to keep focus after Return sent, so typing reaches it"
        )
        conversation.clearDraft()
    }

    /// Row 2: Shift+Return puts a line break in the draft and sends nothing.
    func testShiftReturn_breaksTheLine() throws {
        try openConversation()

        waitUntilHittableAndTap(conversation.messageField)
        conversation.messageField.typeText("first")
        conversation.messageField.typeKey("\n", modifierFlags: .shift)
        conversation.messageField.typeText("second")

        XCTAssertEqual(conversation.draftValue, "first\nsecond")
        conversation.clearDraft()
    }

    /// Row 3: Return in an empty composer types nothing and sends nothing.
    func testReturnWithNothingToSend_typesNothing() throws {
        try openConversation()

        waitUntilHittableAndTap(conversation.messageField)
        conversation.messageField.typeKey("\n", modifierFlags: [])
        conversation.messageField.typeText("x")

        XCTAssertEqual(
            conversation.draftValue, "x",
            "Expected Return in an empty composer to type no line break and keep focus"
        )
        conversation.clearDraft()
    }

    // MARK: - Helpers

    /// Opens the DM with `TipsUIScreen.sendTargetName`, skipping the test when it is missing — the
    /// suite sends only there, so a missing DM is a missing fixture and not a defect.
    private func openConversation() throws {
        assertMainScreenReached()

        let chats = TipsUIScreen(app: app)
        chats.open(from: self)

        guard let row = chats.sendTargetDMRow(timeout: 30) else {
            throw XCTSkip("No DM with \(TipsUIScreen.sendTargetName) — skipping the hardware keyboard suite")
        }
        row.tap()

        XCTAssertTrue(
            conversation.messageField.waitForExistence(timeout: 30),
            "Expected the conversation's composer. On screen: [\(visibleText())]"
        )
        conversation.clearDraft()
    }

    /// A per-run body, so a field query can never match text left behind by an earlier run.
    private static func uniqueText(_ prefix: String) -> String {
        "\(prefix) \(Int(Date().timeIntervalSince1970 * 1000) % 1_000_000)"
    }
}
