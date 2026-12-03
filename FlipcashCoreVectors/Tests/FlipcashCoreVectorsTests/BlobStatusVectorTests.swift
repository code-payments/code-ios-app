import Foundation
import Testing
import FlipcashAPI
@testable import FlipcashCore

/// `test-vectors/blob_status.json`: a blob's status, as it arrives in a stream `BlobUpdate` or a
/// GetBlobs response, decides whether a photo send goes out, fails, or keeps waiting. The
/// canonical copy lives in the orchestrator repo; this one is synced. A failure is fixed in the
/// canonical fixture or in `BlobState(status:rejection:)`, never by editing the copy here.
@Suite struct BlobStatusVectorTests {

    /// What `BlobUploader.awaitFinalization` does with a state. Its switches are private, so
    /// `init(_:)` restates them: READY ends the wait, REJECTED throws, anything else keeps waiting.
    enum Outcome: String, Decodable, Sendable, CaseIterable {
        case sent
        case failed
        case uploading

        init(_ state: BlobState) {
            switch state {
            case .ready:
                self = .sent
            case .rejected:
                self = .failed
            case .pending, .processing:
                self = .uploading
            }
        }
    }

    struct Vector: Decodable, Sendable, CustomTestStringConvertible {
        struct Blob: Decodable, Sendable {
            let status: Int
            let metadata: Metadata?
            let rejection: Rejection?
        }

        struct Metadata: Decodable, Sendable {
            let mimeType: String
            let sizeBytes: UInt64
            let downloadUrl: String?
            let image: Image?
        }

        struct Image: Decodable, Sendable {
            let width: UInt32
            let height: UInt32
            let blurhash: String
        }

        struct Rejection: Decodable, Sendable {
            let reason: Int
        }

        struct Expected: Decodable, Sendable {
            let result: Outcome
        }

        let name: String
        let blob: Blob
        let expected: Expected

        var testDescription: String { name }
    }

    struct Fixture: Decodable {
        let cases: [Vector]
    }

    /// Loaded when the suite is built, so each vector runs, and fails, as its own case. A fixture
    /// that is missing or doesn't decode fails `fixtureLoads` instead of every vector at once.
    static let vectors: [Vector] = (try? loadFixture().cases) ?? []

    private static let blobID = BlobID(data: Data(repeating: 0xB1, count: 16))

    private static func loadFixture() throws -> Fixture {
        let url = try #require(
            Bundle.module.url(forResource: "blob_status", withExtension: "json", subdirectory: "Fixtures")
        )
        return try JSONDecoder().decode(Fixture.self, from: Data(contentsOf: url))
    }

    /// The wire blob a case describes. A field the fixture leaves null stays unset.
    private static func wireBlob(_ blob: Vector.Blob) throws -> Flipcash_Blob_V1_Blob {
        var wire = Flipcash_Blob_V1_Blob()
        wire.id.value = blobID.data
        wire.status = try #require(Flipcash_Blob_V1_BlobStatus(rawValue: blob.status))

        if let metadata = blob.metadata {
            var wireMetadata = Flipcash_Blob_V1_BlobMetadata()
            wireMetadata.mimeType = metadata.mimeType
            wireMetadata.sizeBytes = metadata.sizeBytes
            if let url = metadata.downloadUrl {
                wireMetadata.downloadURL.url = url
            }
            if let image = metadata.image {
                wireMetadata.image.width = image.width
                wireMetadata.image.height = image.height
                wireMetadata.image.blurhash = image.blurhash
            }
            wire.metadata = wireMetadata
        }

        if let rejection = blob.rejection {
            var wireRejection = Flipcash_Blob_V1_RejectionMetadata()
            wireRejection.reason = try #require(Flipcash_Blob_V1_RejectionReason(rawValue: rejection.reason))
            wire.rejection = wireRejection
        }

        return wire
    }

    @Test func fixtureLoads() throws {
        let outcomes = try Set(Self.loadFixture().cases.map(\.expected.result))
        #expect(outcomes == Set(Outcome.allCases))
    }

    @Test(arguments: vectors)
    func streamAndPollReachTheVectorsOutcome(_ vector: Vector) throws {
        let wire = try Self.wireBlob(vector.blob)
        #expect(wire.hasMetadata == (vector.blob.metadata != nil))
        #expect(wire.metadata.hasDownloadURL == (vector.blob.metadata?.downloadUrl != nil))
        #expect(wire.hasRejection == (vector.blob.rejection != nil))

        var update = Flipcash_Event_V1_BlobUpdate()
        update.blobs.blobs = [wire]
        let streamed = BlobStatusUpdate.decode(update)
        try #require(streamed.count == 1)
        #expect(streamed[0].blobID == Self.blobID)
        #expect(Outcome(streamed[0].state) == vector.expected.result, "stream")

        // BlobService.blobState's mapping of a GetBlobs record.
        let polled = BlobState(status: wire.status, rejection: wire.rejection)
        #expect(Outcome(polled) == vector.expected.result, "poll")
    }
}
