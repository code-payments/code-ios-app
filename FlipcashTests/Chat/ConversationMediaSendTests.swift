//
//  ConversationMediaSendTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
import FlipcashCore
import FlipcashStore
@testable import Flipcash

@MainActor
@Suite("Sending photos")
struct ConversationMediaSendTests {

    private let conversationID = ConversationID.test(1)

    /// Mirrors `ConversationReplySendTests.makeController`.
    private func makeController(_ mock: MockConversations, selfUserID: UserID = UUID()) -> ConversationController {
        ConversationController(
            fetching: mock, membership: mock, viewerSettings: mock, messaging: mock, streaming: mock,
            contactNaming: MockDMContactNaming(),
            database: try! Database.makeTemp().database,
            owner: .generate()!, selfUserID: selfUserID,
            typingHeartbeatInterval: .seconds(3), incomingTypingExpiry: .seconds(10)
        )
    }

    private func testImage(width: CGFloat = 8, height: CGFloat = 6, scale: CGFloat = 1) -> UIImage {
        let format = UIGraphicsImageRendererFormat()
        format.scale = scale
        return UIGraphicsImageRenderer(size: CGSize(width: width, height: height), format: format).image { context in
            UIColor.red.setFill()
            context.fill(CGRect(x: 0, y: 0, width: width, height: height))
        }
    }

    private func blobID(_ name: String) -> BlobID {
        BlobID(data: Data(name.utf8))
    }

    /// A chip whose upload has already finished with `name`'s blob.
    private func uploadedChip(_ name: String) -> ComposerChip {
        let chip = ComposerChip(image: testImage())
        let blobID = blobID(name)
        chip.uploadTask = Task { .plain(blobID) }
        return chip
    }

    /// A chip whose upload ends only when the test opens `gate`.
    private func gatedChip(_ gate: UploadGate, image: UIImage? = nil) -> ComposerChip {
        let chip = ComposerChip(image: image ?? testImage())
        chip.uploadTask = Task { .plain(try await gate.wait()) }
        return chip
    }

    /// Yields the main actor until `condition` holds, so a send started in a `Task` can reach its
    /// first suspension.
    private func yield(until condition: () -> Bool) async {
        for _ in 0..<200 where !condition() {
            await Task.yield()
        }
    }

    private func pendingMedia(_ controller: ConversationController) -> [ConversationMessage] {
        controller.messages(for: conversationID).filter {
            switch $0.content {
            case .media:                                    $0.clientMessageID != nil && $0.id == .unassigned
            case .text, .cash, .deleted, .encrypted, .widget, .system: false
            }
        }
    }

    private func attachment(of message: ConversationMessage) -> MediaAttachment? {
        switch message.content {
        case .media(let attachments, _):                attachments.first
        case .text, .cash, .deleted, .encrypted, .widget, .system: nil
        }
    }

    // MARK: - Fan-out

    @Test("Each fanOut vector with chips posts one message per chip, caption last, reply first")
    func fanOutMatchesFixture() async throws {
        for vector in try ChatMediaFanOutVectorTests.loadVectors() where !vector.chips.isEmpty {
            let mock = MockConversations()
            let controller = makeController(mock)

            let sent = await controller.sendMedia(
                vector.chips.map(uploadedChip),
                caption: vector.text,
                to: conversationID,
                repliedTo: vector.replyTo.flatMap { ChatMediaFanOutVectorTests.replyIDs[$0] }
            )

            #expect(sent, "\(vector.name)")
            #expect(mock.sentMedia.count == vector.messages.count, "\(vector.name)")
            for (call, expected) in zip(mock.sentMedia, vector.messages) {
                #expect(expected.kind == "media", "\(vector.name)")
                #expect(call.blobID == blobID(try #require(expected.chip)), "\(vector.name)")
                #expect(call.caption == expected.caption, "\(vector.name)")
                #expect(call.repliedTo == expected.replyTo.flatMap { ChatMediaFanOutVectorTests.replyIDs[$0] }, "\(vector.name)")
            }
            #expect(pendingMedia(controller).isEmpty, "\(vector.name): every row confirmed")
        }
    }

