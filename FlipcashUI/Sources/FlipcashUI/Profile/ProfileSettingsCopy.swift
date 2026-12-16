//
//  ProfileSettingsCopy.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation

/// The new words of the simplified You, Edit Profile and Settings pages, kept in one place so
/// each screen shows the approved copy verbatim. Shipped words that stay are not repeated here.
public enum ProfileSettingsCopy {

    /// The pushed You page (node 15539:1185).
    public enum You {
        public static let photoCardTitle = "Add a Profile Photo"
        public static let photoCardSubtitle = "So people know it\u{2019}s you"
        public static let settingsSection = "Settings"
        public static let editProfile = "Edit Profile"
        public static let shareProfile = "Share Profile"
    }

    /// The five settings pages reached from You, in the order You lists them.
    public enum Page {
        public static let account = "Account"
        public static let privacy = "Privacy"
        public static let notifications = "Notifications"
        public static let help = "Help"
        public static let advanced = "Advanced"
    }

    /// Edit Profile's value rows and footers (node 15534:927).
    public enum EditProfile {
        public static let name = "Name"
        public static let username = "Username"
        public static let minimumToChat = "Minimum to Chat"
        public static let minimumFooter = "What someone has to send you to start a chat. You can send it back."

        /// The footer under Username, naming the public link for `handle`.
        public static func profileLinkFooter(handle: String) -> String {
            "Your profile link is flipcash.com/\(handle)"
        }
    }

    /// Rows and notes on the Account, Privacy, Notifications, Help and Advanced pages.
    public enum Settings {
        public static let blockedPeople = "Blocked People"
        public static let manageInSystemSettings = "Manage in iOS Settings"
        public static let testNotificationNote = "The test goes to every phone signed in to this account."
        public static let contactSupport = "Contact Support"
        public static let termsOfService = "Terms of Service"
        public static let privacyPolicy = "Privacy Policy"
        public static let shareAppLogs = "Share App Logs"
        public static let supportEmail = "support@flipcash.com"
        public static let copy = "Copy"
        public static let showBillInOpenChat = "Show the bill when someone sends you cash in an open chat"
        public static let developerSection = "Developer"
        public static let developerFlags = "Developer Flags"
    }

    /// Confirmation trays that are new on iOS. Delete Account and Log Out keep their shipped words.
    public enum Tray {
        public static let unlinkEmailTitle = "Unlink Email?"
        public static let unlinkEmailBody = "This will unlink the email from your account."
        public static let unlinkEmailAction = "Unlink Email"
        public static let unlinkPhoneTitle = "Unlink Phone?"
        public static let unlinkPhoneBody = "This will unlink the phone from your account."
        public static let unlinkPhoneAction = "Unlink Phone"
        /// Title of the tray that shows the support address when no mail app is set up.
        public static let contactSupportTitle = "Contact Support"
    }
}
