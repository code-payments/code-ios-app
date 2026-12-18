//
//  ChatMediaInFlightTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
import FlipcashCore
@testable import FlipcashUI
import Kingfisher

/// A row is reconfigured whenever the transcript updates around it, and the URL it was handed can
/// expire or be minted again while its photo downloads. Starting over then would throw away the
/// bytes already in, which costs most on a slow connection.
@Suite("Chat photo cell in-flight download", .timeLimit(.minutes(1)))
@MainActor
struct ChatMediaInFlightTests {

    private let folder: TemporaryCacheFolder
    private let caches: ChatMediaCaches

    init() throws {
        let folder = TemporaryCacheFolder()
        self.folder = folder
        caches = try folder.chatMediaCaches()
    }

    @Test("A row reconfigured with a re-minted URL mid-download keeps the download it started")
    func remintedURLKeepsDownload() async throws {
        let server = try LoopbackPhotoServer(holding: true)
        let port = try await server.start()
        defer { server.stop() }
        let (row, blobID) = Self.row()
        let cell = ChatMediaCell(frame: CGRect(x: 0, y: 0, width: 320, height: 480))

        cell.configure(with: row, maxWidth: 240, localImage: nil, remote: ChatMediaLocation(url: Self.url(port, signature: "1"), caches: caches))
        await server.waitForRequests(1)
        cell.configure(with: row, maxWidth: 240, localImage: nil, remote: ChatMediaLocation(url: Self.url(port, signature: "2"), caches: caches))
        await Self.untilDownloadEnds(blobID, caches: caches, releasing: server)

        #expect(server.requestCount == 1)
        #expect(cell.imageView.image != nil)
    }

    @Test("A row reconfigured after its URL expired mid-download keeps the download it started")
    func expiredURLKeepsDownload() async throws {
        let server = try LoopbackPhotoServer(holding: true)
        let port = try await server.start()
        defer { server.stop() }
        let (row, blobID) = Self.row()
        let cell = ChatMediaCell(frame: CGRect(x: 0, y: 0, width: 320, height: 480))

        cell.configure(with: row, maxWidth: 240, localImage: nil, remote: ChatMediaLocation(url: Self.url(port, signature: "1"), caches: caches))
        await server.waitForRequests(1)
        cell.configure(with: row, maxWidth: 240, localImage: nil, remote: nil)
        await Self.untilDownloadEnds(blobID, caches: caches, releasing: server)

        #expect(server.requestCount == 1)
        #expect(cell.imageView.image != nil)
    }

    /// A row of its own photo, so no cached copy from another test answers the load.
    private static func row() -> (message: ChatMessage, blobID: BlobID) {
        let blobID = BlobID(data: Data(UUID().uuidString.utf8))
        let media = ChatMediaContent(
            blobID: blobID,
            width: 1,
            height: 1,
            blurhash: nil,
            caption: nil,
            isRedacted: false
        )
        return (ChatMessage(id: "1", content: .media(media), sender: .other, canReact: true), blobID)
    }

    private static func url(_ port: UInt16, signature: String) -> URL {
        URL(string: "http://127.0.0.1:\(port)/photo.png?Signature=\(signature)")!
    }

    /// Releases the download and resumes once the cell's claim on `blobID` ends, landed or failed.
    /// The cell releases the claim in its image load's completion, which runs after the image is
    /// set, so the expectations after this see the outcome. The waiter registers before the release,
    /// so the end cannot come first. With no claim held, the expectations report it.
    private static func untilDownloadEnds(_ blobID: BlobID, caches: ChatMediaCaches, releasing server: LoopbackPhotoServer) async {
        let key = ChatMediaImageSource.cacheKey(for: blobID)
        await withCheckedContinuation { continuation in
            if !caches.downloads.whenFinished(key, { continuation.resume() }) {
                continuation.resume()
            }
            server.release()
        }
    }
}
