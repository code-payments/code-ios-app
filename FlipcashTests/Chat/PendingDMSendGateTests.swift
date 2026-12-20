//
//  PendingDMSendGateTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
import UIKit
import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// A pending DM's first text and first photo carry their DM's check into the send. The check runs
/// again once the seal is ready, right before the RPC, and on every retry, so an account switch, a
/// block or a lost membership during the seal wait stops the send.
@MainActor
@Suite("Pending DM first send: check after the seal wait")
struct PendingDMSendGateTests {

    @MainActor
    final class Gate {
        var allowed = true
        var checks = 0

        func check() -> Bool {
            checks += 1
            return allowed
        }
    }

    private let owner = KeyPair.generate()!
    private let selfUserID = UUID()
    private let chatID = ConversationID(data: Data(repeating: 9, count: 32))

    // MARK: - EncryptedChatClient

    /// The real client over the mock flip client, whose sends fail in transit since no server is
    /// behind it. `resolveKey` runs while the seal is built, which is where the test revokes.
    private func makeClient(useE2Ee: Bool, onKeyFetch: @escaping @Sendable () async -> Void = {}) -> EncryptedChatClient {
        let peerKey = KeyPair.generate()!.publicKey
        let keyring = ChatKeyring(
            owner: owner,
            selfUserID: selfUserID,
            resolveKey: { _ in
                await onKeyFetch()
                return peerKey
            },
            setEnvelope: { _, _ in },
            getEnvelope: { _ in throw ErrorGetKeyEnvelope.notFound },
            opensInviteBundles: false
        )
        let client = EncryptedChatClient(client: Container.mock.flipClient, keyring: keyring)
        client.remember(Conversation(
            id: chatID,
            members: [selfUserID, UUID()].map { ConversationMember(userID: $0, displayName: "m") },
            lastMessage: nil,
            lastActivity: Date(timeIntervalSince1970: 0),
            type: .tipDm,
            useE2Ee: useE2Ee
        ))
        return client
    }

