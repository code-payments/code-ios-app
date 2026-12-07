//
//  AccessKeyBackupPolicy.swift
//  Flipcash
//

import Foundation

/// One account's Access Key backup state as this device stores it; a missing record reads as backed up.
/// Whether an unbacked account is owed the prompt is read from its balance each time, never stored.
nonisolated enum AccessKeyBackupRecord: String, Codable, Sendable {
    /// Not backed up.
    case required
    /// Backed up. Never goes back to `required`.
    case backedUp

    /// Whether the account still owes a backup.
    var needsBackup: Bool {
        switch self {
        case .required: true
        case .backedUp: false
        }
    }

    /// Reads a record an earlier build stored as `requiredFunded` as `required`.
    init(from decoder: any Decoder) throws {
        let raw = try decoder.singleValueContainer().decode(String.self)
        switch raw {
        case "required", "requiredFunded": self = .required
        case "backedUp": self = .backedUp
        default:
            throw DecodingError.dataCorrupted(.init(codingPath: decoder.codingPath, debugDescription: "Unknown record \(raw)"))
        }
    }
}

/// How the backup was made, for the "Access Key Backed Up" event's `method`.
nonisolated enum AccessKeyBackupMethod: String, Sendable {
    case photos
    case screenshot
    case screenshotConfirmed = "screenshot_confirmed"
    case settings
}

/// The Access Key backup rules (spec A1, A2 screen state), as pure functions so both apps can share the vectors.
nonisolated enum AccessKeyBackupPolicy {

    /// The record after the one-time upgrade migration: an account that started in Group Money
    /// and has nothing stored owes a backup; everything else is left as it is.
    static func migrated(_ stored: AccessKeyBackupRecord?, startedInGroupMoney: Bool) -> AccessKeyBackupRecord? {
        guard stored == nil, startedInGroupMoney else { return stored }
        return .required
    }

    /// What is on screen when the prompt asks whether it may present.
    struct Surface: Equatable, Sendable {
        /// The Groups tab root with nothing pushed or presented over it.
        var isGroupsRootIdle: Bool
        /// A router sheet (open or still animating out), a screen's own tray, or the bill is up.
        /// SwiftUI cannot raise the cover over it, so the prompt waits for it to close on any path.
        var hasOpenPresentation: Bool
        /// A session dialog is up. It draws in its own window above the cover, so it holds only
        /// the in-use path, which needs nothing presented over the Groups root.
        var hasOpenDialog: Bool
        /// A payment is settling or a processing screen is showing.
        var isSettling: Bool

        /// A surface that allows nothing, for before the first report from the shell.
        static let unknown = Surface(isGroupsRootIdle: false, hasOpenPresentation: true, hasOpenDialog: true, isSettling: true)
    }

    /// Whether the screen state is a presentation point: the idle Groups root while in use, or
    /// whatever screen the app restored to when a foreground armed it, never a settling payment or
    /// a sheet. An armed foreground stays pending through a sheet and presents when the sheet closes.
    static func isAtPresentationPoint(isForegroundArmed: Bool, surface: Surface) -> Bool {
        guard !surface.isSettling, !surface.hasOpenPresentation else { return false }
        return isForegroundArmed || (surface.isGroupsRootIdle && !surface.hasOpenDialog)
    }
}
