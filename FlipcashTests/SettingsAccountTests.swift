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

    @Test("Confirming a tray runs its action; Cancel does not")
    func tray_confirmRunsAction() {
        var confirmed = 0
        let item = SettingsConfirmationTray.deleteAccount { confirmed += 1 }
        item.actions[1].perform(isChecked: false)
        #expect(confirmed == 0)
        item.actions[0].perform(isChecked: false)
        #expect(confirmed == 1)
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
