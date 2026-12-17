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

    @Test("When every check passes, the card folds them and says what a tap does")
    func cardFold_allPass_hasChevronAndHint() {
        let page = page(.init(authorization: .authorized))
        #expect(NotificationStatusLayout.foldsChecks(page) == true)
        #expect(NotificationStatusLayout.cardHint(page, isExpanded: false) == "Shows each check")
        #expect(NotificationStatusLayout.cardHint(page, isExpanded: true) == "Hides each check")
    }

    @Test("When something needs attention, or while checking, the card folds nothing and has no hint")
    func cardFold_problemOrChecking_none() {
        let denied = page(.init(authorization: .denied))
        let checking = NotificationStatus.checkingPage()
        #expect(NotificationStatusLayout.foldsChecks(denied) == false)
        #expect(NotificationStatusLayout.cardHint(denied, isExpanded: false) == nil)
        #expect(NotificationStatusLayout.foldsChecks(checking) == false)
        #expect(NotificationStatusLayout.cardHint(checking, isExpanded: true) == nil)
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

    @Test("The footer says who the test goes to, or why it is off, once the settings are read")
    func footer_states() {
        let note = ProfileSettingsCopy.Settings.testNotificationNote
        #expect(NotificationStatusLayout.footer(page: nil) == nil)
        #expect(NotificationStatusLayout.footer(page: page(.init(authorization: .authorized))) == note)
        #expect(NotificationStatusLayout.footer(page: page(.init(authorization: .denied))) == "Turn on notifications to send a test.")
    }

    @Test("While the first run is out, the card folds the checks, opens them on a tap and counts nothing")
    func awaitingFirstResult_foldsWithoutCount() {
        let checking = NotificationStatus.checkingPage()
        #expect(NotificationStatusLayout.foldsChecks(checking, awaitingFirstResult: true) == true)
        #expect(NotificationStatusLayout.showsChecks(checking, isExpanded: false, awaitingFirstResult: true) == false)
        #expect(NotificationStatusLayout.showsChecks(checking, isExpanded: true, awaitingFirstResult: true) == true)
        #expect(NotificationStatusLayout.cardHint(checking, isExpanded: false, awaitingFirstResult: true) == "Shows each check")
        #expect(NotificationStatusLayout.cardDetail(checking, awaitingFirstResult: true) == nil)
    }

    @Test("Before the settings are read, only the Checking card shows: no checks, no fold, no actions, no footer")
    func beforeSettingsRead_cardOnly() {
        for awaiting in [true, false] {
            #expect(NotificationStatusLayout.showsActions(page: nil) == false)
            #expect(NotificationStatusLayout.foldsChecks(nil, awaitingFirstResult: awaiting) == false)
            #expect(NotificationStatusLayout.showsChecks(nil, isExpanded: false, awaitingFirstResult: awaiting) == false)
            #expect(NotificationStatusLayout.showsChecks(nil, isExpanded: true, awaitingFirstResult: awaiting) == false)
            #expect(NotificationStatusLayout.cardHint(nil, isExpanded: false, awaitingFirstResult: awaiting) == nil)
            #expect(NotificationStatusLayout.cardDetail(nil, awaitingFirstResult: awaiting) == nil)
        }
        #expect(NotificationStatusLayout.footer(page: nil) == nil)
        #expect(NotificationStatusLayout.canSendTest(page: nil, isSendingTest: false) == false)
    }

    @Test("Once the settings are read, the actions show whatever the checks say")
    func afterSettingsRead_showsActions() {
        #expect(NotificationStatusLayout.showsActions(page: NotificationStatus.checkingPage()))
        #expect(NotificationStatusLayout.showsActions(page: page(.init(authorization: .authorized), registration: .checking)))
        #expect(NotificationStatusLayout.showsActions(page: page(.init(authorization: .denied), registration: .checking)))
    }

    @Test("A passing page still awaiting its first result shows no count")
    func awaitingFirstResult_passingPage_noCount() {
        let page = page(.init(authorization: .authorized))
        #expect(NotificationStatusLayout.cardDetail(page, awaitingFirstResult: true) == "Checked just now")
    }
}
