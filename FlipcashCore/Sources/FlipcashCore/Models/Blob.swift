//
//  Blob.swift
//  FlipcashCore
//

import Foundation
import FlipcashAPI

/// A blob's signed download URL and when the server says it stops working.
public struct BlobDownloadLink: Sendable, Equatable {
    public let url: URL
    /// When the URL expires, or nil when the server sent no expiry.
    public let expiresAt: Date?
    /// The blob's size in bytes, or nil when the server sent none.
    public let sizeBytes: Int64?

    public init(url: URL, expiresAt: Date? = nil, sizeBytes: Int64? = nil) {
        self.url = url
        self.expiresAt = expiresAt
        self.sizeBytes = sizeBytes
    }

    /// The link a blob record carries, with the record's size, or nil when the record has no
    /// download URL or its URL doesn't parse. A size of 0 is the field's default, so no size.
    init?(metadata: Flipcash_Blob_V1_BlobMetadata) {
        guard metadata.hasDownloadURL, let link = BlobDownloadLink(metadata.downloadURL) else { return nil }
        self.init(
            url: link.url,
            expiresAt: link.expiresAt,
            sizeBytes: metadata.sizeBytes > 0 ? Int64(clamping: metadata.sizeBytes) : nil
        )
    }

    /// The link the server minted, or nil when its URL doesn't parse. An unset `expires_at` is no
    /// expiry, not the 1970 its default timestamp reads as.
    init?(_ download: Flipcash_Blob_V1_DownloadUrl) {
        guard let url = URL(string: download.url) else { return nil }
        self.init(url: url, expiresAt: download.hasExpiresAt ? download.expiresAt.date : nil)
    }
}

/// Where a blob is in its lifecycle.
enum BlobState: Sendable, Equatable {
    case pending
    case processing
    case ready
    case rejected(BlobRejectionReason)
}

/// Why finalization refused a blob after its bytes were stored.
///
/// Terminal: the bytes behind a blob are immutable, so a rejected blob never
/// becomes ready and a retry must reserve a fresh upload.
public enum BlobRejectionReason: Sendable, Equatable {
    case moderation
    case unsupportedType
    case mismatchedType
    case tooLarge
    case corrupt
    case privacyMetadata
    /// The server failed to process the blob.
    case `internal`
    /// The server sent no reason.
    case unknown
    /// The server sent a reason this build doesn't know, by its raw proto value.
    case unrecognized(Int)
}

/// A reserved upload: the blob it will become, and the request that stores its
/// bytes.
struct ReservedUpload: Sendable, Equatable {
    let blobID: BlobID
    let target: UploadTarget
}

/// The HTTP request that uploads a blob's bytes directly to storage.
///
/// A bearer credential — anyone holding it can write to the reserved key until
/// it expires, so it is never persisted or shared.
struct UploadTarget: Sendable, Equatable {
    let url: URL
    let headers: [String: String]
    let formFields: [String: String]

    init(url: URL, headers: [String: String], formFields: [String: String]) {
        self.url        = url
        self.headers    = headers
        self.formFields = formFields
    }
}

/// The upload constraints in force for a caller, fetched with `GetUploadPolicy`.
public struct UploadPolicy: Sendable, Equatable {

    /// The bounds one MIME-type pattern imposes on a matching upload.
    public struct MimeConstraint: Sendable, Equatable {
        public let pattern: String
        public let maxSizeBytes: Int
        public let image: ImageConstraints?
    }

    /// Pixel bounds on an image upload; `0` on an axis means unbounded.
    public struct ImageConstraints: Sendable, Equatable {
        public let maxWidth: Int
        public let maxHeight: Int
        public let maxPixels: Int
    }

    /// Opaque generation token, compared by equality only.
    public let version: String

    /// How long the policy may be relied on, or nil when the server sent none.
    public let ttl: Duration?

    /// Constraints ordered most specific first.
    public let constraints: [MimeConstraint]

    /// The constraints on an end-to-end encrypted upload, or nil when the caller may not make one.
    public let encrypted: EncryptedConstraints?

    /// The bounds on an end-to-end encrypted upload, which the server checks by size alone.
    public struct EncryptedConstraints: Sendable, Equatable {
        /// The ceiling on the whole encrypted blob, nonce and tag included.
        public let maxSizeBytes: Int
        /// Advisory bounds to downscale an image to before encrypting it, or nil when there are none.
        public let image: ImageConstraints?