    @Test("Every pending bubble appears before any upload has finished")
    func insertsAllPendingRowsUpFront() async {
        let mock = MockConversations()
        let controller = makeController(mock)
        let first = UploadGate(), second = UploadGate()

        let send = Task { await controller.sendMedia([gatedChip(first), gatedChip(second)], caption: "hi", to: conversationID) }
        await yield { pendingMedia(controller).count == 2 }

        let pending = pendingMedia(controller)
        #expect(pending.count == 2)
        #expect(pending.allSatisfy { $0.status == .sending })
        #expect(pending.map(\.content.mediaCaption) == [nil, "hi"])
        #expect(mock.sentMedia.isEmpty)

        first.open(.success(blobID("a")))
        second.open(.success(blobID("b")))
        #expect(await send.value)
    }

    @Test("An echo carrying the photo's client id replaces its pending bubble before the send reply lands")
    func echoWithClientIDReplacesPendingPhoto() async throws {
        let me = UUID()
        let mock = MockConversations()
        let controller = makeController(mock, selfUserID: me)
        controller.start()
        try await waitUntil { mock.streamOpened }
        let gate = UploadGate()
        let send = Task { await controller.sendMedia([gatedChip(gate)], caption: nil, to: conversationID) }
        await yield { pendingMedia(controller).count == 1 }
        let pending = try #require(pendingMedia(controller).first)
        let clientID = try #require(pending.clientMessageID)
        #expect(attachment(of: pending)?.blobID == nil)

        // The mock's send reply for the first photo is id 101, so the echo shares it.
        let echo = ConversationMessage(
            id: MessageID(value: 101), senderID: me,
            content: .media([MediaAttachment(blobID: blobID("photo"), width: 4, height: 3, blurhash: nil)], caption: nil),
            date: .now, unreadSeq: 0, senderClientMessageID: clientID
        )
        mock.emit(.sent([echo], in: conversationID))
        try await waitUntil { pendingMedia(controller).isEmpty }

        #expect(controller.messages(for: conversationID).map(\.stableID) == [clientID.uuidString])
        #expect(controller.messages(for: conversationID).first?.id.value == 101)
        #expect(controller.pendingMediaProgress(forMessageID: clientID.uuidString) == nil)
        #expect(controller.pendingMediaImage(forMessageID: clientID.uuidString) != nil)

        gate.open(.success(blobID("photo")))
        #expect(await send.value)
        let messages = controller.messages(for: conversationID)
        #expect(messages.count == 1, "the send reply lands on the echo's row, not a second bubble")
        #expect(messages.first?.stableID == clientID.uuidString)
        #expect(messages.first?.status == .sent)
    }

    @Test("A photo whose echo lands before its post fails stays confirmed, with no failed bubble")
    func failedPostAfterEchoLeavesThePhotoConfirmed() async throws {
        let me = UUID()
        let mock = MockConversations()
        let controller = makeController(mock, selfUserID: me)
        controller.start()
        try await waitUntil { mock.streamOpened }
        let gate = UploadGate()
        let send = Task { await controller.sendMedia([gatedChip(gate)], caption: nil, to: conversationID) }
        await yield { pendingMedia(controller).count == 1 }
        let clientID = try #require(pendingMedia(controller).first?.clientMessageID)

        let echo = ConversationMessage(
            id: MessageID(value: 101), senderID: me,
            content: .media([MediaAttachment(blobID: blobID("photo"), width: 4, height: 3, blurhash: nil)], caption: nil),
            date: .now, unreadSeq: 0, senderClientMessageID: clientID
        )
        mock.emit(.sent([echo], in: conversationID))
        try await waitUntil { pendingMedia(controller).isEmpty }

        mock.mediaSendError = ErrorSendMessage.transportFailure
        gate.open(.success(blobID("photo")))
        #expect(!(await send.value))
        let messages = controller.messages(for: conversationID)
        #expect(messages.count == 1)
        #expect(messages.first?.stableID == clientID.uuidString)
        #expect(messages.first?.status == .sent)
        #expect(controller.pendingMediaProgress(forMessageID: clientID.uuidString) == nil)
        #expect(controller.pendingMediaImage(forMessageID: clientID.uuidString) != nil)
    }

