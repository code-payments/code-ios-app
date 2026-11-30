//
//  ProfileService.swift
//  FlipchatServices
//
//  Created by Dima Bart.
//  Copyright © 2021 Code Inc. All rights reserved.
//

import Foundation
import FlipcashAPI
import GRPCCore

private let logger = Logger(label: "flipcash.profile-service")

final class ProfileService: Sendable {

    private let service: Flipcash_Profile_V1_Profile.Client<AppTransport>

    init(client: GRPCClient<AppTransport>) {
        self.service = Flipcash_Profile_V1_Profile.Client(wrapping: client)
    }

    /// Fetches the profile `identifier` names — by user id, or by the handle the
    /// user has claimed.
    func fetchProfile(_ identifier: ProfileIdentifier, owner: KeyPair, completion: @Sendable @escaping (Result<Profile, Error>) -> Void) {
        logger.info("Fetching profile", metadata: ["identifier": "\(identifier)"])

        let request = Flipcash_Profile_V1_GetProfileRequest.with {
            $0.identifier = identifier.proto
            $0.auth = owner.authFor(message: $0)
        }

        Task {
            do {
                let response = try await service.getProfile(request, options: .unaryDefault)

                let error = ErrorFetchProfile(rawValue: response.result.rawValue) ?? .unknown
                if error == .ok {
                    logger.info("Profile fetched successfully")
                    do {
                        let profile = try Profile(response.userProfile)
                        await MainActor.run { completion(.success(profile)) }
                    } catch {
                        await MainActor.run { completion(.failure(error)) }
                    }

                } else if error == .notFound {
                    logger.info("Profile not found, returning empty profile")
                    await MainActor.run { completion(.success(.empty)) }

                } else {
                    logger.error("Failed to fetch profile", metadata: ["identifier": "\(identifier)"])
                    await MainActor.run { completion(.failure(error)) }
                }
            } catch let error as RPCError {
                await MainActor.run { completion(.failure(ErrorFetchProfile.from(transportError: error))) }
            } catch {
                await MainActor.run { completion(.failure(ErrorFetchProfile.unknown)) }
            }
        }
    }

    /// Fetches the public profiles of up to 100 users in one call, one per user
    /// the server knows, in the order `userIDs` first names them.
    func fetchProfiles(userIDs: [UserID], owner: KeyPair) async throws -> [Profile] {
        logger.info("Fetching profiles", metadata: ["count": "\(userIDs.count)"])

        var request = Flipcash_Profile_V1_GetProfilesRequest()
        request.userIds = userIDs.map(\.proto)
        request.auth    = owner.authFor(message: request)

        let response: Flipcash_Profile_V1_GetProfilesResponse
        do {
            response = try await service.getProfiles(request, options: .unaryDefault)
        } catch let error as RPCError {
            throw ErrorFetchProfiles.from(transportError: error)
        } catch {
            throw ErrorFetchProfiles.unknown
        }

        let error = ErrorFetchProfiles(rawValue: response.result.rawValue) ?? .unknown
        guard error == .ok else {
            logger.error("Failed to fetch profiles", metadata: ["error": "\(error)"])
            throw error
        }
        let profiles = try Profile.profiles(from: response)
        logger.info("Profiles fetched", metadata: ["count": "\(profiles.count)"])
        return profiles
    }

    // MARK: - Setters -
    // Async-native, unlike `fetchProfile` above: a continuation over a detached
    // Task never propagates cancellation into the RPC.

    @discardableResult
    func setDisplayName(_ displayName: String, owner: KeyPair) async throws -> Username? {
        var request = Flipcash_Profile_V1_SetDisplayNameRequest()
        request.displayName = displayName
        request.auth        = owner.authFor(message: request)

        do {
            let response = try await service.setDisplayName(request, options: .unaryDefault)

            switch response.result {
            case .ok:
                logger.info("Display name set")
                return response.hasUsername ? Username(response.username) : nil
            case .invalidDisplayName:
                throw ErrorProfile.invalidDisplayName
            case .denied:
                throw ErrorProfile.denied
            case .failedModerated:
                throw ErrorProfile.moderated(response.flaggedCategory)
            case .UNRECOGNIZED:
                throw ErrorProfile.unknown
            }
        } catch let error as ErrorProfile {
            throw error
        } catch {
            throw ErrorProfile.network(error)
        }
    }

