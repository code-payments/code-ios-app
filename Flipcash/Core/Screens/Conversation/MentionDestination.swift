//
//  MentionDestination.swift
//  Flipcash
//

import Foundation
import FlipcashCore

/// Where a followed `flipcash.com/<handle>` or `flipcash.com/<userId>` link lands, once the person
/// has been looked up. A tapped `@handle` in a transcript lands through ``MentionTapDestination``.
nonisolated enum MentionDestination: Equatable {
    /// The handle is the viewer's own. Matches a person card linking to the viewer.
    case ownTipCard
    case profile(UserID, origin: UserProfileOrigin)
    /// Nobody has claimed the handle.
    case noSuchAccount
    /// The lookup never got an answer.
    case lookupFailed

    /// Where a handle lands, given its lookup, the person the open DM is with, if any, and the
    /// origin anyone else's profile opens with.
    ///
    /// The counterpart opens the way the DM's own title does, with Mute and without Message, since
    /// Message would lead straight back here. Anyone else gets Message and Send Cash.
    static func destination(
        for lookup: Result<UserLinkFacts, any Error>,
        counterpart: UserID?,
        origin: UserProfileOrigin = .mention
    ) -> Self {
        switch lookup {
        case .success(let facts):
            if facts.isOwn { return .ownTipCard }
            return .profile(facts.userID, origin: facts.userID == counterpart ? .directMessage : origin)
        case .failure(let error):
            return isUnclaimed(error) ? .noSuchAccount : .lookupFailed
        }
    }

    // The server answers an unclaimed handle with an id-less profile, which the lookup throws as
    // `NoSuchAccount`; `notFound` is the same answer if it ever comes back as an error instead.
    fileprivate static func isUnclaimed(_ error: any Error) -> Bool {
        switch error {
        case is NoSuchAccount:                 true
        case let error as ErrorFetchProfile:   error == .notFound
        default:                               false
        }
    }
}

/// Where a tapped `@handle` in a group's or a DM's transcript lands, once the handle has been looked
/// up: the viewer's own tip card, or the member tray for anyone else, which settles for itself what
/// the chat it opened from allows.
nonisolated enum MentionTapDestination: Equatable {
    /// The handle is the viewer's own.
    case ownTipCard
    /// Someone else: the member tray for them, placed in the chat the mention was tapped in.
    case memberTray(UserID)
    /// Nobody has claimed the handle.
    case noSuchAccount
    /// The lookup never got an answer.
    case lookupFailed

    /// Where a handle lands, given its lookup.
    static func destination(for lookup: Result<UserLinkFacts, any Error>) -> Self {
        switch lookup {
        case .success(let facts):
            return facts.isOwn ? .ownTipCard : .memberTray(facts.userID)
        case .failure(let error):
            return MentionDestination.isUnclaimed(error) ? .noSuchAccount : .lookupFailed
        }
    }
}