    @Test("A first text whose DM is revoked during the seal wait stops before the server")
    func revokedDuringSealWaitStops() async throws {
        let gate = Gate()
        let client = makeClient(useE2Ee: true, onKeyFetch: { await MainActor.run { gate.allowed = false } })

        await #expect(throws: SendStoppedBeforeRPC.self) {
            _ = try await client.sendMessage(
                owner: owner, conversationID: chatID, text: "hi", repliedTo: nil, linkPreview: nil,
                clientMessageID: UUID(), mayGo: { gate.check() }
            )
        }
        #expect(gate.checks == 1)
    }

    @Test("A first text whose DM still passes after the seal wait goes on to the server")
    func passingGateReachesTransport() async throws {
        let gate = Gate()
        let client = makeClient(useE2Ee: true)

        do {
            _ = try await client.sendMessage(
                owner: owner, conversationID: chatID, text: "hi", repliedTo: nil, linkPreview: nil,
                clientMessageID: UUID(), mayGo: { gate.check() }
            )
            Issue.record("the mock flip client has no server, so the send should fail in transit")
        } catch is SendStoppedBeforeRPC {
            Issue.record("a passing check must not stop the send")
        } catch ErrorSendMessage.encryptionRequired {
            Issue.record("an encrypting DM must have a seal")
        } catch {
            // Reached the transport.
        }
        #expect(gate.checks == 1)
    }

    @Test("A first text into a DM that would go plaintext is refused, never sent plain")
    func gatedPlaintextRefused() async throws {
        let gate = Gate()
        let client = makeClient(useE2Ee: false)

        await #expect(throws: ErrorSendMessage.encryptionRequired) {
            _ = try await client.sendMessage(
                owner: owner, conversationID: chatID, text: "hi", repliedTo: nil, linkPreview: nil,
                clientMessageID: UUID(), mayGo: { gate.check() }
            )
        }
        #expect(gate.checks == 0)
    }

    @Test("A first photo whose DM is revoked during the seal wait stops before the server")
    func photoRevokedDuringSealWaitStops() async throws {
        let gate = Gate()
        let client = makeClient(useE2Ee: true, onKeyFetch: { await MainActor.run { gate.allowed = false } })
        let photo = UploadedPhoto.sealed(SealedPhoto(blobID: BlobID(data: Data("b".utf8)), mimeType: "image/jpeg", sizeBytes: 10, width: 8, height: 6, blurhash: "LEHV6n"))

        await #expect(throws: SendStoppedBeforeRPC.self) {
            _ = try await client.sendMediaMessage(
                owner: owner, conversationID: chatID, photo: photo, caption: nil, repliedTo: nil,
                clientMessageID: UUID(), mayGo: { gate.check() }
            )
        }
        #expect(gate.checks == 1)
    }

    // MARK: - ConversationController

    private func makeController(_ mock: MockConversations, database: Database? = nil) throws -> ConversationController {
        ConversationController(
            fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
            contactNaming: MockDMContactNaming(),
            database: try database ?? Database.makeTemp().database,
            owner: .generate()!, selfUserID: selfUserID,
            typingHeartbeatInterval: .seconds(3), incomingTypingExpiry: .seconds(10)
        )
    }

    private func pendingRows(_ controller: ConversationController) -> [ConversationMessage] {
        controller.messages(for: chatID).filter { $0.clientMessageID != nil && $0.id == .unassigned }
    }

    private func yield(until condition: () -> Bool) async {
        for _ in 0..<500 where !condition() {
            await Task.yield()
        }
    }

    @Test("A first text revoked while in flight fails retryable, and every retry carries the same check")
    func retriedTextKeepsItsCheck() async throws {
        let mock = MockConversations()
        let controller = try makeController(mock)
        let gate = Gate()
        mock.holdSend()

        let sending = Task { await controller.send("hi", to: chatID, mayGo: { gate.check() }) }
        await yield { mock.sentClientIDs.count == 1 }
        gate.allowed = false
        mock.releaseSend()

        #expect(await sending.value == false)
        let clientID = try #require(mock.sentClientIDs.first)
        #expect(mock.stoppedSends == [clientID])
        #expect(pendingRows(controller).map(\.status) == [.failed])

        // Still revoked: the retry is checked and stopped again.
        await controller.retry(clientMessageID: clientID, in: chatID)
        #expect(mock.stoppedSends == [clientID, clientID])
        #expect(pendingRows(controller).map(\.status) == [.failed])

        // Cleared again: the retry goes out and the row confirms.
        gate.allowed = true
        await controller.retry(clientMessageID: clientID, in: chatID)
        #expect(gate.checks == 3)
        #expect(mock.stoppedSends.count == 2)
        #expect(pendingRows(controller).isEmpty)
    }

    @Test("An ungated text is not checked")
    func ungatedTextUnchecked() async throws {
        let mock = MockConversations()
        let controller = try makeController(mock)

        #expect(await controller.send("hi", to: chatID))
        #expect(mock.stoppedSends.isEmpty)
    }

    @MainActor private final class Held {}

    @Test("A failed first text keeps its check for retries, and lets it go once its echo confirms the text")
    func echoReleasesTextCheck() async throws {
        let mock = MockConversations()
        let controller = try makeController(mock)
        controller.start()
        await yield { mock.streamOpened }
        try #require(mock.streamOpened)
        weak var weakHeld: Held?
        do {
            let held = Held()
            weakHeld = held
            #expect(!(await controller.send("hi", to: chatID, mayGo: { _ = held; return false })))
        }
        let clientID = try #require(pendingRows(controller).first?.clientMessageID)
        #expect(weakHeld != nil, "a failed row keeps its check")

        let echo = ConversationMessage(
            id: MessageID(value: 101), senderID: selfUserID, content: .text("hi"),
            date: .now, unreadSeq: 0, senderClientMessageID: clientID
        )
        mock.emit(.sent([echo], in: chatID))
        await yield { pendingRows(controller).isEmpty }

        try #require(pendingRows(controller).isEmpty)
        #expect(weakHeld == nil)
    }

    @Test("A first photo whose blob is rejected for a retryable reason keeps its check on retry", arguments: [BlobRejectionReason.internal, .unknown])
    func retryableRejectionKeepsCheck(reason: BlobRejectionReason) async throws {
        let mock = MockConversations()
        let blob = MockChatMediaBlobStore()
        blob.finalization = .failure(ErrorBlob.rejected(reason))
        let controller = try makeController(mock)
        let sealed = ConversationController.SealedDMSend(recipient: UUID(), startedWith: nil)
        var allowed = true
        var checks = 0
        controller.sealedDMSendMayGo = { send, id in
            #expect(send == sealed)
            #expect(id == chatID)
            checks += 1
            return allowed
        }
        let bytes = jpeg()
        let chip = ComposerChip(image: try #require(UIImage(data: bytes)))
        chip.restore(encoded: bytes, stored: nil, uploader: ChatMediaUploader(blob: blob, backoff: []))

        #expect(!(await controller.sendMedia([chip], caption: "hi", to: chatID, sealedFor: sealed)))
        let clientID = try #require(pendingRows(controller).first?.clientMessageID)
        #expect(pendingRows(controller).map(\.status) == [.failed])
        #expect(checks == 0, "the upload failed before any post")

        // The DM is revoked, then the server would take the bytes: the retry uploads but never posts.
        allowed = false
        blob.finalization = .success(())
        await controller.retry(clientMessageID: clientID, in: chatID)

        #expect(checks == 1)
        #expect(mock.sentMedia.isEmpty)
        #expect(pendingRows(controller).map(\.status) == [.failed])

        // Cleared again: the retry posts.
        allowed = true
        await controller.retry(clientMessageID: clientID, in: chatID)
        #expect(mock.sentMedia.count == 1)
    }

    private func jpeg() -> Data {
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        return UIGraphicsImageRenderer(size: CGSize(width: 8, height: 6), format: format).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 6))
        }
    }

    @Test("A first photo that passes before posting but not inside the send never posts")
    func photoCheckedInsideTheSend() async throws {
        let directory = FileManager.default.temporaryDirectory.appendingPathComponent("pending-gate-\(UUID().uuidString)")
        try FileManager.default.createDirectory(at: directory, withIntermediateDirectories: true)
        defer { try? FileManager.default.removeItem(at: directory) }
        let store = PendingMediaStore(directory: directory, owner: try PublicKey(Data(repeating: 7, count: 32)))
        let mock = MockConversations()
        let blob = MockChatMediaBlobStore()
        let controller = try makeController(mock)
        controller.pendingMedia = store
        controller.restoredPhotoUploader = { _ in ChatMediaUploader(blob: blob) }
        let sealed = ConversationController.SealedDMSend(recipient: UUID(), startedWith: nil)
        var checks = 0
        controller.sealedDMSendMayGo = { send, id in
            #expect(send == sealed)
            #expect(id == chatID)
            checks += 1
            // Passes the check before the post, then the DM is revoked by the time the seal is ready.
            return checks == 1
        }
        let format = UIGraphicsImageRendererFormat()
        format.scale = 1
        let bytes = UIGraphicsImageRenderer(size: CGSize(width: 8, height: 6), format: format).jpegData(withCompressionQuality: 0.8) { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: 8, height: 6))
        }
        let chip = ComposerChip(image: try #require(UIImage(data: bytes)))
        chip.restore(encoded: bytes, stored: nil, uploader: ChatMediaUploader(blob: blob))

        #expect(!(await controller.sendMedia([chip], caption: "hi", to: chatID, sealedFor: sealed)))

        #expect(checks == 2)
        #expect(mock.sentMedia.isEmpty)
        #expect(mock.stoppedSends.count == 1)
        #expect(pendingRows(controller).map(\.status) == [.failed])
        #expect(store.entries.count == 1, "a stopped photo stays held for a retry")
    }
}