    @Test("A late echo of a photo whose post failed confirms it and clears the failed overlay")
    func echoAfterFailedPostConfirmsThePhoto() async throws {
        let me = UUID()
        let mock = MockConversations()
        mock.mediaSendError = ErrorSendMessage.transportFailure
        let controller = makeController(mock, selfUserID: me)
        controller.start()
        try await waitUntil { mock.streamOpened }
        #expect(!(await controller.sendMedia([uploadedChip("photo")], caption: nil, to: conversationID)))
        let failed = try #require(pendingMedia(controller).first)
        let clientID = try #require(failed.clientMessageID)
        #expect(failed.status == .failed)
        #expect(controller.pendingMediaProgress(forMessageID: clientID.uuidString) != nil)

        let echo = ConversationMessage(
            id: MessageID(value: 101), senderID: me,
            content: .media([MediaAttachment(blobID: blobID("photo"), width: 4, height: 3, blurhash: nil)], caption: nil),
            date: .now, unreadSeq: 0, senderClientMessageID: clientID
        )
        mock.emit(.sent([echo], in: conversationID))
        try await waitUntil { pendingMedia(controller).isEmpty }

        let messages = controller.messages(for: conversationID)
        #expect(messages.count == 1)
        #expect(messages.first?.stableID == clientID.uuidString)
        #expect(messages.first?.status == .sent)
        #expect(controller.pendingMediaProgress(forMessageID: clientID.uuidString) == nil)
        #expect(controller.pendingMediaImage(forMessageID: clientID.uuidString) != nil)
    }

    @Test("A later photo that finishes uploading first still posts second")
    func postsStrictlyInChipOrder() async {
        let mock = MockConversations()
        let controller = makeController(mock)
        let slow = UploadGate()

        let send = Task { await controller.sendMedia([gatedChip(slow), uploadedChip("fast")], caption: nil, to: conversationID) }
        await yield { pendingMedia(controller).count == 2 }
        for _ in 0..<20 { await Task.yield() }
        #expect(mock.sentMedia.isEmpty, "the second photo waits for the first")

        slow.open(.success(blobID("slow")))
        #expect(await send.value)
        #expect(mock.sentMedia.map(\.blobID) == [blobID("slow"), blobID("fast")])
    }

    @Test("Text with a link preview posts after the photos as its own message, and no photo carries it as a caption")
    func linkTextFollowsThePhotos() async {
        let mock = MockConversations()
        let controller = makeController(mock)
        let gate = UploadGate()
        let text = "look https://example.com/a"
        let preview = MessageLinkPreview(url: "https://example.com/a", title: "Example", description: nil, image: nil)

        let send = Task {
            await controller.sendMedia(
                [gatedChip(gate)],
                caption: nil,
                followedBy: (text: text, linkPreview: preview),
                to: conversationID,
                repliedTo: MessageID(value: 7)
            )
        }
        await yield { pendingMedia(controller).count == 1 }
        for _ in 0..<20 { await Task.yield() }
        #expect(mock.sent.isEmpty, "the text waits for the photo")

        gate.open(.success(blobID("photo")))
        #expect(await send.value)
        #expect(mock.sentMedia.map(\.caption) == [nil])
        #expect(mock.sentMedia.map(\.repliedTo) == [MessageID(value: 7)])
        #expect(mock.sent.map(\.text) == [text])
        #expect(mock.sent.map(\.linkPreview) == [preview])
        #expect(mock.sent.map(\.repliedTo) == [nil], "the reply goes on the first message only")
    }

    @Test("A photo that fails to upload fails only its own bubble")
    func failedUploadFailsOnlyItsRow() async throws {
        let mock = MockConversations()
        let controller = makeController(mock)
        let rejected = ComposerChip(image: testImage())
        rejected.uploadTask = Task { throw ChatMediaUploadError.rejected(.moderation) }

        let sent = await controller.sendMedia([rejected, uploadedChip("ok")], caption: nil, to: conversationID)

        #expect(!sent)
        #expect(mock.sentMedia.map(\.blobID) == [blobID("ok")])
        let pending = pendingMedia(controller)
        #expect(pending.count == 1)
        #expect(pending.first?.status == .failed)
        #expect(controller.pendingMediaImage(forMessageID: try #require(pending.first?.stableID)) === rejected.image)
        #expect(rejected.progress.phase == .failed)
    }

