//
//  SettingsConfirmationTray.swift
//  Flipcash
//

import FlipcashUI

/// The confirmation trays the settings pages raise before a sensitive or account-ending action,
/// each shown through `.dialog(item:)` with the shipped wording and an X (Close) beside Cancel.
enum SettingsConfirmationTray {

    /// Asks before showing the Access Key; `onConfirm` runs on View Access Key.
    static func viewAccessKey(onConfirm: @escaping () -> Void) -> DialogItem {
        .alert(
            title: "View Your Access Key?",
            subtitle: "Your Access Key will grant access to your Flipcash account. Keep it private and safe"
        ) {
            DialogAction.destructive("View Access Key", action: onConfirm)
            DialogAction.cancel()
        }
        .closeButton()
    }

    /// Asks before logging out; `onConfirm` runs on Log Out.
    static func logOut(onConfirm: @escaping () -> Void) -> DialogItem {
        .alert(
            title: "Are You Sure You Want To Log Out?",
            subtitle: "You can get into this account using your Access Key"
        ) {
            DialogAction.destructive("Log Out", action: onConfirm)
            DialogAction.cancel()
        }
        .closeButton()
    }

    /// Asks before deleting the account; `onConfirm` runs on Permanently Delete Account.
    static func deleteAccount(onConfirm: @escaping () -> Void) -> DialogItem {
        .alert(
            title: "Permanently Delete Account?",
            subtitle: "This will permanently delete your Flipcash account"
        ) {
            DialogAction.destructive("Permanently Delete Account", action: onConfirm)
            DialogAction.cancel()
        }
        .closeButton()
    }

    /// Asks before unlinking the account's email; `onConfirm` runs on Unlink Email.
    static func unlinkEmail(onConfirm: @escaping () -> Void) -> DialogItem {
        .alert(
            title: ProfileSettingsCopy.Tray.unlinkEmailTitle,
            subtitle: ProfileSettingsCopy.Tray.unlinkEmailBody
        ) {
            DialogAction.destructive(ProfileSettingsCopy.Tray.unlinkEmailAction, action: onConfirm)
            DialogAction.cancel()
        }
        .closeButton()
    }

    /// Asks before unlinking the account's phone; `onConfirm` runs on Unlink Phone.
    static func unlinkPhone(onConfirm: @escaping () -> Void) -> DialogItem {
        .alert(
            title: ProfileSettingsCopy.Tray.unlinkPhoneTitle,
            subtitle: ProfileSettingsCopy.Tray.unlinkPhoneBody
        ) {
            DialogAction.destructive(ProfileSettingsCopy.Tray.unlinkPhoneAction, action: onConfirm)
            DialogAction.cancel()
        }
        .closeButton()
    }
}