    func setUsername(_ username: Username, owner: KeyPair) async throws {
        var request = Flipcash_Profile_V1_SetUsernameRequest()
        request.username = username.proto
        request.auth     = owner.authFor(message: request)

        do {
            let response = try await service.setUsername(request, options: .unaryDefault)

            switch response.result {
            case .ok:
                logger.info("Username set")
            case .invalidUsername:
                throw ErrorProfile.invalidUsername
            case .denied:
                throw ErrorProfile.denied
            case .alreadyTaken:
                throw ErrorProfile.usernameTaken
            case .failedModerated:
                throw ErrorProfile.moderated(response.flaggedCategory)
            case .insufficientBalance:
                throw ErrorProfile.insufficientBalance
            case .reservedWord:
                throw ErrorProfile.reservedWord
            case .UNRECOGNIZED:
                throw ErrorProfile.unknown
            }
        } catch let error as ErrorProfile {
            throw error
        } catch {
            throw ErrorProfile.network(error)
        }
    }

    func setProfilePicture(blobID: BlobID, owner: KeyPair) async throws {
        var request = Flipcash_Profile_V1_SetProfilePictureRequest()
        request.blobID = .with { $0.value = blobID.data }
        request.auth   = owner.authFor(message: request)

        do {
            let response = try await service.setProfilePicture(request, options: .unaryDefault)

            switch response.result {
            case .ok:
                logger.info("Profile picture set", metadata: ["blobId": "\(blobID)"])

            case .denied:
                throw ErrorProfile.denied
            case .blobNotFound:
                throw ErrorProfile.blobNotFound
            case .blobNotReady:
                throw ErrorProfile.blobNotReady
            case .blobRejected:
                throw ErrorProfile.blobRejected
            case .invalidBlob:
                throw ErrorProfile.invalidBlob
            case .UNRECOGNIZED:
                throw ErrorProfile.unknown
            }
        } catch let error as ErrorProfile {
            throw error
        } catch {
            throw ErrorProfile.network(error)
        }
    }

    /// Attaches an already-finalized blob as the caller's cover picture and returns the picture
    /// the server derived from it, or `nil` when it carries no original rendition.
    @discardableResult
    func setCoverPicture(blobID: BlobID, owner: KeyPair) async throws -> ProfilePicture? {
        var request = Flipcash_Profile_V1_SetCoverPictureRequest()
        request.blobID = .with { $0.value = blobID.data }
        request.auth   = owner.authFor(message: request)

        do {
            let response = try await service.setCoverPicture(request, options: .unaryDefault)

            switch response.result {
            case .ok:
                logger.info("Cover picture set", metadata: ["blobId": "\(blobID)"])
                return response.hasCoverPicture ? ProfilePicture(response.coverPicture) : nil

            case .denied:
                throw ErrorProfile.denied
            case .blobNotFound:
                throw ErrorProfile.blobNotFound
            case .blobNotReady:
                throw ErrorProfile.blobNotReady
            case .blobRejected:
                throw ErrorProfile.blobRejected
            case .invalidBlob:
                throw ErrorProfile.invalidBlob
            case .UNRECOGNIZED:
                throw ErrorProfile.unknown
            }
        } catch let error as ErrorProfile {
            throw error
        } catch {
            throw ErrorProfile.network(error)
        }
    }

    /// Sets the caller's bio, which the server moderates before it persists. An empty string
    /// clears it.
    func setBio(_ bio: String, owner: KeyPair) async throws {
        var request = Flipcash_Profile_V1_SetBioRequest()
        request.bio  = bio
        request.auth = owner.authFor(message: request)

        do {
            let response = try await service.setBio(request, options: .unaryDefault)

            switch response.result {
            case .ok:
                logger.info("Bio set")
            case .invalidBio:
                throw ErrorProfile.invalidBio
            case .denied:
                throw ErrorProfile.denied
            case .failedModerated:
                throw ErrorProfile.moderated(response.flaggedCategory)
            case .UNRECOGNIZED:
                throw ErrorProfile.unknown
            }
        } catch let error as ErrorProfile {
            throw error
        } catch {
            throw ErrorProfile.network(error)
        }
    }

