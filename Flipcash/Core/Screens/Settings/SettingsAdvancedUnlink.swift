//
//  SettingsAdvancedUnlink.swift
//  Flipcash
//

import FlipcashCore

private let logger = Logger(label: "flipcash.betaflags")

/// Unlinks the account's email or phone, the developer actions on Advanced and Beta Features.
@MainActor
enum SettingsAdvancedUnlink {

    /// What can be unlinked.
    enum Target {
        case email
        case phone
    }

    /// Unlinks `target` and refreshes the profile, returning the failure to show, or nil on
    /// success or when there's nothing linked.
    static func unlink(_ target: Target, session: Session, container: Container) async -> String? {
        do {
            switch target {
            case .email:
                guard let email = session.profile?.email else {
                    logger.warning("Unlink email invoked but profile has no email")
                    return nil
                }
                try await container.flipClient.unlinkEmail(email: email, owner: session.ownerKeyPair)
            case .phone:
                guard let phone = session.profile?.phone else {
                    logger.warning("Unlink phone invoked but profile has no phone")
                    return nil
                }
                try await container.flipClient.unlinkPhone(phone: phone.e164, owner: session.ownerKeyPair)
            }
            try? await session.updateProfile()
            return nil
        } catch {
            return "\(error)"
        }
    }
}