    @Test("A photo the server refuses to post leaves a failed bubble")
    func failedPostFailsTheRow() async {
        let mock = MockConversations()
        mock.mediaSendError = ErrorSendMessage.transportFailure
        let controller = makeController(mock)

        let chip = uploadedChip("a")
        #expect(!(await controller.sendMedia([chip], caption: "hi", to: conversationID)))

        #expect(pendingMedia(controller).map(\.status) == [.failed])
        #expect(chip.progress.phase == .failed)
    }

    // MARK: - Pending bubble

    @Test("The pending bubble carries the upload size once the chip knows it")
    func pendingRowUsesPreparedSize() async {
        let controller = makeController(MockConversations())
        let gate = UploadGate()
        let chip = gatedChip(gate)
        chip.preparedWidth = 2048
        chip.preparedHeight = 1536

        let send = Task { await controller.sendMedia([chip], caption: nil, to: conversationID) }
        await yield { pendingMedia(controller).count == 1 }

        let attachment = pendingMedia(controller).first.flatMap(attachment(of:))
        #expect(attachment?.width == 2048)
        #expect(attachment?.height == 1536)
        #expect(attachment?.blobID == nil)

        gate.open(.success(blobID("a")))
        _ = await send.value
    }

    @Test("A chip still preparing sizes its bubble from the source image's pixels")
    func pendingRowFallsBackToSourcePixels() async {
        let controller = makeController(MockConversations())
        let gate = UploadGate()
        let chip = gatedChip(gate, image: testImage(width: 8, height: 6, scale: 2))

        let send = Task { await controller.sendMedia([chip], caption: nil, to: conversationID) }
        await yield { pendingMedia(controller).count == 1 }

        let attachment = pendingMedia(controller).first.flatMap(attachment(of:))
        #expect(attachment?.width == 16)
        #expect(attachment?.height == 12)

        gate.open(.success(blobID("a")))
        _ = await send.value
    }

    @Test("The local image is served for a pending photo and kept once it is confirmed")
    func localImageOutlivesConfirm() async throws {
        let controller = makeController(MockConversations())
        let gate = UploadGate()
        let chip = gatedChip(gate)

        let send = Task { await controller.sendMedia([chip], caption: nil, to: conversationID) }
        await yield { pendingMedia(controller).count == 1 }
        let messageID = try #require(pendingMedia(controller).first?.stableID)
        #expect(controller.pendingMediaImage(forMessageID: messageID) === chip.image)

        gate.open(.success(blobID("a")))
        _ = await send.value
        // The sent row keeps the client id, so its bubble keeps drawing the photo instead of the BlurHash.
        #expect(controller.pendingMediaImage(forMessageID: messageID) === chip.image)
    }

    @Test("The send progress is served for a pending photo, ends sent, and is dropped once confirmed")
    func progressLivesUntilConfirmed() async throws {
        let controller = makeController(MockConversations())
        let gate = UploadGate()
        let chip = gatedChip(gate)

        let send = Task { await controller.sendMedia([chip], caption: nil, to: conversationID) }
        await yield { pendingMedia(controller).count == 1 }
        let messageID = try #require(pendingMedia(controller).first?.stableID)
        #expect(controller.pendingMediaProgress(forMessageID: messageID) === chip.progress)

        gate.open(.success(blobID("a")))
        #expect(await send.value)
        #expect(chip.progress.phase == .sent)
        #expect(controller.pendingMediaProgress(forMessageID: messageID) == nil)
    }

    // MARK: - Retry

    @Test("Retrying a photo whose post failed posts the same blob under the same client id")
    func retryReposts() async throws {
        let mock = MockConversations()
        mock.mediaSendError = ErrorSendMessage.transportFailure
        let controller = makeController(mock)
        _ = await controller.sendMedia([uploadedChip("a")], caption: "hi", to: conversationID, repliedTo: MessageID(value: 7))
        let failed = try #require(pendingMedia(controller).first)
        let clientMessageID = try #require(failed.clientMessageID)

        mock.mediaSendError = nil
        await controller.retry(clientMessageID: clientMessageID, in: conversationID)

        #expect(mock.sentMedia.count == 2)
        let retried = try #require(mock.sentMedia.last)
        #expect(retried.clientMessageID == clientMessageID)
        #expect(retried.blobID == blobID("a"))
        #expect(retried.caption == "hi")
        #expect(retried.repliedTo == MessageID(value: 7))
        #expect(pendingMedia(controller).isEmpty)
    }

