//
//  NotificationStatusLayout.swift
//  Flipcash
//

import FlipcashUI
import FlipcashCore

/// The text and enabled states the Notifications page (node 15539:1544) derives from a checks page.
///
/// `page` is `nil` until the phone's settings are read. Until then only the Checking card shows:
/// no checks, no fold, no actions and no footer. The read then puts the phone's fixes, Manage, the
/// test, Share Report and the footer in place at once, without waiting for registration.
///
/// `awaitingFirstResult` is true while the page's first run has found neither a result nor a
/// problem. The checks then sit folded under the card, so the rows below don't move when the
/// result lands.
enum NotificationStatusLayout {

    /// The card's second line: when it was checked, then the folded checks count while every check
    /// passes, joined as the frame draws it ("Checked just now · 4 checks passed"). The count
    /// never shows while the first run is still out.
    static func cardDetail(_ page: NotificationStatus.Page?, awaitingFirstResult: Bool = false) -> String? {
        guard let page else { return nil }
        let count = awaitingFirstResult ? nil : page.foldedTitle
        let parts = [page.summary.detail, count].compactMap { $0 }
        return parts.isEmpty ? nil : parts.joined(separator: " · ")
    }

    /// Whether the per-check groups show: never before the settings are read, always while
    /// something needs attention, and only after the card is tapped open while every check passes
    /// or the first run is still out.
    static func showsChecks(_ page: NotificationStatus.Page?, isExpanded: Bool, awaitingFirstResult: Bool = false) -> Bool {
        guard page != nil else { return false }
        return !foldsChecks(page, awaitingFirstResult: awaitingFirstResult) || isExpanded
    }

    /// Whether the card folds the checks, so it shows a chevron and opens or closes them on a tap.
    static func foldsChecks(_ page: NotificationStatus.Page?, awaitingFirstResult: Bool = false) -> Bool {
        guard let page else { return false }
        return page.foldedTitle != nil || awaitingFirstResult
    }

    /// What tapping the card does, read by VoiceOver; `nil` when the card does not fold the checks.
    static func cardHint(_ page: NotificationStatus.Page?, isExpanded: Bool, awaitingFirstResult: Bool = false) -> String? {
        guard foldsChecks(page, awaitingFirstResult: awaitingFirstResult) else { return nil }
        return isExpanded ? "Hides each check" : "Shows each check"
    }

    /// Whether Manage, the test, Share Report and the footer show: from the settings read on.
    static func showsActions(page: NotificationStatus.Page?) -> Bool {
        page != nil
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
    /// who the test goes to. `nil` until the settings are read, when no footer shows.
    static func footer(page: NotificationStatus.Page?) -> String? {
        guard let page else { return nil }
        return page.isTestEnabled
            ? ProfileSettingsCopy.Settings.testNotificationNote
            : "Turn on notifications to send a test."
    }
}
