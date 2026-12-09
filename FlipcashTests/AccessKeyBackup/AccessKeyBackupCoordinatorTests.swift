//
//  AccessKeyBackupCoordinatorTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// Spec A1–A3 and B2/B5 as the coordinator applies them to a running session; rows 3–3i are the
/// current-balance rule and the payment-in-flight flag.
@Suite("Access Key backup coordinator")
@MainActor
struct AccessKeyBackupCoordinatorTests {

    private final class MemoryStore: AccessKeyBackupStoring {
        var records: [PublicKey: AccessKeyBackupRecord] = [:]
        var writes = 0
        /// When set, every write fails, as a stuck Keychain would.
        var failsWrites = false
        /// When set, every read throws and every write is deferred, as a failed Keychain read does.
        var failsReads = false

        struct ReadFailure: Error {}

        func record(for owner: PublicKey) throws -> AccessKeyBackupRecord? {
            guard !failsReads else { throw ReadFailure() }
            return records[owner]
        }

        func setRecord(_ record: AccessKeyBackupRecord, for owner: PublicKey) -> Bool {
            guard !failsWrites, !failsReads else { return false }
            guard records[owner] != .backedUp else { return true }
            writes += 1
            records[owner] = record
            return true
        }
    }

    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private nonisolated static let clockStart = Date(timeIntervalSince1970: 1_800_000_000)
    private static let owner = PublicKey.mock

    private static func usdf(_ quarks: UInt64) -> AccessKeyFunding.Holding {
        .init(mint: .usdf, quarks: quarks)
    }

    /// Makes a coordinator; `funded` runs the first server balance load with one dollar of USDF.
    private func makeCoordinator(
        stored: AccessKeyBackupRecord?,
        startedInGroupMoney: Bool = true,
        store: MemoryStore = MemoryStore(),
        clock: Clock = Clock(),
        funded: Bool = false,
        loaded: Bool = false
    ) -> (AccessKeyBackupCoordinator, MemoryStore) {
        if let stored {
            store.records[Self.owner] = stored
        }
        let coordinator = AccessKeyBackupCoordinator(
            owner: Self.owner,
            store: store,
            startedInGroupMoney: startedInGroupMoney,
            now: { clock.now }
        )
        if funded {
            coordinator.serverBalanceDidLoad(holdings: [Self.usdf(1_000_000)], startedAt: clock.now)
        } else if loaded {
            coordinator.serverBalanceDidLoad(holdings: [], startedAt: clock.now)
        }
        return (coordinator, store)
    }

    /// Sets the surface the session is on; with no flags it is a chat or tab off the Groups root.
    private func surface(_ coordinator: AccessKeyBackupCoordinator, root: Bool = false, sheet: Bool = false, dialog: Bool = false) {
        coordinator.updateSurface(isGroupsRootIdle: root, hasOpenPresentation: sheet, hasOpenDialog: dialog)
    }

    private func atGroupsRoot(_ coordinator: AccessKeyBackupCoordinator) {
        surface(coordinator, root: true)
    }

    /// Something that keeps the prompt from presenting until it ends.
    enum Hold: CaseIterable, Sendable {
        case localCover, settling, routerSheet, dialog

        /// The holds that take back a prompt latched before its cover appeared.
        static let retractable: [Hold] = [.localCover, .settling, .routerSheet]

        @MainActor func begin(_ coordinator: AccessKeyBackupCoordinator, in test: AccessKeyBackupCoordinatorTests) {
            switch self {
            case .localCover: coordinator.beginLocalPresentation()
            case .settling: coordinator.beginSettling()
            case .routerSheet: test.surface(coordinator, root: true, sheet: true)
            case .dialog: test.surface(coordinator, root: true, dialog: true)
            }
        }

        @MainActor func end(_ coordinator: AccessKeyBackupCoordinator, in test: AccessKeyBackupCoordinatorTests) {
            switch self {
            case .localCover: coordinator.endLocalPresentation()
            case .settling: coordinator.endSettling()
            case .routerSheet, .dialog: test.atGroupsRoot(coordinator)
            }
        }
    }

