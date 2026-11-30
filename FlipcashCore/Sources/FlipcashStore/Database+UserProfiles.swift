//
//  Database+UserProfiles.swift
//  Flipcash
//

import Foundation
import FlipcashCore
import SQLite

/// Keyed cache of other users' `Profile`s. The signed-in user's own profile
/// lives in the singleton `profile` table (`Database+Profile.swift`); this table
/// holds counterpart/tip-recipient/blocked-user profiles keyed by user id.
nonisolated extension Database {

    // MARK: - Get -

    /// The cached profile for `userID`, or `nil` when it hasn't been fetched yet.
    public func getUserProfile(userID: UserID) throws -> Profile? {
        let t = UserProfileTable()
        guard let row = try reader.pluck(t.table.filter(t.userID == userID)) else {
            return nil
        }
        return try JSONDecoder().decode(Profile.self, from: row[t.data])
    }

    // MARK: - Insert -

    /// Cache `profile` under `userID`, replacing any existing row.
    public func upsertUserProfile(_ profile: Profile, userID: UserID) throws {
        try write { writer in
            let t = UserProfileTable()
            let data = try JSONEncoder().encode(profile)
            try writer.run(t.table.upsert(
                t.userID <- userID,
                t.data   <- data,
                onConflictOf: t.userID
            ))
        }
    }

    /// Cache profiles read through `GetProfiles`, which carry only some fields: each one is
    /// merged into the row already held for its user (see `Profile.merging(partial:)`), so a
    /// cached bio, cover or DM fee survives, and stored as is where there is no row yet.
    public func mergeUserProfiles(_ profiles: [UserID: Profile]) throws {
        guard !profiles.isEmpty else { return }
        try write { writer in
            try writer.transaction(.immediate) {
                let t = UserProfileTable()
                for (userID, partial) in profiles {
                    // A row that no longer decodes is replaced rather than failing every write.
                    let cached = try writer.pluck(t.table.filter(t.userID == userID))
                        .flatMap { try? JSONDecoder().decode(Profile.self, from: $0[t.data]) }
                    let merged = cached?.merging(partial: partial) ?? partial
                    try writer.run(t.table.upsert(
                        t.userID <- userID,
                        t.data   <- try JSONEncoder().encode(merged),
                        onConflictOf: t.userID
                    ))
                }
            }
        }
    }

    // MARK: - Delete -

    /// Remove the cached profile for `userID`.
    public func deleteUserProfile(userID: UserID) throws {
        try write { writer in
            let t = UserProfileTable()
            try writer.run(t.table.filter(t.userID == userID).delete())
        }
    }
}
