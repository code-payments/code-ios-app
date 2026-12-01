//
//  PhoneLinkedEvent.swift
//  Flipcash
//

import FlipcashCore

/// Decides whether a profile fetch reports `Analytics.phoneNumberLinked()`.
struct PhoneLinkedEvent {

    private var skipsNextFetch: Bool

    /// `profileRebuilt` is true when this launch's store rebuilt the `profile` unit, so the first
    /// fetch has no stored profile to compare against and is skipped.
    init(profileRebuilt: Bool) {
        skipsNextFetch = profileRebuilt
    }

    /// Whether the fetch that returned `fetched`, replacing `stored`, linked a phone for the first time.
    mutating func shouldReport(fetched: Profile, stored: Profile?) -> Bool {
        defer { skipsNextFetch = false }
        return !skipsNextFetch && fetched.hasNewlyLinkedPhone(since: stored)
    }
}