        public init(maxSizeBytes: Int, image: ImageConstraints?) {
            self.maxSizeBytes = maxSizeBytes
            self.image = image
        }
    }

    init(version: String, ttl: Duration?, constraints: [MimeConstraint], encrypted: EncryptedConstraints? = nil) {
        self.version     = version
        self.ttl         = ttl
        self.constraints = constraints
        self.encrypted   = encrypted
    }

    /// Returns the constraint governing `mimeType` — the first match in policy
    /// order — or nil when the policy accepts no upload of that type.
    public func constraint(for mimeType: String) -> MimeConstraint? {
        ChatMediaConstraints.firstMatchIndex(patterns: constraints.map(\.pattern), mimeType: mimeType)
            .map { constraints[$0] }
    }
}

/// One blob's new status from the event stream, without its ephemeral download URL.
struct BlobStatusUpdate: Sendable, Equatable {
    let blobID: BlobID
    let state: BlobState
}

// MARK: - Proto -

extension BlobStatusUpdate {
    /// The status of each blob in a stream `BlobUpdate`.
    static func decode(_ update: Flipcash_Event_V1_BlobUpdate) -> [BlobStatusUpdate] {
        update.blobs.blobs.map {
            BlobStatusUpdate(
                blobID: BlobID(data: $0.id.value),
                state: BlobState(status: $0.status, rejection: $0.rejection)
            )
        }
    }
}

extension BlobState {
    init(status: Flipcash_Blob_V1_BlobStatus, rejection: Flipcash_Blob_V1_RejectionMetadata) {
        switch status {
        case .pending:
            self = .pending
        case .processing:
            self = .processing
        case .ready:
            self = .ready
        case .rejected:
            self = .rejected(BlobRejectionReason(rejection.reason))
        case .unknown, .UNRECOGNIZED:
            self = .processing
        }
    }
}

extension BlobRejectionReason {
    init(_ proto: Flipcash_Blob_V1_RejectionReason) {
        switch proto {
        case .moderation:       self = .moderation
        case .unsupportedType:  self = .unsupportedType
        case .mismatchedType:   self = .mismatchedType
        case .tooLarge:         self = .tooLarge
        case .corrupt:          self = .corrupt
        case .privacyMetadata:  self = .privacyMetadata
        case .internal:         self = .internal
        case .unknown:          self = .unknown
        case .UNRECOGNIZED(let value): self = .unrecognized(value)
        }
    }
}

extension UploadTarget {
    init?(_ proto: Flipcash_Blob_V1_UploadTarget) {
        guard let url = URL(string: proto.url) else {
            return nil
        }

        self.init(
            url: url,
            headers: proto.headers,
            formFields: proto.formFields
        )
    }
}

extension UploadPolicy {
    init(_ proto: Flipcash_Blob_V1_UploadPolicy) {
        self.init(
            version: proto.version.value,
            ttl: proto.hasTtl ? .seconds(proto.ttl.seconds) + .nanoseconds(proto.ttl.nanos) : nil,
            constraints: proto.mimeTypeConstraints.map(MimeConstraint.init),
            encrypted: proto.hasEncrypted ? EncryptedConstraints(proto.encrypted) : nil
        )
    }
}

extension UploadPolicy.EncryptedConstraints {
    init(_ proto: Flipcash_Blob_V1_EncryptedConstraints) {
        self.init(
            maxSizeBytes: Int(clamping: proto.maxSizeBytes),
            image: proto.hasImage ? UploadPolicy.ImageConstraints(proto.image) : nil
        )
    }
}

extension UploadPolicy.ImageConstraints {
    init(_ proto: Flipcash_Blob_V1_ImageConstraints) {
        self.init(
            maxWidth: Int(proto.maxWidth),
            maxHeight: Int(proto.maxHeight),
            maxPixels: Int(clamping: proto.maxPixels)
        )
    }
}

extension UploadPolicy.MimeConstraint {
    init(_ proto: Flipcash_Blob_V1_MimeTypeConstraints) {
        let image: UploadPolicy.ImageConstraints?
        switch proto.kind {
        case .image(let bounds):
            image = UploadPolicy.ImageConstraints(bounds)
        case nil:
            image = nil
        }

        self.init(
            pattern: proto.mimeTypePattern,
            maxSizeBytes: Int(clamping: proto.maxSizeBytes),
            image: image
        )
    }
}