    @Test("Retrying a photo whose upload failed uploads it again before posting")
    func retryReuploads() async throws {
        let mock = MockConversations()
        let controller = makeController(mock)
        let blob = MockChatMediaBlobStore()
        blob.storeResults = [.failure(ErrorBlob.uploadDenied)]
        let chip = ComposerChip(image: testImage())
        chip.startUpload(using: ChatMediaUploader(blob: blob, backoff: []))

        #expect(!(await controller.sendMedia([chip], caption: nil, to: conversationID)))
        #expect(chip.state == .failed(.retryable))
        #expect(chip.progress.phase == .failed)
        let clientMessageID = try #require(pendingMedia(controller).first?.clientMessageID)

        await controller.retry(clientMessageID: clientMessageID, in: conversationID)

        #expect(blob.storeAttempts == 2)
        #expect(mock.sentMedia.map(\.blobID) == [MockChatMediaBlobStore.blobID])
        #expect(pendingMedia(controller).isEmpty)
        #expect(chip.progress.phase == .sent, "the retried upload brings the overlay back and ends it sent")
    }

    @Test("Sending a photo whose upload already failed offline uploads it again and posts it")
    func sendRestartsFailedUpload() async throws {
        let mock = MockConversations()
        let controller = makeController(mock)
        let blob = MockChatMediaBlobStore()
        blob.storeResults = [.failure(ErrorBlob.network(URLError(.notConnectedToInternet)))]
        let chip = ComposerChip(image: testImage())
        chip.startUpload(using: ChatMediaUploader(blob: blob, backoff: []))
        _ = try? await chip.uploadTask?.value
        #expect(chip.state == .failed(.retryable))

        let sent = await controller.sendMedia([chip], caption: nil, to: conversationID)

        #expect(sent)
        #expect(blob.storeAttempts == 2)
        #expect(mock.sentMedia.map(\.blobID) == [MockChatMediaBlobStore.blobID])
        #expect(pendingMedia(controller).isEmpty)
    }

    @Test("Sending a photo that failed for good does not upload it again")
    func sendLeavesUnretryableFailure() async throws {
        let mock = MockConversations()
        let controller = makeController(mock)
        let blob = MockChatMediaBlobStore()
        blob.finalization = .failure(ErrorBlob.rejected(.moderation))
        let chip = ComposerChip(image: testImage())
        chip.startUpload(using: ChatMediaUploader(blob: blob, backoff: []))
        _ = try? await chip.uploadTask?.value
        #expect(chip.state == .failed(.notRetryable))

        #expect(!(await controller.sendMedia([chip], caption: nil, to: conversationID)))
        #expect(blob.storeAttempts == 1)
        #expect(pendingMedia(controller).map(\.status) == [.failed])
    }

    @Test("A photo refused by moderation is not retried")
    func moderationIsNotRetried() async throws {
        let mock = MockConversations()
        let controller = makeController(mock)
        let blob = MockChatMediaBlobStore()
        blob.finalization = .failure(ErrorBlob.rejected(.moderation))
        let chip = ComposerChip(image: testImage())
        chip.startUpload(using: ChatMediaUploader(blob: blob, backoff: []))

        _ = await controller.sendMedia([chip], caption: nil, to: conversationID)
        let clientMessageID = try #require(pendingMedia(controller).first?.clientMessageID)

        await controller.retry(clientMessageID: clientMessageID, in: conversationID)

        #expect(blob.storeAttempts == 1)
        #expect(mock.sentMedia.isEmpty)
        #expect(pendingMedia(controller).map(\.status) == [.failed])
    }
}

/// An upload the test finishes by hand.
@MainActor
private final class UploadGate {

    private var continuation: CheckedContinuation<BlobID, Error>?
    private var result: Result<BlobID, Error>?

    func wait() async throws -> BlobID {
        if let result { return try result.get() }
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func open(_ result: Result<BlobID, Error>) {
        if let continuation {
            continuation.resume(with: result)
            self.continuation = nil
        } else {
            self.result = result
        }
    }
}

private extension ConversationMessage.Content {
    var mediaCaption: String? {
        switch self {
        case .media(_, let caption):                    caption
        case .text, .cash, .deleted, .encrypted, .widget, .system: nil
        }
    }
}
