//
//  FlipClient+Profile.swift
//  FlipcashCore
//
//  Created by Dima Bart on 2025-04-16.
//

import Foundation

extension FlipClient {
    
    public func fetchProfile(userID: UserID, owner: KeyPair) async throws -> Profile {
        try await fetchProfile(.userID(userID), owner: owner)
    }

    /// Fetches the profile behind a claimed handle. The response carries the
    /// user's id, so a caller holding only a handle learns it from the result.
    public func fetchProfile(username: Username, owner: KeyPair) async throws -> Profile {
        try await fetchProfile(.username(username), owner: owner)
    }

    /// Fetches a profile by whichever identifier the caller holds. Used where
    /// the identifier is data — a deep link that may carry either a user id or
    /// a handle — rather than a fixed choice at the call site.
    public func fetchProfile(_ identifier: ProfileIdentifier, owner: KeyPair) async throws -> Profile {
        try await withCheckedThrowingContinuation { c in
            profileService.fetchProfile(identifier, owner: owner) { c.resume(with: $0) }
        }
    }

    /// Fetches the public profiles of 1 to 100 users in one call: one per user the
    /// server knows, in the order `userIDs` first names them, with unknown users
    /// left out. Each profile carries only the user ID, display name, username,
    /// profile picture, join date and Tip Card customization; read anything else
    /// with ``fetchProfile(userID:owner:)``.
    public func fetchProfiles(userIDs: [UserID], owner: KeyPair) async throws -> [Profile] {
        try await profileService.fetchProfiles(userIDs: userIDs, owner: owner)
    }

    /// Sets the caller's display name, which the server moderates before it
    /// persists. Returns the username the server auto-assigned from the name,
    /// or nil when it assigned none; callers should prefer it over assuming
    /// the caller's username is unchanged.
    @discardableResult
    public func setDisplayName(_ displayName: String, owner: KeyPair) async throws -> Username? {
        try await profileService.setDisplayName(displayName, owner: owner)
    }

    /// Claims `username` for the caller, replacing any handle already set.
    /// The server moderates it and may charge for it, so this throws on a
    /// taken, reserved, or unaffordable handle as well as a malformed one.
    public func setUsername(_ username: Username, owner: KeyPair) async throws {
        try await profileService.setUsername(username, owner: owner)
    }

    /// Attaches an already-finalized blob as the caller's profile picture.
    public func setProfilePicture(blobID: BlobID, owner: KeyPair) async throws {
        try await profileService.setProfilePicture(blobID: blobID, owner: owner)
    }

    /// Attaches an already-finalized blob as the caller's cover picture. Returns the picture the
    /// server derived from it, or nil when the response carried none.
    @discardableResult
    public func setCoverPicture(blobID: BlobID, owner: KeyPair) async throws -> ProfilePicture? {
        try await profileService.setCoverPicture(blobID: blobID, owner: owner)
    }

    /// Sets the caller's bio, which the server moderates before it persists. An empty string
    /// clears it.
    public func setBio(_ bio: String, owner: KeyPair) async throws {
        try await profileService.setBio(bio, owner: owner)
    }

    /// Updates the caller's Tip Card customization. The server validates the
    /// colour and falls back to the default for anything left unset.
    public func updateFlipcard(_ customization: TipCardCustomization, owner: KeyPair) async throws {
        try await profileService.updateFlipcard(color: customization.colorProto, owner: owner)
    }

    /// Sets the minimum fee another user must pay to initialize a DM chat with
    /// the caller, replacing any fee already set.
    public func setMinDmChatInitFee(_ fee: FiatAmount, owner: KeyPair) async throws {
        try await profileService.setMinDmChatInitFee(fee, owner: owner)
    }
}
