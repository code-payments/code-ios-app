//
//  PaymentRequestWidgetSealTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
@testable import FlipcashCore
@testable import Flipcash

/// T16: a payment-request widget only ever goes out sealed. A DM the client wouldn't encrypt has no
/// seal, so the send fails before it reaches the server instead of sending the widget plain.
@MainActor
@Suite("Payment request widget: no seal, no send")
struct PaymentRequestWidgetSealTests {

    private let owner = KeyPair.generate()!
    private let selfUserID = UUID()
    private let chatID = ConversationID(data: Data(repeating: 7, count: 32))

    @Test("T16: a DM widget send with no seal throws encryptionRequired and sends nothing plain")
    func noSealRefusesSend() async throws {
        let keyring = ChatKeyring(
            owner: owner,
            selfUserID: selfUserID,
            resolveKey: { _ in throw ErrorGetKeyEnvelope.notFound },
            setEnvelope: { _, _ in },
            getEnvelope: { _ in throw ErrorGetKeyEnvelope.notFound },
            opensInviteBundles: false
        )
        // The mock client has no server behind it, so a send that reached it would fail in transit,
        // not with encryptionRequired.
        let client = EncryptedChatClient(client: Container.mock.flipClient, keyring: keyring)
        client.remember(Conversation(
            id: chatID,
            members: [selfUserID, UUID()].map { ConversationMember(userID: $0, displayName: "m") },
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 0),
            type: .tipDm,
            useE2Ee: false
        ))

        do {
            _ = try await client.sendPaymentRequestMessage(
                owner: owner,
                conversationID: chatID,
                paymentRequestID: PaymentRequestID(data: Data([1])),
                clientMessageID: UUID()
            )
            Issue.record("expected the send to throw")
        } catch ErrorSendMessage.encryptionRequired {
            // Refused before the network.
        } catch {
            Issue.record("expected encryptionRequired, got \(error)")
        }
    }
}
