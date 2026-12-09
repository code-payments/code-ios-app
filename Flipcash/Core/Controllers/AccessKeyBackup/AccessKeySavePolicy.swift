//
//  AccessKeySavePolicy.swift
//  Flipcash
//

import Foundation

/// The Photos add-only authorization as the backup prompt reads it, free of `Photos` types.
nonisolated enum PhotosAccess: Equatable, Sendable {
    case notDetermined
    case authorized
    case denied
    case restricted
}

/// What a Save tap on the backup prompt does next (spec A4, A6a).
nonisolated enum AccessKeySaveStep: Equatable, Sendable {
    /// Ask for add-only Photos access, then decide again from the answer.
    case requestAuthorization
    /// Write the Access Key image.
    case write
    /// Stay on the prompt without a dialog.
    case stay
    /// Show "Failed to Save"; `showsScreenshotLink` adds the confirmation link, for causes Settings
    /// can't fix.
    case failedToSave(showsScreenshotLink: Bool)
}

/// Every Photos decision the backup prompt makes; the prompt model only carries them out.
nonisolated enum AccessKeySavePolicy {

    /// The step for a Save tap at `access`.
    static func stepForTap(_ access: PhotosAccess) -> AccessKeySaveStep {
        switch access {
        case .notDetermined: .requestAuthorization
        case .authorized:    .write
        case .denied:        .failedToSave(showsScreenshotLink: false)
        case .restricted:    .failedToSave(showsScreenshotLink: true)
        }
    }

    /// The step after the native prompt answers with `access`; "Don't Allow" stays without a dialog.
    static func stepAfterRequest(_ access: PhotosAccess) -> AccessKeySaveStep {
        switch access {
        case .authorized:    .write
        case .denied:        .stay
        case .restricted:    .failedToSave(showsScreenshotLink: true)
        case .notDetermined: .stay
        }
    }

    /// The step when a write fails while authorized: no Settings change can fix it.
    static let stepAfterWriteFailure: AccessKeySaveStep = .failedToSave(showsScreenshotLink: true)

    /// Whether returning to the foreground writes without a tap: only after a refused tap, once
    /// access is granted (A4 step 5).
    static func writesOnForeground(_ access: PhotosAccess, afterRefusedTap: Bool) -> Bool {
        afterRefusedTap && access == .authorized
    }
}
