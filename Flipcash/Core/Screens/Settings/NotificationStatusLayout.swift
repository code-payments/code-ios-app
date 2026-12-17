//
//  NotificationStatusLayout.swift
//  Flipcash
//

import FlipcashUI
import FlipcashCore

/// The text and enabled states the Notifications page (node 15539:1544) derives from a checks page.
enum NotificationStatusLayout {

    /// The card's second line: when it was checked, then the folded checks count while every check
    /// passes, joined as the frame draws it ("Checked just now · 4 checks passed").
    static func cardDetail(_ page: NotificationStatus.Page) -> String? {
        let parts = [page.summary.detail, page.foldedTitle].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Whether the per-check groups show: always while something needs attention, and only after
    /// the card is tapped open while every check passes.
    static func showsChecks(_ page: NotificationStatus.Page, isExpanded: Bool) -> Bool {
        page.foldedTitle == nil || isExpanded
    }

    /// Whether the card folds the checks, so it shows a chevron and opens or closes them on a tap.
    static func foldsChecks(_ page: NotificationStatus.Page) -> Bool {
        page.foldedTitle != nil
    }

    /// What tapping the card does, read by VoiceOver; `nil` when the card does not fold the checks.
    static func cardHint(_ page: NotificationStatus.Page, isExpanded: Bool) -> String? {
        guard foldsChecks(page) else { return nil }
        return isExpanded ? "Hides each check" : "Shows each check"
    }

    /// The test row's title: `Send Again` once a test has gone out.
    static func sendTestTitle(isTestSent: Bool) -> String {
        isTestSent ? "Send Again" : "Send Test Notification"
    }

    /// Whether the test row can be tapped; `page` is `nil` until the phone's settings are read.
    static func canSendTest(page: NotificationStatus.Page?, isSendingTest: Bool) -> Bool {
        page?.isTestEnabled == true && !isSendingTest
    }

    /// The footer under Share Report: why the test is off once the settings say so, and otherwise
    /// who the test goes to.
    static func footer(page: NotificationStatus.Page?) -> String {
        if let page, !page.isTestEnabled {
            "Turn on notifications to send a test."
        } else {
            ProfileSettingsCopy.Settings.testNotificationNote
        }
    }
}
