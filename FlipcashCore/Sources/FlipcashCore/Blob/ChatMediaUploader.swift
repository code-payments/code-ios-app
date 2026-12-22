//
//  ChatMediaUploader.swift
//  FlipcashCore
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import CoreGraphics
import Foundation
import ImageIO

private let logger = Logger(label: "flipcash.chat-media-upload")

/// The blob calls a chat photo upload makes, in the order it makes them.
///
/// The owner is bound by the conformer, so the upload never handles keys.
@MainActor
public protocol ChatMediaBlobStoring {

    /// Returns the upload constraints in force for the owner.
    func uploadPolicy() async throws -> UploadPolicy

    /// Stores `data` and returns its blob, before the server has finalized it. `onProgress` hears
    /// the bytes going out, from any thread.
    func storeBlob(_ data: Data, mimeType: String, onProgress: @escaping @Sendable (BlobUploadProgress) -> Void) async throws -> BlobID

    /// Stores `image` end-to-end encrypted with `seal` for its DM and returns the blob, before the
    /// server has finalized it. `onProgress` hears the sealed bytes going out, from any thread.
    func storeEncryptedBlob(_ image: Data, seal: ChatSeal, onProgress: @escaping @Sendable (BlobUploadProgress) -> Void) async throws -> EncryptedBlobUpload

    /// Returns once the blob is servable, throwing `ErrorBlob.rejected` when it is refused and
    /// `ErrorBlob.timedOut` when it is still processing.
    func awaitBlobFinalization(blobID: BlobID) async throws
}

/// A chat photo uploaded and finalized, in the form its message references it.
public enum UploadedPhoto: Hashable, Sendable, Codable {
    /// A plaintext blob, whose metadata the server derives.
    case plain(BlobID)
    /// A blob end-to-end encrypted for the chat, with the metadata its sealed message carries.
    case sealed(SealedPhoto)

    /// The finalized blob.
    public var blobID: BlobID {
        switch self {
        case .plain(let blobID):  blobID
        case .sealed(let photo):  photo.blobID
        }
    }
}

/// Why a chat photo did not upload.
public enum ChatMediaUploadError: Error {
    /// The upload policy accepts no JPEG.
    case noMatchingConstraint
    /// The upload policy allows the owner no end-to-end encrypted upload.
    case encryptionNotAllowed
    /// The chat's seal could not be built, so the photo cannot be encrypted for it.
    case sealUnavailable(Error)
    /// The photo could not be encoded within the policy's size ceiling.
    case encodingFailed(ChatMediaEncoder.Error)
    /// The server refused the stored bytes.
    case rejected(BlobRejectionReason)
    /// The upload failed for a reason other than the bytes themselves, after any automatic retries.
    case failed(Error)

    /// Whether the send can never succeed, so nothing about it is worth keeping: the server refused
    /// the bytes, or the photo can't be uploaded again.
    public var isTerminal: Bool {
        switch self {
        case .rejected:
            true
        case .noMatchingConstraint, .encryptionNotAllowed, .sealUnavailable, .encodingFailed, .failed:
            !isRetryable
        }
    }

    /// Whether uploading the same photo again could succeed.
    public var isRetryable: Bool {
        switch self {
        case .noMatchingConstraint, .encryptionNotAllowed, .encodingFailed:
            false
        case .sealUnavailable(let error):
            // A peer key that couldn't be fetched may arrive, as may a chat lost to the network
            // (transport failures classify as suppressed); one shared-core refuses never will.
            error is PeerKeyUnavailable || (error as? ServerError)?.reportingLevel == .suppressed
        case .rejected(let reason):
            switch reason {
            case .moderation:
                false
            case .unsupportedType, .mismatchedType, .tooLarge, .corrupt, .privacyMetadata, .internal, .unknown, .unrecognized:
                true
            }
        case .failed:
            true
        }
    }
}