    func updateFlipcard(color: Flipcash_Common_V1_Color, owner: KeyPair) async throws {
        logger.info("Updating flipcard")

        var request = Flipcash_Profile_V1_UpdateFlipcardRequest()
        request.color = color
        request.auth  = owner.authFor(message: request)

        do {
            let response = try await service.updateFlipcard(request, options: .unaryDefault)
            let error = ErrorUpdateFlipcard(rawValue: response.result.rawValue) ?? .unknown
            guard error == .ok else {
                logger.error("Failed to update flipcard", metadata: ["error": "\(error)"])
                throw error
            }
            logger.info("Flipcard updated")
        } catch let error as ErrorUpdateFlipcard {
            throw error
        } catch let error as RPCError {
            throw ErrorUpdateFlipcard.from(transportError: error)
        } catch {
            throw ErrorUpdateFlipcard.unknown
        }
    }

    /// Sets the minimum fee another user must pay to initialize a DM chat with
    /// the caller, replacing any fee already set.
    func setMinDmChatInitFee(_ fee: FiatAmount, owner: KeyPair) async throws {
        logger.info("Setting minimum DM chat init fee")

        var request = Flipcash_Profile_V1_SetMinDmChatInitFeeRequest()
        request.minDmChatInitFee = .with {
            $0.currency     = fee.currency.rawValue
            $0.nativeAmount = fee.doubleValue
        }
        request.auth = owner.authFor(message: request)

        do {
            let response = try await service.setMinDmChatInitFee(request, options: .unaryDefault)
            let error = ErrorSetMinDmChatInitFee(rawValue: response.result.rawValue) ?? .unknown
            guard error == .ok else {
                logger.error("Failed to set minimum DM chat init fee", metadata: [
                    "error": "\(error)",
                    "currency": "\(fee.currency.rawValue)",
                    "amount": "\(fee.value)",
                ])
                throw error
            }
            logger.info("Minimum DM chat init fee set")
        } catch let error as ErrorSetMinDmChatInitFee {
            throw error
        } catch let error as RPCError {
            throw ErrorSetMinDmChatInitFee.from(transportError: error)
        } catch {
            throw ErrorSetMinDmChatInitFee.unknown
        }
    }
}

// MARK: - Errors -

public enum ErrorFetchProfile: Int, Error {
    case ok
    case notFound
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

extension ErrorFetchProfile: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .notFound: .info
        case .unknown, .rejected: .error
        }
    }
}

public enum ErrorFetchProfiles: Int, Error {
    case ok
    case unknown          = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

extension ErrorFetchProfiles: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .unknown, .rejected: .error
        }
    }
}

public enum ErrorUpdateFlipcard: Int, Error {
    case ok
    case denied
    /// The requested colour failed server-side validation (bad hex).
    case invalidColor
    case unknown = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

extension ErrorUpdateFlipcard: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .invalidColor: .info
        case .unknown, .rejected: .error
        }
    }
}

public enum ErrorSetMinDmChatInitFee: Int, Error {
    case ok
    case denied
    /// e.g. unsupported currency, or amount outside the allowed range.
    case invalidAmount
    case unknown = -1
    case transportFailure = -2
    case cancelled = -3
    case rejected = -4
}

extension ErrorSetMinDmChatInitFee: ServerError, TransportClassifiableError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .ok, .transportFailure: .suppressed
        case .cancelled: .info
        case .denied, .invalidAmount: .info
        case .unknown, .rejected: .error
        }
    }
}

public enum ErrorProfile: Error, Sendable {
    case denied
    case invalidDisplayName
    case invalidBio
    case invalidUsername
    case usernameTaken
    case reservedWord
    case insufficientBalance
    case moderated(Flipcash_Moderation_V1_FlaggedCategory)
    case blobNotFound
    case blobNotReady
    case blobRejected
    case invalidBlob
    case unknown
    case network(Error)
}

extension ErrorProfile: ServerError {
    public var reportingLevel: ErrorReportingLevel {
        switch self {
        case .denied, .invalidDisplayName, .invalidBio, .moderated,
             .invalidUsername, .usernameTaken, .reservedWord, .insufficientBalance,
             .blobNotFound, .blobNotReady, .blobRejected, .invalidBlob:
            .info
        case .unknown:
            .error
        case .network(let error):
            (error as? ServerError)?.reportingLevel ?? .error
        }
    }
}
