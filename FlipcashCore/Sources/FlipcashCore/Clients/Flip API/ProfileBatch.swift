//
//  ProfileBatch.swift
//  FlipcashCore
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation

/// The result of reading many users' public profiles through `GetProfiles`, one request per
/// ``maxUserIDs`` users.
public struct ProfileBatch {

    /// The most user ids one `GetProfiles` request may name.
    public static let maxUserIDs = 100

    /// The profiles the server returned, keyed by the user id each one carries.
    public private(set) var profiles: [UserID: Profile] = [:]

    /// Users whose request failed. A user asked about that is in neither this set nor
    /// ``profiles`` is one the server left out, which it does for a user it doesn't know.
    public private(set) var failed: Set<UserID> = []

    /// The error the last failed request threw, for the caller's log.
    public private(set) var error: (any Error)?

    /// `userIDs` with repeats dropped, in first-seen order, split into requests of at most
    /// ``maxUserIDs`` ids. Empty when there is nothing to ask about.
    public static func requests(for userIDs: some Sequence<UserID>) -> [[UserID]] {
        var seen: Set<UserID> = []
        return userIDs.filter { seen.insert($0).inserted }.chunked(into: maxUserIDs)
    }

    /// Reads `userIDs` through `fetch`, one call per request from ``requests(for:)``, in sequence.
    /// A failed request marks its users ``failed`` and the requests after it still run; nothing
    /// is retried.
    public static func fetch(
        _ userIDs: some Sequence<UserID>,
        isolation: isolated (any Actor)? = #isolation,
        using fetch: ([UserID]) async throws -> [Profile]
    ) async -> ProfileBatch {
        var batch = ProfileBatch()
        for request in requests(for: userIDs) {
            do {
                let profiles = try await fetch(request)
                let asked = Set(request)
                // Keyed by the id the profile carries: the server leaves unknown users out, so
                // a profile's position says nothing about whose it is.
                for profile in profiles {
                    guard let userID = profile.userID, asked.contains(userID) else { continue }
                    batch.profiles[userID] = profile
                }
            } catch {
                batch.failed.formUnion(request)
                batch.error = error
            }
        }
        return batch
    }
}