    enum Token: Sendable { case usdf, usdc, other }

    private func holding(_ token: Token, _ quarks: UInt64) -> AccessKeyFunding.Holding {
        switch token {
        case .usdf: .init(mint: .usdf, quarks: quarks)
        case .usdc: .init(mint: .usdc, quarks: quarks)
        case .other: .init(mint: .mock, quarks: quarks)
        }
    }

    /// A coordinator whose record can't be read yet; `required` is what the Keychain holds.
    private func unreadable(startedInGroupMoney: Bool) -> (AccessKeyBackupCoordinator, MemoryStore) {
        let store = MemoryStore()
        store.records[Self.owner] = .required
        store.failsReads = true
        return makeCoordinator(stored: nil, startedInGroupMoney: startedInGroupMoney, store: store)
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    // MARK: - A1 and unreadable records -

    @Test("A1 rows 17a, 17: the upgrade migration writes required only for an account that started in Group Money",
          arguments: [true, false])
    func migration(startedInGroupMoney: Bool) {
        let (coordinator, store) = makeCoordinator(stored: nil, startedInGroupMoney: startedInGroupMoney)
        let expected: AccessKeyBackupRecord? = startedInGroupMoney ? .required : nil

        #expect(coordinator.record == expected)
        #expect(store.records[Self.owner] == expected)
        #expect((store.writes > 0) == startedInGroupMoney)
    }

    @Test("An unread record owes nothing and runs no migration until a later read succeeds", arguments: [true, false])
    func unreadRecord_eligibleAfterRead(startedInGroupMoney: Bool) {
        let (coordinator, store) = unreadable(startedInGroupMoney: startedInGroupMoney)
        atGroupsRoot(coordinator)
        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(1_000_000)], startedAt: Self.clockStart)
        #expect(!coordinator.isEligible)
        #expect(!coordinator.isPresenting)
        #expect(store.writes == 0)

        store.failsReads = false
        coordinator.appDidBecomeActive()

