//
//  SettingsAccountTests.swift
//  FlipcashTests
//

import Testing
import FlipcashUI
@testable import Flipcash

@MainActor
@Suite("Settings Account page")
struct SettingsAccountTests {

    // MARK: - Gates -

    @Test("Locked, Account shows only Access Key above the exits")
    func navigation_locked_showsAccessKeyOnly() {
        #expect(SettingsAccountRow.navigation(canViewAccountInfo: false, canSwitchAccounts: false) == [.accessKey])
    }

    @Test("Unlocked, Account Info and Switch Accounts follow Access Key")
    func navigation_unlocked_showsGatedRows() {
        #expect(
            SettingsAccountRow.navigation(canViewAccountInfo: true, canSwitchAccounts: true)
                == [.accessKey, .accountInfo, .switchAccounts]
        )
    }

    @Test("Log Out comes before Delete Account, outside the navigation group")
    func exits_order() {
        #expect(SettingsAccountRow.exits == [.logOut, .deleteAccount])
    }

    // MARK: - Trays -

    @Test("Delete Account keeps the shipped title, body and CTA")
    func deleteTray_shippedCopy() {
        let item = SettingsConfirmationTray.deleteAccount {}
        #expect(item.title == "Permanently Delete Account?")
        #expect(item.subtitle == "This will permanently delete your Flipcash account")
        #expect(item.actions.map(\.title) == ["Permanently Delete Account", "Cancel"])
        #expect(item.actions.first?.kind == .destructive)
    }

    @Test("Log Out keeps the shipped wording")
    func logOutTray_shippedCopy() {
        let item = SettingsConfirmationTray.logOut {}
        #expect(item.title == "Are You Sure You Want To Log Out?")
        #expect(item.subtitle == "You can get into this account using your Access Key")
        #expect(item.actions.map(\.title) == ["Log Out", "Cancel"])
    }

    @Test("View Access Key keeps the shipped wording")
    func accessKeyTray_shippedCopy() {
        let item = SettingsConfirmationTray.viewAccessKey {}
        #expect(item.title == "View Your Access Key?")
        #expect(item.subtitle == "Your Access Key will grant access to your Flipcash account. Keep it private and safe")
        #expect(item.actions.map(\.title) == ["View Access Key", "Cancel"])
    }

    /// Every confirmation tray, built with `onConfirm`.
    private static func allTrays(onConfirm: @escaping () -> Void) -> [DialogItem] {
        [
            SettingsConfirmationTray.viewAccessKey(onConfirm: onConfirm),
            SettingsConfirmationTray.logOut(onConfirm: onConfirm),
            SettingsConfirmationTray.deleteAccount(onConfirm: onConfirm),
            SettingsConfirmationTray.unlinkEmail(onConfirm: onConfirm),
            SettingsConfirmationTray.unlinkPhone(onConfirm: onConfirm),
        ]
    }

    @Test("Cancel on every tray dismisses only; the confirm runs its action once")
    func trays_cancelDismissesOnly() {
        var confirmed = 0
        for item in Self.allTrays(onConfirm: { confirmed += 1 }) {
            let before = confirmed
            #expect(item.actions.count == 2)
            #expect(item.actions[0].kind == .destructive)
            #expect(item.actions[1].title == "Cancel")
            #expect(item.actions[1].kind == .subtle)
            item.actions[1].perform(isChecked: false)
            #expect(confirmed == before, "\(item.title ?? "") Cancel ran the confirm")
            item.actions[0].perform(isChecked: false)
            #expect(confirmed == before + 1, "\(item.title ?? "") confirm didn't run once")
        }
        #expect(confirmed == 5)
    }

    @Test("Closing any tray, by swipe or X, runs no action")
    func trays_closeRunsNothing() {
        var confirmed = 0
        for item in Self.allTrays(onConfirm: { confirmed += 1 }) {
            #expect(item.dismissable, "\(item.title ?? "") can't be closed")
            #expect(item.onDismiss == nil, "\(item.title ?? "") runs code on close")
            #expect(item.style == .destructive)
        }
        #expect(confirmed == 0)
    }

    // MARK: - Exit -

    @Test("Delete Account dismisses, clears the server contact set, then logs out")
    func deleteAccount_runsShippedSequence() async {
        let recorder = Recorder()
        let exit = SettingsAccountExit()
        await exit.run(.deleteAccount, effects: recorder.effects)?.value
        #expect(recorder.calls == ["dismiss", "settle", "clearContacts", "logout"])
    }

    @Test("Log Out skips the contact clear")
    func logOut_skipsContactClear() async {
        let recorder = Recorder()
        let exit = SettingsAccountExit()
        await exit.run(.logOut, effects: recorder.effects)?.value
        #expect(recorder.calls == ["dismiss", "settle", "logout"])
    }

    @Test("A second confirm while the first exit runs logs out once")
    func secondConfirm_logsOutOnce() async {
        let recorder = Recorder()
        let exit = SettingsAccountExit()
        let first = exit.run(.logOut, effects: recorder.effects)
        let second = exit.run(.logOut, effects: recorder.effects)
        let third = exit.run(.deleteAccount, effects: recorder.effects)
        await first?.value
        #expect(second == nil)
        #expect(third == nil)
        #expect(recorder.calls.filter { $0 == "logout" }.count == 1)
        #expect(exit.started == .logOut)
    }

    @Test("A failed settle abandons the exit before logout")
    func failedSettle_doesNotLogOut() async {
        let recorder = Recorder(settleFails: true)
        let exit = SettingsAccountExit()
        await exit.run(.deleteAccount, effects: recorder.effects)?.value
        #expect(recorder.calls == ["dismiss"])
    }

    @Test("View Access Key routes only after the tray finishes leaving, and once")
    func accessKeyRoute_waitsForTrayThenRoutesOnce() async {
        var calls: [String] = []
        let route = SettingsTrayRoute()
        let settle: () async throws -> Void = { @MainActor in calls.append("settle") }
        let first = route.run(settle: settle) { calls.append("route") }
        let second = route.run(settle: settle) { calls.append("route") }
        await first?.value
        #expect(second == nil)
        #expect(calls == ["settle", "route"])
    }

    @Test("A failed tray settle drops the route, and the row can confirm again")
    func accessKeyRoute_failedSettleDropsRoute() async {
        var calls: [String] = []
        let route = SettingsTrayRoute()
        await route.run(settle: { throw CancellationError() }) { calls.append("route") }?.value
        #expect(calls.isEmpty)
        await route.run(settle: {}) { calls.append("route") }?.value
        #expect(calls == ["route"])
    }
}

@MainActor
private final class Recorder {
    private(set) var calls: [String] = []
    private let settleFails: Bool

    init(settleFails: Bool = false) {
        self.settleFails = settleFails
    }

    var effects: SettingsAccountExit.Effects {
        SettingsAccountExit.Effects(
            dismissSheet: { self.calls.append("dismiss") },
            settle: { @MainActor in
                if self.settleFails { throw CancellationError() }
                self.calls.append("settle")
            },
            clearServerContactSet: { @MainActor in self.calls.append("clearContacts") },
            logout: { self.calls.append("logout") }
        )
    }
}