extension ChatMediaUploadError: ServerError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .noMatchingConstraint, .encryptionNotAllowed, .encodingFailed:
            .error
        case .sealUnavailable(let error):
            error is PeerKeyUnavailable ? .info : (error as? ServerError)?.reportingLevel ?? .error
        case .rejected:
            .info
        case .failed(let error):
            (error as? ServerError)?.reportingLevel ?? .error
        }
    }
}

/// Turns a staged photo into a finalized blob: downscaled to the upload policy's bounds, encoded
/// down the JPEG quality ladder, stored, and awaited until the server has finalized it. In a chat
/// that encrypts, the bytes are encrypted for it before they leave the device.
@MainActor
public struct ChatMediaUploader {

    /// The seal to encrypt a photo with, or nil when the chat takes plaintext photos.
    public typealias SealProvider = @MainActor () async throws -> ChatSeal?

    public let blob: any ChatMediaBlobStoring

    /// Decides at upload time whether the photo is encrypted, the same decision text sends make.
    public var seal: SealProvider = { nil }

    /// The wait before each automatic retry of a store that failed in transit; one entry per retry.
    public var backoff: [Duration] = [.seconds(1), .seconds(2), .seconds(4)]

    /// Runs right before each store attempt, with no wait in between, including the automatic
    /// retries. A throw stops the upload with ``ChatMediaUploadError/sealUnavailable(_:)`` before
    /// any bytes leave, so a send whose checks stopped passing during the policy read or a backoff
    /// stores nothing.
    public var storeMayGo: @MainActor () throws -> Void = {}

    public init(
        blob: any ChatMediaBlobStoring,
        seal: @escaping SealProvider = { nil },
        backoff: [Duration] = [.seconds(1), .seconds(2), .seconds(4)],
        storeMayGo: @escaping @MainActor () throws -> Void = {}
    ) {
        self.blob = blob
        self.seal = seal
        self.backoff = backoff
        self.storeMayGo = storeMayGo
    }

    /// Returns the finalized photo for `image`, throwing `ChatMediaUploadError`.
    ///
    /// `onPrepared` receives the uploaded pixel width and height once, before any bytes are stored.
    /// `onEncoded` receives the JPEG that will be stored, before it is, so the caller can keep the
    /// exact bytes. `onStored` receives the photo once its bytes are stored, before the server has
    /// finalized it, so a failed wait can resume through ``finalize(_:progress:)`` instead of
    /// storing again. `progress`, when given, follows each store attempt's bytes and then the
    /// server's processing.
    public func upload(
        _ image: CGImage,
        orientation: CGImagePropertyOrientation = .up,
        progress: (any ChatPhotoUploadProgress)? = nil,
        onStored: (UploadedPhoto) -> Void = { _ in },
        onPrepared: (Int, Int) -> Void,
        onEncoded: (Data) -> Void = { _ in }
    ) async throws -> UploadedPhoto {
        let (chatSeal, bounds, maxSizeBytes) = try await resolveConstraints()
        guard maxSizeBytes > 0 else {
            throw ChatMediaUploadError.encodingFailed(.encodingFailed)
        }

        let isSideways: Bool
        switch orientation {
        case .left, .leftMirrored, .right, .rightMirrored:
            isSideways = true
        case .up, .upMirrored, .down, .downMirrored:
            isSideways = false
        }

        let target = ChatMediaDownscale.target(
            sourceWidth: isSideways ? image.height : image.width,
            sourceHeight: isSideways ? image.width : image.height,
            maxWidth: bounds?.maxWidth ?? 0,
            maxHeight: bounds?.maxHeight ?? 0,
            maxPixels: bounds?.maxPixels ?? 0
        )
        onPrepared(target.width, target.height)

        let data: Data
        do {
            data = try await Self.encode(image, orientation: orientation, target: target, maxSizeBytes: maxSizeBytes)
        } catch let error as ChatMediaEncoder.Error {
            throw ChatMediaUploadError.encodingFailed(error)
        }
        onEncoded(data)

        return try await storeAndFinalize(data, width: target.width, height: target.height, chatSeal: chatSeal, progress: progress, onStored: onStored)
    }

