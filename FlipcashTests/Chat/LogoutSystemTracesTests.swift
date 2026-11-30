//
//  LogoutSystemTracesTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
@testable import Flipcash

/// Logout cleared the app's own caches but left the chat pushes in Notification Center and the
/// chats donated to Siri and the Share sheet, so the next account on the device saw both.
///
/// `logout()` also clears `CoinbaseOrderEmail.unverifiedEmail`, which
/// `EmailVerificationViewModelTests` reads across an `await`. The test is synchronous on the main
/// actor, so putting it back before returning hides the reset from every other main-actor test.
@MainActor
@Suite("Logout clears what the system keeps of the account")
struct LogoutSystemTracesTests {

    @Test("Logging out removes delivered notifications and deletes donated interactions")
    func logoutClearsSystemTraces() {
        var cleared: [String] = []
        let authenticator = SessionAuthenticator(container: .mock)
        authenticator.systemTraces = SystemTraces(
            removeDeliveredNotifications: { cleared.append("notifications") },
            deleteDonatedInteractions: { cleared.append("interactions") }
        )

        let priorEmail = CoinbaseOrderEmail.unverifiedEmail
        defer { CoinbaseOrderEmail.unverifiedEmail = priorEmail }

        authenticator.logout()

        #expect(cleared == ["notifications", "interactions"])
    }
}
