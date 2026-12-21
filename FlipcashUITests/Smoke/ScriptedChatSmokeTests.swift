//
//  ScriptedChatSmokeTests.swift
//  FlipcashUITests
//

#if DEBUG
import XCTest

/// Sends a group message against the app's in-process scripted server instead of production: the
/// first send fails UNAVAILABLE, and the retry delivers.
///
/// The `chat-send-retry` scenario answers every RPC, and the app stops on any call it does not
/// script, so a passing run shows the whole flow made no other call. The test never handles a
/// key: it opens the app's scripted login trigger, and the app signs in with a throwaway key it
/// makes and keeps in process memory.
final class ScriptedChatSmokeTests: BaseUITestCase {

    private static let scenarioArguments = ["--e2e-scenario", "chat-send-retry"]

    /// Matches `ScriptedMode.loginTriggerURL` in the app.
    private static let loginTriggerURL = URL(string: "flipcash://e2e-scripted-login")!

    override var additionalLaunchArguments: [String] { Self.scenarioArguments }

    func testSendFailsThenRetryDelivers() throws {
        try requireScriptedLaunch()
        app.open(Self.loginTriggerURL)
        allowPushNotificationsIfNeeded()
        assertMainScreenReached()

        let wallet = WalletScreen(app: app)
        wallet.open(from: self)
        let balance = NSPredicate(format: "label CONTAINS %@", "$25.00")
        XCTAssertEqual(
            XCTWaiter().wait(for: [XCTNSPredicateExpectation(predicate: balance, object: wallet.balanceHeader)], timeout: 30),
            .completed,
            "Expected the scripted $25.00 balance on Money, got '\(wallet.balanceHeader.label)'"
        )

        let chats = TipsUIScreen(app: app)
        chats.open(from: self)
        let group = app.buttons.matching(identifier: "chat-row-group").firstMatch
        XCTAssertTrue(group.waitForExistence(timeout: 30), "Expected the Scripted Group row")
        XCTAssertTrue(group.label.contains("Scripted Group"), "Expected the Scripted Group row, got '\(group.label)'")
        group.tap()

        let conversation = ConversationUIScreen(app: app)
        XCTAssertTrue(conversation.messageBubble("Welcome").waitForExistence(timeout: 30), "Expected the peer's Welcome message")

        conversation.sendMessage("Scripted hello", from: self)
        XCTAssertTrue(conversation.messageBubble("Scripted hello").waitForExistence(timeout: 15), "Expected the sent bubble")

        let failed = app.descendants(matching: .any)["Not Delivered. Tap to retry"].firstMatch
        XCTAssertTrue(failed.waitForExistence(timeout: 30), "Expected the failed receipt after the UNAVAILABLE send")
        XCTAssertFalse(conversation.deliveredReceipt.exists, "Expected no Delivered receipt before the retry")

        waitAndTap(failed)

        XCTAssertTrue(conversation.deliveredReceipt.waitForExistence(timeout: 30), "Expected Delivered after the retry")
        XCTAssertFalse(failed.exists, "Expected the failed receipt to clear after the retry")
    }

    /// Stops before the login trigger unless the app runs, launched with both scripted flags. An
    /// app the scenario did not arm ignores the trigger anyway; this keeps the test from relying
    /// on that.
    private func requireScriptedLaunch() throws {
        let arguments = app.launchArguments
        guard
            arguments.contains("--ui-testing"),
            let flag = arguments.firstIndex(of: Self.scenarioArguments[0]),
            arguments.indices.contains(flag + 1),
            arguments[flag + 1] == Self.scenarioArguments[1],
            app.state == .runningForeground
        else {
            throw NotArmed()
        }
    }

    /// Fails the test, rather than skipping it, when the app was not launched for the scenario.
    private struct NotArmed: Error, CustomStringConvertible {
        var description: String { "The app was not launched armed for the chat-send-retry scenario" }
    }
}
#endif