    /// Returns the finalized photo for `jpeg`, bytes an earlier ``upload(_:progress:onStored:onPrepared:onEncoded:)``
    /// produced, stored as they are rather than encoded again; throws `ChatMediaUploadError`.
    public func upload(
        jpeg: Data,
        progress: (any ChatPhotoUploadProgress)? = nil,
        onStored: (UploadedPhoto) -> Void = { _ in },
        onPrepared: (Int, Int) -> Void
    ) async throws -> UploadedPhoto {
        let (chatSeal, _, _) = try await resolveConstraints()
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let properties = CGImageSourceCopyPropertiesAtIndex(source, 0, nil) as? [CFString: Any],
              let width = properties[kCGImagePropertyPixelWidth] as? Int,
              let height = properties[kCGImagePropertyPixelHeight] as? Int else {
            throw ChatMediaUploadError.encodingFailed(.encodingFailed)
        }
        onPrepared(width, height)
        return try await storeAndFinalize(jpeg, width: width, height: height, chatSeal: chatSeal, progress: progress, onStored: onStored)
    }

    /// The seal for this photo and the policy's bounds and size ceiling for the form it goes out in.
    private func resolveConstraints() async throws -> (ChatSeal?, UploadPolicy.ImageConstraints?, Int) {
        let chatSeal: ChatSeal?
        do {
            chatSeal = try await seal()
        } catch {
            try Task.checkCancellation()
            logger.info("No seal for chat photo", metadata: ["error": "\(error)"])
            throw ChatMediaUploadError.sealUnavailable(error)
        }

        let policy: UploadPolicy
        do {
            policy = try await blob.uploadPolicy()
        } catch {
            try Task.checkCancellation()
            throw ChatMediaUploadError.failed(error)
        }

        if chatSeal != nil {
            guard let encrypted = policy.encrypted else {
                logger.warning("Upload policy allows no encrypted chat photo", metadata: ["policyVersion": "\(policy.version)"])
                throw ChatMediaUploadError.encryptionNotAllowed
            }
            // The ceiling covers the sealed blob, so the image must leave room for nonce and tag.
            return (chatSeal, encrypted.image, encrypted.maxSizeBytes - EncryptedBlobUpload.overhead)
        } else {
            guard let constraint = policy.constraint(for: ChatMediaEncoder.mimeType) else {
                logger.warning("Upload policy accepts no chat photo", metadata: ["policyVersion": "\(policy.version)"])
                throw ChatMediaUploadError.noMatchingConstraint
            }
            return (nil, constraint.image, constraint.maxSizeBytes)
        }
    }

    private func storeAndFinalize(
        _ data: Data,
        width: Int,
        height: Int,
        chatSeal: ChatSeal?,
        progress: (any ChatPhotoUploadProgress)?,
        onStored: (UploadedPhoto) -> Void
    ) async throws -> UploadedPhoto {
        // Byte counts arrive on URLSession's delegate queue.
        let onBytes: @Sendable (BlobUploadProgress) -> Void = { [weak progress] bytes in
            Task { @MainActor in progress?.didUpload(bytes) }
        }

        let uploaded: UploadedPhoto
        if let chatSeal {
            // The blurhash reads only the plaintext, so it encodes while the ciphertext uploads.
            async let blurhash = Self.blurhash(of: data)
            let stored = try await store(progress: progress) { try await blob.storeEncryptedBlob(data, seal: chatSeal, onProgress: onBytes) }
            uploaded = .sealed(SealedPhoto(
                blobID: stored.blobID,
                mimeType: ChatMediaEncoder.mimeType,
                sizeBytes: stored.plaintextSize,
                width: width,
                height: height,
                blurhash: await blurhash
            ))
        } else {
            uploaded = .plain(try await store(progress: progress) { try await blob.storeBlob(data, mimeType: ChatMediaEncoder.mimeType, onProgress: onBytes) })
        }

        onStored(uploaded)
        return try await finalize(uploaded, progress: progress)
    }

