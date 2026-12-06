//
//  AccessKeyBackupPolicy.swift
//  Flipcash
//

import Foundation

/// One account's Access Key backup state as this device stores it; a missing record reads as backed up.
nonisolated enum AccessKeyBackupRecord: String, Codable, Sendable {
    /// Not backed up, and the settled balance has not been above zero since creation or migration.
    case required
    /// Not backed up, and the settled balance has been above zero at least once: the prompt is owed.
    case requiredFunded
    /// Backed up. Never goes back to either other case.
    case backedUp

    /// Whether the account still owes a backup, funded or not.
    var needsBackup: Bool {
        switch self {
        case .required, .requiredFunded: true
        case .backedUp: false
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

/// The Access Key backup rules (spec A1, A2), as pure functions so both apps can share the vectors.
nonisolated enum AccessKeyBackupPolicy {

    /// The record after the one-time upgrade migration: an account that started in Group Money
    /// and has nothing stored owes a backup; everything else is left as it is.
    static func migrated(_ stored: AccessKeyBackupRecord?, startedInGroupMoney: Bool) -> AccessKeyBackupRecord? {
        guard stored == nil, startedInGroupMoney else { return stored }
        return .required
    }

    /// The record after a balance update: a positive settled balance latches funding, unless it
    /// lands inside a direct Apple Pay request payment, whose money passes straight through.
    static func funded(
        _ record: AccessKeyBackupRecord?,
        holdsBalance: Bool,
        inDirectPayment: Bool
    ) -> AccessKeyBackupRecord? {
        guard record == .required, holdsBalance, !inDirectPayment else { return record }
        return .requiredFunded
    }

    /// Whether the account is owed the prompt: not backed up, and funded once. Only account
    /// creation and the A1 migration store a record that owes a backup.
    static func isEligible(_ record: AccessKeyBackupRecord?) -> Bool {
        record == .requiredFunded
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

    /// Whether an eligible prompt presents now: at the idle Groups root while in use, or over
    /// whatever screen the app restored to when a foreground armed it, never over a settling
    /// payment or a sheet. An armed foreground stays pending through a sheet and presents when
    /// the sheet closes.
    static func shouldPresent(isEligible: Bool, isForegroundArmed: Bool, surface: Surface) -> Bool {
        guard isEligible, !surface.isSettling, !surface.hasOpenPresentation else { return false }
        return isForegroundArmed || (surface.isGroupsRootIdle && !surface.hasOpenDialog)
    }
}