        #expect(coordinator.record == .required)
        #expect(coordinator.isPresenting)
        #expect(store.records[Self.owner] == .required)
    }

    @Test("A backup made while the record can't be read stands once the read succeeds")
    func unreadRecord_backupKept() {
        let (coordinator, store) = unreadable(startedInGroupMoney: false)

        coordinator.recordBackup(method: .settings)
        store.failsReads = false
        coordinator.appDidBecomeActive()

        #expect(!coordinator.isEligible)
        #expect(coordinator.record == .backedUp)
        #expect(store.records[Self.owner] == .backedUp)
    }

    @Test("A backup the store fails to write counts at once and is written on the next foreground")
    func recordBackup_failedWrite_retriedOnForeground() {
        let (coordinator, store) = makeCoordinator(stored: .required, funded: true)
        store.failsWrites = true

        coordinator.recordBackup(method: .photos)
        #expect(coordinator.record == .backedUp)
        #expect(!coordinator.isEligible)

        store.failsWrites = false
        coordinator.appDidBecomeActive()

        #expect(store.records[Self.owner] == .backedUp)
    }

    // MARK: - A2: funded by the current balance -

    @Test("A2 rows 1, 3d, 3e: a balance prompts from one cent of USDF or any amount of another token, however large",
          arguments: [
              (Token.usdf, UInt64(9_999), false), (.usdf, 10_000, true), (.usdf, 1_000_000, true), (.usdc, 1, true),
              (.usdf, UInt64(Int64.max) + 1, true), (.usdf, .max, true), (.other, .max, true),
          ])
    func balance_threshold(token: Token, quarks: UInt64, prompts: Bool) {
        let (coordinator, _) = makeCoordinator(stored: .required, loaded: true)
        atGroupsRoot(coordinator)

        coordinator.balanceDidChange(holdings: [holding(token, quarks)])
        coordinator.serverBalanceDidLoad(holdings: [holding(token, quarks)], startedAt: Self.clockStart)
        coordinator.appDidBecomeActive()

        #expect(coordinator.isPresenting == prompts)
    }

    @Test("A2: a balance read before the first server load never presents, on the root or on a foreground",
          arguments: [false, true])
    func balanceBeforeFirstLoad_waits(viaForeground: Bool) {
        let (coordinator, _) = makeCoordinator(stored: .required)
        surface(coordinator, root: !viaForeground)
        if viaForeground { coordinator.appDidBecomeActive() }

        coordinator.balanceDidChange(holdings: [Self.usdf(1_000_000)])
        #expect(!coordinator.isPresenting)

        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(1_000_000)], startedAt: Self.clockStart)
        #expect(coordinator.isPresenting)
    }

    @Test("Row 3c: money received in a chat and spent before leaving it never prompts; later money does")
    func receiveInChat_spentBeforeLeaving_noPrompt() {
        let (coordinator, _) = makeCoordinator(stored: .required, loaded: true)
        surface(coordinator)

        coordinator.balanceDidChange(holdings: [Self.usdf(5_000_000)])
        coordinator.balanceDidChange(holdings: [])
        atGroupsRoot(coordinator)
        #expect(!coordinator.isPresenting)

        coordinator.balanceDidChange(holdings: [Self.usdf(2_000_000)])
        #expect(coordinator.isPresenting)
    }

    @Test("A2 rows 1, 3b: money arriving while a flow, dialog, tray or settling payment holds the prompt waits for it to end",
          arguments: Hold.allCases)
    func receiveWhileHeld_presentsAfter(hold: Hold) {
        let (coordinator, _) = makeCoordinator(stored: .required, loaded: true)
        atGroupsRoot(coordinator)
        hold.begin(coordinator, in: self)

        coordinator.balanceDidChange(holdings: [Self.usdf(1_000_000)])
        #expect(!coordinator.isPresenting)

        hold.end(coordinator, in: self)
        #expect(coordinator.isPresenting)
    }

    @Test("A2 row 2: money arriving in a chat presents on the next foreground")
    func receiveInChat_presentsOnForeground() {
        let (coordinator, _) = makeCoordinator(stored: .required, loaded: true)
        surface(coordinator)
        coordinator.balanceDidChange(holdings: [Self.usdf(1_000_000)])
        #expect(!coordinator.isPresenting)

        coordinator.appDidBecomeActive()
        #expect(coordinator.isPresenting)
    }

    @Test("A2 row 4: an account funded at upgrade presents at the next safe screen")
    func fundedAtUpgrade_presentsAtSafeScreen() {
        let (coordinator, _) = makeCoordinator(stored: nil)
        surface(coordinator, sheet: true)
        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(1_000_000)], startedAt: Self.clockStart)
        #expect(!coordinator.isPresenting)

        atGroupsRoot(coordinator)
        #expect(coordinator.isPresenting)
    }

    @Test("A2: a tray open on the Groups root holds the prompt, on the root and on foreground, until every tray closes")
    func localPresentation_holdsPrompt() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        coordinator.beginLocalPresentation()
        atGroupsRoot(coordinator)
        coordinator.appDidBecomeActive()
        #expect(!coordinator.isPresenting)

        coordinator.beginLocalPresentation()
        coordinator.endLocalPresentation()
        #expect(!coordinator.isPresenting)

        coordinator.endLocalPresentation()
        #expect(coordinator.isPresenting)
    }

    @Test("A2: closing a tray leaves the prompt held while a router sheet is still open")
    func localPresentation_endKeepsRouterSheet() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        surface(coordinator, root: true, sheet: true)
        coordinator.beginLocalPresentation()
        coordinator.endLocalPresentation()
        #expect(!coordinator.isPresenting)

        atGroupsRoot(coordinator)
        #expect(coordinator.isPresenting)
    }

    @Test("A2: a foreground with a sheet open stays pending, and closing the sheet presents it off the Groups root")
    func foreground_sheetOpen_presentsWhenSheetCloses() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        surface(coordinator, sheet: true)
        coordinator.appDidBecomeActive()
        #expect(!coordinator.isPresenting)

        surface(coordinator)
        #expect(coordinator.isPresenting)
    }

    @Test("A2: a foreground with only a dialog open presents")
    func foreground_dialogOpen_presents() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        surface(coordinator, dialog: true)
        coordinator.appDidBecomeActive()
        #expect(coordinator.isPresenting)
    }

    @Test("A2 rows 15, 17, 18: an account backed up, or made through the old onboarding, is never prompted",
          arguments: [false, true])
    func neverPrompts(oldOnboarding: Bool) {
        let (coordinator, _) = makeCoordinator(
            stored: oldOnboarding ? nil : .backedUp, startedInGroupMoney: !oldOnboarding, funded: true
        )
        atGroupsRoot(coordinator)
        coordinator.appDidBecomeActive()
        coordinator.balanceDidChange(holdings: [Self.usdf(1_000_000)])

        #expect(!coordinator.isPresenting)
        #expect(coordinator.allowsPushAsk)
    }

    // MARK: - Direct request payments (rows 3-3i) -

    @Test("Row 3: a payment's leftover prompts only at one cent or more, once the refresh after the result arrives",
          arguments: [UInt64(4_000), 10_000])
    func payment_leftover(leftover: UInt64) {
        let clock = Clock()
        let (coordinator, _) = makeCoordinator(stored: .required, clock: clock, loaded: true)
        var refreshes = 0
        coordinator.requestBalanceRefresh = { refreshes += 1 }
        atGroupsRoot(coordinator)

        coordinator.paymentDidStart()
        coordinator.balanceDidChange(holdings: [Self.usdf(5_000_000)])
        #expect(!coordinator.isPresenting)

        clock.now = clock.now.addingTimeInterval(5)
        coordinator.paymentDidEnd()
        coordinator.balanceDidChange(holdings: [Self.usdf(leftover)])
        #expect(refreshes == 1)
        #expect(!coordinator.isPresenting)

        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(leftover)], startedAt: clock.now)
        #expect(coordinator.isPresenting == (leftover >= 10_000))
    }

    @Test("Row 3: a balance load that began before the result doesn't answer it")
    func payment_staleRefresh_doesNotClearOwed() {
        let clock = Clock()
        let (coordinator, _) = makeCoordinator(stored: .required, clock: clock, loaded: true)
        atGroupsRoot(coordinator)

        coordinator.paymentDidStart()
        let startedBefore = clock.now
        clock.now = clock.now.addingTimeInterval(5)
        coordinator.paymentDidEnd()

        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(5_000_000)], startedAt: startedBefore)
        #expect(!coordinator.isPresenting)

        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(5_000_000)], startedAt: clock.now)
        #expect(coordinator.isPresenting)
    }

    @Test("Row 3a: a failed payment leaves the top-up in the wallet; the prompt waits for the request to close")
    func payment_failed_promptsAfterRequestCloses() {
        let clock = Clock()
        let (coordinator, _) = makeCoordinator(stored: .required, clock: clock, loaded: true)
        surface(coordinator, sheet: true)

        coordinator.paymentDidStart()
        coordinator.balanceDidChange(holdings: [Self.usdf(5_000_000)])
        clock.now = clock.now.addingTimeInterval(5)
        coordinator.paymentDidEnd()
        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(5_000_000)], startedAt: clock.now)
        #expect(!coordinator.isPresenting)

        atGroupsRoot(coordinator)
        #expect(coordinator.isPresenting)
    }

    @Test("Row 3f: a pending top-up record counts as in flight until it clears; with none the balance is read at once",
          arguments: [true, false])
    func pendingTopUpRecord_blocksPrompt(pending: Bool) {
        let (coordinator, _) = makeCoordinator(stored: .required)
        var pending = pending
        coordinator.hasPendingTopUpRecord = { pending }
        atGroupsRoot(coordinator)

        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(5_000_000)], startedAt: Self.clockStart)
        #expect(coordinator.isPresenting == !pending)

        pending = false
        coordinator.balanceDidChange(holdings: [Self.usdf(5_000_000)])
        #expect(coordinator.isPresenting)
    }

    @Test("Row 3g: no prompt while the payment is in flight, across a background and foreground")
    func payment_inFlight_acrossForeground() {
        let clock = Clock()
        let (coordinator, _) = makeCoordinator(stored: .required, clock: clock, loaded: true)
        atGroupsRoot(coordinator)

        coordinator.paymentDidStart()
        coordinator.balanceDidChange(holdings: [Self.usdf(5_000_000)])
        coordinator.appDidBecomeActive()
        #expect(coordinator.isPaymentInFlight)
        #expect(!coordinator.isPresenting)

        clock.now = clock.now.addingTimeInterval(5)
        coordinator.paymentDidEnd()
        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(2_000)], startedAt: clock.now)
        #expect(!coordinator.isPresenting)
    }

    @Test("Row 3h: reaching the Groups root while the payment is in flight doesn't prompt until the flag clears and the refresh arrives")
    func payment_inFlight_atGroupsRoot() {
        let clock = Clock()
        let (coordinator, _) = makeCoordinator(stored: .required, clock: clock, loaded: true)
        surface(coordinator, sheet: true)

        coordinator.paymentDidStart()
        coordinator.balanceDidChange(holdings: [Self.usdf(5_000_000)])
        atGroupsRoot(coordinator)
        #expect(!coordinator.isPresenting)

        clock.now = clock.now.addingTimeInterval(5)
        coordinator.paymentDidEnd()
        #expect(!coordinator.isPresenting)

        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(1_000)], startedAt: clock.now)
        #expect(!coordinator.isPresenting)
    }

    @Test("Row 3i: cancelling the wallet sheet clears the flag, moves nothing and doesn't prompt")
    func payment_cancelled_noPrompt() {
        let clock = Clock()
        let (coordinator, _) = makeCoordinator(stored: .required, clock: clock, loaded: true)
        var refreshes = 0
        coordinator.requestBalanceRefresh = { refreshes += 1 }
        atGroupsRoot(coordinator)

        coordinator.paymentDidStart()
        #expect(coordinator.isPaymentInFlight)
        clock.now = clock.now.addingTimeInterval(2)
        coordinator.paymentDidEnd()
        #expect(!coordinator.isPaymentInFlight)
        #expect(refreshes == 1)

        coordinator.serverBalanceDidLoad(holdings: [], startedAt: clock.now)
        #expect(!coordinator.isPresenting)
    }

    @Test("Two payments in flight: the first end keeps the prompt waiting and the last ends it")
    func paymentEnd_overlappingPayments_waitsForTheLast() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        coordinator.paymentDidStart()
        coordinator.paymentDidStart()

        coordinator.paymentDidEnd()
        #expect(coordinator.isPaymentInFlight)

        coordinator.paymentDidEnd()
        #expect(!coordinator.isPaymentInFlight)
    }

    @Test("An end with no payment in flight asks for no refresh")
    func paymentEnd_withoutStart_isIgnored() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        var refreshes = 0
        coordinator.requestBalanceRefresh = { refreshes += 1 }

        coordinator.paymentDidEnd()

        #expect(refreshes == 0)
    }

    // MARK: - Debug flag -

    @Test("The Treat Access Key Backup as Funded flag counts an empty wallet as funded")
    func treatAsFundedFlag_presentsWithoutBalance() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        coordinator.observeFundingOverride { true }
        atGroupsRoot(coordinator)

        coordinator.serverBalanceDidLoad(holdings: [], startedAt: Self.clockStart)

        #expect(coordinator.isPresenting)
    }

    @Test("Turning the debug funding flag on re-checks funding at once")
    func debugFlagTurnedOn_presentsAtOnce() async {
        var storedOptions = Defaults<Set<String>>(.betaFlags)
        var appliedDefaults = Defaults<Set<String>>(.appliedBetaFlagDefaults)
        let savedOptions = storedOptions.wrappedValue
        let savedDefaults = appliedDefaults.wrappedValue
        let flags = BetaFlags()
        flags.set(.treatAccessKeyBackupAsFunded, enabled: false)
        let (coordinator, _) = makeCoordinator(stored: .required)
        coordinator.observeFundingOverride { flags.hasEnabled(.treatAccessKeyBackupAsFunded) }
        atGroupsRoot(coordinator)
        coordinator.serverBalanceDidLoad(holdings: [], startedAt: Self.clockStart)
        #expect(!coordinator.isPresenting)

        flags.set(.treatAccessKeyBackupAsFunded, enabled: true)
        // The stored copy goes back before any suspension; the in-memory flag keeps the change.
        storedOptions.wrappedValue = savedOptions
        appliedDefaults.wrappedValue = savedDefaults
        await settle()

        #expect(coordinator.isPresenting)
    }

    // MARK: - A3, A6 -

    @Test("A3: the prompt stays up when the balance drops below the minimum while it shows")
    func presenting_balanceDrops_staysUp() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        atGroupsRoot(coordinator)
        coordinator.promptDidAppear()

        coordinator.balanceDidChange(holdings: [])

        #expect(coordinator.isPresenting)
    }

    @Test("A3 row 6: a prompt killed mid-way presents again at the next launch")
    func relaunch_presentsAgain() {
        let store = MemoryStore()
        let (first, _) = makeCoordinator(stored: .required, store: store, funded: true)
        atGroupsRoot(first)
        #expect(first.isPresenting)

        let (relaunched, _) = makeCoordinator(stored: nil, store: store)
        relaunched.appDidBecomeActive()
        surface(relaunched)
        #expect(!relaunched.isPresenting)
        relaunched.serverBalanceDidLoad(holdings: [Self.usdf(1_000_000)], startedAt: Self.clockStart)
        #expect(relaunched.isPresenting)
    }

    @Test("A3, A6: finishing needs the backup recorded, stores it at once, and returns to the Groups root once under the prompt")
    func finish_requiresBackupAndReturnsOnce() {
        let (coordinator, store) = makeCoordinator(stored: .required, funded: true)
        var coveredAtReturn: [Bool] = []
        coordinator.onPromptFinished = { coveredAtReturn.append(coordinator.isPresenting) }
        atGroupsRoot(coordinator)

        coordinator.promptDidFinish()
        #expect(coordinator.isPresenting)
        #expect(coveredAtReturn.isEmpty)

        coordinator.recordBackup(method: .photos)
        #expect(store.records[Self.owner] == .backedUp)
        #expect(coordinator.isPresenting)

        coordinator.promptDidFinish()
        coordinator.promptDidFinish()
        #expect(!coordinator.isPresenting)
        #expect(coveredAtReturn == [true])
    }

    // MARK: - B5, B2 -

    @Test("B5 row 28: push asks and the notifications card wait while the prompt is owed; push asks wait on until the next foreground")
    func pushAndCard_followPromptLifecycle() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        #expect(!coordinator.allowsPushAsk)
        #expect(!coordinator.allowsNotificationsCard)

        atGroupsRoot(coordinator)
        #expect(coordinator.isPresenting)
        #expect(!coordinator.allowsPushAsk)
        #expect(!coordinator.allowsNotificationsCard)

        coordinator.recordBackup(method: .photos)
        coordinator.promptDidFinish()
        #expect(!coordinator.allowsPushAsk)
        #expect(coordinator.allowsNotificationsCard)

        coordinator.appDidBecomeActive()
        #expect(coordinator.allowsPushAsk)
        #expect(!coordinator.isPresenting)
    }

    @Test("B2 row 21: Add Money's ask waits while a backup is owed; other asks, and accounts owing nothing, ask")
    func addMoneyAsk_followsOwed() {
        let (owed, _) = makeCoordinator(stored: .required)
        #expect(owed.allowsPushAsk)
        #expect(!owed.allowsAddMoneyPushAsk)
        #expect(!owed.allowsPushAsk(after: .addMoney))
        #expect(owed.allowsPushAsk(after: .transaction))

        let (oldOnboarding, _) = makeCoordinator(stored: nil, startedInGroupMoney: false)
        #expect(oldOnboarding.allowsAddMoneyPushAsk)

        let (backedUp, _) = makeCoordinator(stored: .backedUp)
        #expect(backedUp.allowsPushAsk)
    }

    // MARK: - A prompt latched before its cover could present -

    @Test("A3: a cover, settling payment or router sheet that opens before the prompt is on screen takes the latch back",
          arguments: Hold.retractable)
    func holdBeforePromptAppears_retractsLatch(hold: Hold) {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        atGroupsRoot(coordinator)
        #expect(coordinator.isPresenting)

        hold.begin(coordinator, in: self)
        #expect(!coordinator.isPresenting)

        hold.end(coordinator, in: self)
        #expect(coordinator.isPresenting)
    }

    @Test("A3: once the prompt is on screen, a local cover or a settling payment does not take it down")
    func promptOnScreen_staysUntilFinished() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        atGroupsRoot(coordinator)
        coordinator.promptDidAppear()

        coordinator.beginLocalPresentation()
        coordinator.beginSettling()
        surface(coordinator, sheet: true, dialog: true)

        #expect(coordinator.isPresenting)
    }

    @Test("A3: a prompt appearance that lands after the withdrawal does not pin the next latch")
    func lateAppearance_doesNotPinNextLatch() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        atGroupsRoot(coordinator)
        coordinator.beginLocalPresentation()
        #expect(!coordinator.isPresenting)

        coordinator.promptDidAppear()
        coordinator.endLocalPresentation()
        #expect(coordinator.isPresenting)

        coordinator.beginLocalPresentation()
        #expect(!coordinator.isPresenting)
    }

    @Test("A3: a retracted prompt that is later shown and finished clears as usual")
    func retractedPrompt_finishesNormally() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        atGroupsRoot(coordinator)
        coordinator.beginLocalPresentation()
        coordinator.endLocalPresentation()
        coordinator.promptDidAppear()
        coordinator.recordBackup(method: .screenshot)
        coordinator.promptDidFinish()

        #expect(!coordinator.isPresenting)
        coordinator.beginLocalPresentation()
        coordinator.endLocalPresentation()
        #expect(!coordinator.isPresenting)
    }

    // MARK: - Foreground arm -

    @Test("Row 6: only coming back from the background arms the prompt off the Groups root; a Control Center pull does not",
          arguments: [false, true])
    func foregroundArm_afterColdLaunch(fromBackground: Bool) {
        let (coordinator, _) = makeCoordinator(stored: .required)
        surface(coordinator)
        coordinator.serverBalanceDidLoad(holdings: [], startedAt: Self.clockStart)
        coordinator.appDidBecomeActive()
        coordinator.balanceDidChange(holdings: [Self.usdf(1_000_000)])
        #expect(!coordinator.isPresenting)

        if fromBackground { coordinator.appDidEnterBackground() }
        coordinator.appDidBecomeActive()
        #expect(coordinator.isPresenting == fromBackground)
    }

    @Test("Row 6: the cold launch's first active arms the prompt off the Groups root")
    func foregroundArm_coldLaunch_arms() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        surface(coordinator)
        #expect(!coordinator.isPresenting)

        coordinator.appDidBecomeActive()
        #expect(coordinator.isPresenting)
    }
}