    /// Returns `photo` once the server has finalized its stored bytes, throwing
    /// `ChatMediaUploadError`.
    public func finalize(_ photo: UploadedPhoto, progress: (any ChatPhotoUploadProgress)? = nil) async throws -> UploadedPhoto {
        progress?.beginProcessing()

        do {
            try await blob.awaitBlobFinalization(blobID: photo.blobID)
        } catch ErrorBlob.rejected(let reason) {
            throw ChatMediaUploadError.rejected(reason)
        } catch {
            try Task.checkCancellation()
            throw ChatMediaUploadError.failed(error)
        }

        return photo
    }

    /// Stores `data`, retrying through `backoff` while the failure is in transit.
    private func store<Stored>(progress: (any ChatPhotoUploadProgress)?, _ attemptStore: () async throws -> Stored) async throws -> Stored {
        var attempt = 0
        while true {
            do {
                try storeMayGo()
            } catch {
                logger.info("Chat photo store stopped by its check", metadata: ["error": "\(error)"])
                throw ChatMediaUploadError.sealUnavailable(error)
            }
            // A retried store sends every byte again.
            progress?.beginAttempt()
            do {
                return try await attemptStore()
            } catch {
                try Task.checkCancellation()

                if let error = error as? ErrorBlob {
                    switch error {
                    case .rejected(let reason):
                        throw ChatMediaUploadError.rejected(reason)
                    case .network, .uploadFailed, .timedOut, .unknown:
                        break
                    case .uploadDenied, .unsupportedType, .tooLarge, .quotaExceeded, .notFound, .notUploaded:
                        throw ChatMediaUploadError.failed(error)
                    }
                }

                guard attempt < backoff.count else {
                    throw ChatMediaUploadError.failed(error)
                }

                logger.info("Retrying chat photo store", metadata: [
                    "attempt": "\(attempt + 1)",
                    "error": "\(error)",
                ])
                try await Task.sleep(for: backoff[attempt])
                attempt += 1
            }
        }
    }

    /// Encodes off the main actor, since drawing and compressing a full-size photo takes a while.
    @concurrent
    private nonisolated static func encode(
        _ image: CGImage,
        orientation: CGImagePropertyOrientation,
        target: ChatMediaDownscale.Target,
        maxSizeBytes: Int
    ) async throws -> Data {
        try ChatMediaEncoder().encode(image, orientation: orientation, target: target, maxSizeBytes: maxSizeBytes)
    }

    /// The BlurHash of the encoded photo, which a recipient of an encrypted photo draws until it
    /// decrypts, since the server cannot derive one. Empty when the bytes don't decode, which the
    /// contract allows.
    @concurrent
    public nonisolated static func blurhash(of jpeg: Data) async -> String {
        guard let source = CGImageSourceCreateWithData(jpeg as CFData, nil),
              let thumbnail = CGImageSourceCreateThumbnailAtIndex(source, 0, [
                  kCGImageSourceCreateThumbnailFromImageAlways: true,
                  kCGImageSourceCreateThumbnailWithTransform: true,
                  kCGImageSourceThumbnailMaxPixelSize: 64,
              ] as CFDictionary) else { return "" }
        let landscape = thumbnail.width >= thumbnail.height
        return BlurHashEncoder.encode(thumbnail, componentsX: landscape ? 4 : 3, componentsY: landscape ? 3 : 4) ?? ""
    }
}

/// What a photo upload reports about its progress, so the app can drive a bubble's overlay while an
/// extension drives a plain progress bar.
@MainActor
public protocol ChatPhotoUploadProgress: AnyObject, Sendable {

    /// Starts an upload attempt over, including a retried store.
    func beginAttempt()

    /// Records bytes sent to storage.
    func didUpload(_ progress: BlobUploadProgress)

    /// Records that the bytes are stored and the server is finalizing them.
    func beginProcessing()
}
