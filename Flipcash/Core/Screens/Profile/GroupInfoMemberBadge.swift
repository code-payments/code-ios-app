//
//  GroupInfoMemberBadge.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation

/// The trailing label on a row of the joined private page's Members list.
nonisolated enum GroupInfoMemberBadge: Equatable {
    /// The group's creator.
    case host
    /// The viewer's own row.
    case you
    /// The viewer's own row while their profile has no photo; the row opens the photo picker.
    case addPhoto

    /// The badge for a member, or nil for one who gets none. Host wins over the viewer's own
    /// badge, and Add Photo shows only once the viewer's profile has loaded without a photo.
    init?(isHost: Bool, isSelf: Bool, selfHasPhoto: Bool?) {
        if isHost {
            self = .host
        } else if isSelf {
            self = selfHasPhoto == false ? .addPhoto : .you
        } else {
            return nil
        }
    }

    /// The label's copy.
    var title: String {
        switch self {
        case .host: "Host"
        case .you: "You"
        case .addPhoto: "Add Photo"
        }
    }
}
