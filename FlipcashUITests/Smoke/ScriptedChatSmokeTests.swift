//
//  ScriptedChatSmokeTests.swift
//  FlipcashUITests
//

import XCTest

/// Sends a group message against the app's in-process scripted server instead of production: the
/// first send fails UNAVAILABLE, and the retry delivers.
///
/// The `chat-send-retry` scenario answers every RPC, and the app stops on any call it does not
/// script, so a passing run shows the whole flow made no other call. The account is a throwaway
/// key generated per run; the server never checks it and nothing it signs leaves the device.
final class ScriptedChatSmokeTests: BaseUITestCase {

    override var additionalLaunchArguments: [String] { ["--e2e-scenario", "chat-send-retry"] }

    func testSendFailsThenRetryDelivers() {
        app.open(Self.throwawayLoginURL())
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

    /// A login link for a new random 16-byte entropy, so no run reuses a key and none is stored.
    private static func throwawayLoginURL() -> URL {
        var entropy = [UInt8](repeating: 0, count: 16)
        for index in entropy.indices {
            entropy[index] = UInt8.random(in: .min ... .max)
        }
        return URL(string: "flipcash://login#e=\(base58(entropy))")!
    }

    private static func base58(_ bytes: [UInt8]) -> String {
        let alphabet = Array("123456789ABCDEFGHJKLMNPQRSTUVWXYZabcdefghijkmnopqrstuvwxyz")
        var digits: [Int] = []
        for byte in bytes {
            var carry = Int(byte)
            for index in digits.indices {
                carry += digits[index] << 8
                digits[index] = carry % 58
                carry /= 58
            }
            while carry > 0 {
                digits.append(carry % 58)
                carry /= 58
            }
        }
        let zeros = bytes.prefix { $0 == 0 }.count
        return String(repeating: "1", count: zeros) + String(digits.reversed().map { alphabet[$0] })
    }
}
