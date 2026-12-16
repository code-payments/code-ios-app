//
//  NotificationStatusLayoutTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
import FlipcashUI
@testable import Flipcash

@MainActor
@Suite("Notifications page layout")
struct NotificationStatusLayoutTests {

    private func page(
        _ snapshot: NotificationStatus.Snapshot,
        registration: NotificationStatus.Registration = .finished(.ok)
    ) -> NotificationStatus.Page {
        NotificationStatus.evaluate(snapshot: snapshot, registration: registration, saved: nil, now: .now)
    }

    @Test("When every check passes, the card reads when it was checked and how many passed")
    func cardDetail_allPass_joinsCheckedAndCount() {
        let page = page(.init(authorization: .authorized))
        #expect(NotificationStatusLayout.cardDetail(page) == "Checked just now · 4 checks passed")
    }

    @Test("When something needs attention, the card reads only when it was checked")
    func cardDetail_problem_showsCheckedOnly() {
        let page = page(.init(authorization: .denied))
        #expect(NotificationStatusLayout.cardDetail(page) == "Checked just now")
    }

    @Test("While the first run is still checking, the card has no second line")
    func cardDetail_checking_isNil() {
        #expect(NotificationStatusLayout.cardDetail(NotificationStatus.checkingPage()) == nil)
    }

    @Test("Passing checks stay folded until the card is opened")
    func showsChecks_allPass_followsExpansion() {
        let page = page(.init(authorization: .authorized))
        #expect(NotificationStatusLayout.showsChecks(page, isExpanded: false) == false)
        #expect(NotificationStatusLayout.showsChecks(page, isExpanded: true) == true)
    }

    @Test("Checks that need attention always show")
    func showsChecks_problem_alwaysShows() {
        let page = page(.init(authorization: .denied))
        #expect(NotificationStatusLayout.showsChecks(page, isExpanded: false) == true)
    }

    @Test("The test row reads Send Again once a test has gone out")
    func sendTestTitle_followsSent() {
        #expect(NotificationStatusLayout.sendTestTitle(isTestSent: false) == "Send Test Notification")
        #expect(NotificationStatusLayout.sendTestTitle(isTestSent: true) == "Send Again")
    }

    @Test("The test can be sent only when notifications are allowed and no test is in flight")
    func canSendTest_states() {
        let allowed = page(.init(authorization: .authorized))
        let denied = page(.init(authorization: .denied))
        #expect(NotificationStatusLayout.canSendTest(page: allowed, isSendingTest: false) == true)
        #expect(NotificationStatusLayout.canSendTest(page: allowed, isSendingTest: true) == false)
        #expect(NotificationStatusLayout.canSendTest(page: denied, isSendingTest: false) == false)
        #expect(NotificationStatusLayout.canSendTest(page: nil, isSendingTest: false) == false)
    }

    @Test("The footer says who the test goes to, or why it is off")
    func footer_states() {
        let note = ProfileSettingsCopy.Settings.testNotificationNote
        #expect(NotificationStatusLayout.footer(page: nil) == note)
        #expect(NotificationStatusLayout.footer(page: page(.init(authorization: .authorized))) == note)
        #expect(NotificationStatusLayout.footer(page: page(.init(authorization: .denied))) == "Turn on notifications to send a test.")
    }
}
