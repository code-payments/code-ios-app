//
//  SettingsAccountExit.swift
//  Flipcash
//

import FlipcashCore

/// Runs Log Out or Delete Account at most once, so a second confirm while the first is still
/// settling doesn't log out twice.
@MainActor
final class SettingsAccountExit {

    /// The way the account is left.
    enum Kind: Equatable {
        case logOut
        case deleteAccount
    }

    /// The side effects an exit performs, in order.
    struct Effects {
        /// Dismisses the sheet hosting Settings.
        var dismissSheet: @MainActor () -> Void
        /// Waits for the dismissal to settle; a throw abandons the exit.
        var settle: () async throws -> Void
        /// Clears the server's stored contact set while the session can still authenticate.
        var clearServerContactSet: () async -> Void
        /// Tears the session down.
        var logout: @MainActor () -> Void

        /// The app's effects: dismiss the Settings sheet, wait 250 ms, then clear contacts and log out.
        static func live(
            router: AppRouter,
            contactSyncController: ContactSyncController,
            sessionAuthenticator: SessionAuthenticator
        ) -> Effects {
            Effects(
                dismissSheet: { router.dismissSheet() },
                settle: { try await Task.delay(milliseconds: 250) },
                clearServerContactSet: { await contactSyncController.clearServerContactSetForAccountDeletion() },
                logout: { sessionAuthenticator.logout() }
            )
        }
    }

    /// The exit already started, if any.
    private(set) var started: Kind?

    /// Starts `kind` and returns its task, or returns nil when an exit has already started.
    @discardableResult
    func run(_ kind: Kind, effects: Effects) -> Task<Void, Never>? {
        guard started == nil else { return nil }
        started = kind
        return Task { @MainActor in
            effects.dismissSheet()
            do {
                try await effects.settle()
            } catch {
                return
            }
            switch kind {
            case .logOut:
                break
            case .deleteAccount:
                // No server-side account deletion exists; logout only tears down locally, so the
                // contact set goes first, while the session can still authenticate the call.
                await effects.clearServerContactSet()
            }
            effects.logout()
        }
    }
}
