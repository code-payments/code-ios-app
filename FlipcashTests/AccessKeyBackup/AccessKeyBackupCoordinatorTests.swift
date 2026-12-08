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

    private static func community(_ quarks: UInt64) -> AccessKeyFunding.Holding {
        .init(mint: .usdc, quarks: quarks)
    }

    /// Makes a coordinator; `funded` runs the first server balance load with one dollar of USDF.
    private func makeCoordinator(
        stored: AccessKeyBackupRecord?,
        startedInGroupMoney: Bool = true,
        store: MemoryStore = MemoryStore(),
        clock: Clock = Clock(),
        funded: Bool = false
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
        }
        return (coordinator, store)
    }

    private func atGroupsRoot(_ coordinator: AccessKeyBackupCoordinator) {
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
    }

    private func settle() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test("A balance above Int64.max still counts as funded")
    func hugeBalance_countsAsFunded() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        atGroupsRoot(coordinator)
        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(UInt64(Int64.max) + 1)], startedAt: Self.clockStart)

        #expect(coordinator.isPresenting)
        #expect(AccessKeyFunding.funded([Self.usdf(UInt64.max)]))
        #expect(AccessKeyFunding.funded([.init(mint: .mock, quarks: UInt64.max)]))
    }

    // MARK: - A1 -

    @Test("A1 row 17a: the upgrade migration writes required for an account that started in Group Money")
    func migration_writesRequired() {
        let (coordinator, store) = makeCoordinator(stored: nil)
        #expect(coordinator.record == .required)
        #expect(store.records[Self.owner] == .required)
    }

    @Test("A1 row 17: the upgrade migration writes nothing for an account made before Group Money")
    func migration_preGroupMoney_writesNothing() {
        let (coordinator, store) = makeCoordinator(stored: nil, startedInGroupMoney: false)
        #expect(coordinator.record == nil)
        #expect(store.writes == 0)
    }

    // MARK: - Unreadable and unsaved records -

    @Test("An unread record owes nothing until a later read succeeds")
    func unreadRecord_eligibleAfterRead() {
        let store = MemoryStore()
        store.records[Self.owner] = .required
        store.failsReads = true
        let (coordinator, _) = makeCoordinator(stored: nil, startedInGroupMoney: false, store: store)
        atGroupsRoot(coordinator)
        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(1_000_000)], startedAt: Self.clockStart)
        #expect(!coordinator.isEligible)
        #expect(!coordinator.isPresenting)

        store.failsReads = false
        coordinator.appDidBecomeActive()

        #expect(coordinator.isEligible)
        #expect(coordinator.isPresenting)
    }

    @Test("An unread record runs no migration until it reads")
    func unreadRecord_noMigrationUntilRead() {
        let store = MemoryStore()
        store.records[Self.owner] = .required
        store.failsReads = true
        let (coordinator, _) = makeCoordinator(stored: nil, startedInGroupMoney: true, store: store)
        #expect(store.writes == 0)

        store.failsReads = false
        coordinator.appDidBecomeActive()

        #expect(coordinator.record == .required)
        #expect(store.records[Self.owner] == .required)
    }

    @Test("A backup made while the record can't be read stands once the read succeeds")
    func unreadRecord_backupKept() {
        let store = MemoryStore()
        store.records[Self.owner] = .required
        store.failsReads = true
        let (coordinator, _) = makeCoordinator(stored: nil, startedInGroupMoney: false, store: store)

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

    @Test("A2 row 1: money arriving on the Groups root presents the prompt")
    func receiveOnGroupsRoot_presents() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        coordinator.serverBalanceDidLoad(holdings: [], startedAt: Self.clockStart)
        atGroupsRoot(coordinator)
        #expect(!coordinator.isPresenting)

        coordinator.balanceDidChange(holdings: [Self.usdf(1_000_000)])

        #expect(coordinator.isPresenting)
    }

    @Test("A2: a balance read before the first server load never presents")
    func cachedBalance_beforeFirstLoad_doesNotPresent() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        atGroupsRoot(coordinator)

        coordinator.balanceDidChange(holdings: [Self.usdf(1_000_000)])
        #expect(!coordinator.isPresenting)

        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(1_000_000)], startedAt: Self.clockStart)
        #expect(coordinator.isPresenting)
    }

    @Test("A2: a foreground waits for the first server load, then presents")
    func foreground_waitsForFirstLoad() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: false, hasOpenDialog: false)
        coordinator.appDidBecomeActive()
        coordinator.balanceDidChange(holdings: [Self.usdf(1_000_000)])
        #expect(!coordinator.isPresenting)

        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(1_000_000)], startedAt: Self.clockStart)
        #expect(coordinator.isPresenting)
    }

    @Test("Row 3d: USDF under one cent never prompts, at the safe screen or on later balance updates")
    func subCentUsdf_neverPrompts() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        atGroupsRoot(coordinator)
        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(9_999)], startedAt: Self.clockStart)
        coordinator.balanceDidChange(holdings: [Self.usdf(9_999)])
        coordinator.appDidBecomeActive()
        #expect(!coordinator.isPresenting)
    }

    @Test("Row 3e: USDF reaching one cent prompts at the next safe screen")
    func oneCentUsdf_prompts() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(9_999)], startedAt: Self.clockStart)
        atGroupsRoot(coordinator)
        #expect(!coordinator.isPresenting)

        coordinator.balanceDidChange(holdings: [Self.usdf(10_000)])
        #expect(coordinator.isPresenting)
    }

    @Test("Row 3e: any amount of another token prompts")
    func otherToken_oneQuark_prompts() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        coordinator.serverBalanceDidLoad(holdings: [], startedAt: Self.clockStart)
        atGroupsRoot(coordinator)

        coordinator.balanceDidChange(holdings: [Self.community(1)])
        #expect(coordinator.isPresenting)
    }

    @Test("Row 3c: money received in a chat and spent before leaving it never prompts; later money does")
    func receiveInChat_spentBeforeLeaving_noPrompt() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        coordinator.serverBalanceDidLoad(holdings: [], startedAt: Self.clockStart)
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.balanceDidChange(holdings: [Self.usdf(5_000_000)])
        coordinator.balanceDidChange(holdings: [])
        atGroupsRoot(coordinator)
        #expect(!coordinator.isPresenting)

        coordinator.balanceDidChange(holdings: [Self.usdf(2_000_000)])
        #expect(coordinator.isPresenting)
    }

    @Test("Row 3b: money received while a request or payment flow is open waits for the safe screen")
    func receiveInOpenFlow_waits() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        coordinator.serverBalanceDidLoad(holdings: [], startedAt: Self.clockStart)
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: true, hasOpenDialog: false)

        coordinator.balanceDidChange(holdings: [Self.usdf(1_000_000)])
        #expect(!coordinator.isPresenting)

        atGroupsRoot(coordinator)
        #expect(coordinator.isPresenting)
    }

    @Test("A2 row 1: money arriving during a settling payment presents after it ends")
    func receiveWhileSettling_presentsAfter() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        coordinator.serverBalanceDidLoad(holdings: [], startedAt: Self.clockStart)
        atGroupsRoot(coordinator)
        coordinator.beginSettling()

        coordinator.balanceDidChange(holdings: [Self.usdf(1_000_000)])
        #expect(!coordinator.isPresenting)

        coordinator.endSettling()
        #expect(coordinator.isPresenting)
    }

    @Test("A2 row 2: money arriving in a chat presents on the next foreground")
    func receiveInChat_presentsOnForeground() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        coordinator.serverBalanceDidLoad(holdings: [], startedAt: Self.clockStart)
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: false, hasOpenDialog: false)
        coordinator.balanceDidChange(holdings: [Self.usdf(1_000_000)])
        #expect(!coordinator.isPresenting)

        coordinator.appDidBecomeActive()
        #expect(coordinator.isPresenting)
    }

    @Test("A2 row 4: an account funded at upgrade presents at the next safe screen")
    func fundedAtUpgrade_presentsAtSafeScreen() {
        let (coordinator, _) = makeCoordinator(stored: nil)
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: true, hasOpenDialog: false)
        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(1_000_000)], startedAt: Self.clockStart)
        #expect(!coordinator.isPresenting)

        atGroupsRoot(coordinator)
        #expect(coordinator.isPresenting)
    }

    @Test("A2: a tray open on the Groups root holds the prompt, on the root and on foreground, until it closes")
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
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: true, hasOpenDialog: false)
        coordinator.beginLocalPresentation()
        coordinator.endLocalPresentation()
        #expect(!coordinator.isPresenting)

        atGroupsRoot(coordinator)
        #expect(coordinator.isPresenting)
    }

    @Test("A2: a foreground with a sheet open stays pending, and closing the sheet presents it off the Groups root")
    func foreground_sheetOpen_presentsWhenSheetCloses() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: true, hasOpenDialog: false)
        coordinator.appDidBecomeActive()
        #expect(!coordinator.isPresenting)

        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: false, hasOpenDialog: false)
        #expect(coordinator.isPresenting)
    }

    @Test("A2: a foreground with only a dialog open presents")
    func foreground_dialogOpen_presents() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: false, hasOpenDialog: true)
        coordinator.appDidBecomeActive()
        #expect(coordinator.isPresenting)
    }

    @Test("A2: a dialog on the Groups root holds the in-use prompt until it closes")
    func inUse_dialogOpen_holdsPrompt() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        coordinator.serverBalanceDidLoad(holdings: [], startedAt: Self.clockStart)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: true)
        coordinator.balanceDidChange(holdings: [Self.usdf(1_000_000)])
        #expect(!coordinator.isPresenting)

        atGroupsRoot(coordinator)
        #expect(coordinator.isPresenting)
    }

    @Test("A2 row 15: an account backed up in Settings is never prompted")
    func backedUp_neverPrompts() {
        let (coordinator, _) = makeCoordinator(stored: .backedUp, funded: true)
        atGroupsRoot(coordinator)
        coordinator.appDidBecomeActive()
        coordinator.balanceDidChange(holdings: [Self.usdf(1_000_000)])
        #expect(!coordinator.isPresenting)
    }

    @Test("A2 rows 17, 18: an account made through the old onboarding is never prompted")
    func oldOnboarding_neverPrompts() {
        let (coordinator, _) = makeCoordinator(stored: nil, startedInGroupMoney: false, funded: true)
        atGroupsRoot(coordinator)
        coordinator.appDidBecomeActive()
        coordinator.balanceDidChange(holdings: [Self.usdf(1_000_000)])
        #expect(!coordinator.isPresenting)
        #expect(coordinator.allowsPushAsk)
    }

    // MARK: - Direct request payments (rows 3-3i) -

    @Test("Row 3: a payment whose top-up leaves a sub-cent leftover never prompts")
    func payment_subCentLeftover_noPrompt() {
        let clock = Clock()
        let (coordinator, _) = makeCoordinator(stored: .required, clock: clock)
        var refreshes = 0
        coordinator.requestBalanceRefresh = { refreshes += 1 }
        coordinator.serverBalanceDidLoad(holdings: [], startedAt: clock.now)
        atGroupsRoot(coordinator)

        coordinator.paymentDidStart()
        coordinator.balanceDidChange(holdings: [Self.usdf(5_000_000)])
        #expect(!coordinator.isPresenting)

        clock.now = clock.now.addingTimeInterval(5)
        coordinator.paymentDidEnd()
        #expect(refreshes == 1)
        #expect(!coordinator.isPresenting)

        clock.now = clock.now.addingTimeInterval(1)
        coordinator.balanceDidChange(holdings: [Self.usdf(4_000)])
        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(4_000)], startedAt: clock.now)
        #expect(!coordinator.isPresenting)
    }

    @Test("Row 3: a leftover of one cent or more prompts once the refresh after the result arrives")
    func payment_oneCentLeftover_prompts() {
        let clock = Clock()
        let (coordinator, _) = makeCoordinator(stored: .required, clock: clock)
        coordinator.serverBalanceDidLoad(holdings: [], startedAt: clock.now)
        atGroupsRoot(coordinator)

        coordinator.paymentDidStart()
        coordinator.balanceDidChange(holdings: [Self.usdf(5_000_000)])
        clock.now = clock.now.addingTimeInterval(5)
        coordinator.paymentDidEnd()
        coordinator.balanceDidChange(holdings: [Self.usdf(10_000)])
        #expect(!coordinator.isPresenting)

        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(10_000)], startedAt: clock.now)
        #expect(coordinator.isPresenting)
    }

    @Test("Row 3: a balance load that began before the result doesn't answer it")
    func payment_staleRefresh_doesNotClearOwed() {
        let clock = Clock()
        let (coordinator, _) = makeCoordinator(stored: .required, clock: clock)
        coordinator.serverBalanceDidLoad(holdings: [], startedAt: clock.now)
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
        let (coordinator, _) = makeCoordinator(stored: .required, clock: clock)
        coordinator.serverBalanceDidLoad(holdings: [], startedAt: clock.now)
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: true, hasOpenDialog: false)

        coordinator.paymentDidStart()
        coordinator.balanceDidChange(holdings: [Self.usdf(5_000_000)])
        clock.now = clock.now.addingTimeInterval(5)
        coordinator.paymentDidEnd()
        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(5_000_000)], startedAt: clock.now)
        #expect(!coordinator.isPresenting)

        atGroupsRoot(coordinator)
        #expect(coordinator.isPresenting)
    }

    @Test("Row 3f: a pending top-up record counts as in flight")
    func pendingTopUpRecord_blocksPrompt() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        var pending = true
        coordinator.hasPendingTopUpRecord = { pending }
        atGroupsRoot(coordinator)

        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(5_000_000)], startedAt: Self.clockStart)
        #expect(!coordinator.isPresenting)

        pending = false
        coordinator.balanceDidChange(holdings: [Self.usdf(5_000_000)])
        #expect(coordinator.isPresenting)
    }

    @Test("Row 3f: with no top-up record the balance is read at once")
    func noTopUpRecord_readsBalanceAtOnce() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        atGroupsRoot(coordinator)

        coordinator.serverBalanceDidLoad(holdings: [Self.usdf(5_000_000)], startedAt: Self.clockStart)
        #expect(coordinator.isPresenting)
    }

    @Test("Row 3g: no prompt while the payment is in flight, across a background and foreground")
    func payment_inFlight_acrossForeground() {
        let clock = Clock()
        let (coordinator, _) = makeCoordinator(stored: .required, clock: clock)
        coordinator.serverBalanceDidLoad(holdings: [], startedAt: clock.now)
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
        let (coordinator, _) = makeCoordinator(stored: .required, clock: clock)
        coordinator.serverBalanceDidLoad(holdings: [], startedAt: clock.now)
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: true, hasOpenDialog: false)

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
        let (coordinator, _) = makeCoordinator(stored: .required, clock: clock)
        var refreshes = 0
        coordinator.requestBalanceRefresh = { refreshes += 1 }
        coordinator.serverBalanceDidLoad(holdings: [], startedAt: clock.now)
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

    @Test("A3: the prompt stays up when the balance drops below the minimum while it shows")
    func presenting_balanceDrops_staysUp() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        atGroupsRoot(coordinator)
        coordinator.promptDidAppear()
        #expect(coordinator.isPresenting)

        coordinator.balanceDidChange(holdings: [])

        #expect(coordinator.isPresenting)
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

    // MARK: - A3 -

    @Test("A3 row 6: a prompt killed mid-way presents again at the next launch")
    func relaunch_presentsAgain() {
        let store = MemoryStore()
        let (first, _) = makeCoordinator(stored: .required, store: store, funded: true)
        first.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        #expect(first.isPresenting)

        let (relaunched, _) = makeCoordinator(stored: nil, store: store)
        relaunched.appDidBecomeActive()
        relaunched.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: false, hasOpenDialog: false)
        #expect(!relaunched.isPresenting)
        relaunched.serverBalanceDidLoad(holdings: [Self.usdf(1_000_000)], startedAt: Self.clockStart)
        #expect(relaunched.isPresenting)
    }

    @Test("A3: the prompt cannot finish before the backup is recorded")
    func finish_requiresBackup() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        #expect(coordinator.isPresenting)

        coordinator.promptDidFinish()
        #expect(coordinator.isPresenting)

        coordinator.recordBackup(method: .photos)
        coordinator.promptDidFinish()
        #expect(!coordinator.isPresenting)
    }

    @Test("A6: finishing returns to the Groups root once, while the prompt still covers the tabs")
    func finish_returnsToGroupsRoot() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        var coveredAtReturn: [Bool] = []
        coordinator.onPromptFinished = { coveredAtReturn.append(coordinator.isPresenting) }
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.promptDidFinish()
        #expect(coveredAtReturn.isEmpty)

        coordinator.recordBackup(method: .photos)
        coordinator.promptDidFinish()
        coordinator.promptDidFinish()
        #expect(coveredAtReturn == [true])
    }

    @Test("A6: the backup is stored before the success state ends")
    func recordBackup_writesImmediately() {
        let (coordinator, store) = makeCoordinator(stored: .required, funded: true)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.recordBackup(method: .screenshot)

        #expect(store.records[Self.owner] == .backedUp)
        #expect(coordinator.isPresenting)
    }

    // MARK: - B5 -

    @Test("B5 row 28: push asks wait while the prompt is pending")
    func pushAsk_heldWhilePending() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        #expect(!coordinator.allowsPushAsk)

        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        #expect(coordinator.isPresenting)
        #expect(!coordinator.allowsPushAsk)
    }

    @Test("B5: push asks wait until the next foreground after the prompt completes")
    func pushAsk_heldUntilForeground() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        coordinator.recordBackup(method: .photos)
        coordinator.promptDidFinish()
        #expect(!coordinator.allowsPushAsk)

        coordinator.appDidBecomeActive()
        #expect(coordinator.allowsPushAsk)
        #expect(!coordinator.isPresenting)
    }

    @Test("B5: the notifications card hides while the prompt is pending or showing, not after it completes")
    func notificationsCard_heldOnlyWhilePromptOwed() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        #expect(!coordinator.allowsNotificationsCard)

        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        #expect(coordinator.isPresenting)
        #expect(!coordinator.allowsNotificationsCard)

        coordinator.recordBackup(method: .photos)
        coordinator.promptDidFinish()
        #expect(!coordinator.allowsPushAsk)
        #expect(coordinator.allowsNotificationsCard)
    }

    @Test("B5: an account that owes nothing allows push asks")
    func pushAsk_allowedWhenNotOwed() {
        let (coordinator, _) = makeCoordinator(stored: .backedUp)
        #expect(coordinator.allowsPushAsk)
    }

    @Test("B2 row 21: Add Money does not ask for push while the account owes a backup")
    func addMoneyAsk_heldWhileOwed() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        #expect(coordinator.allowsPushAsk)
        #expect(!coordinator.allowsAddMoneyPushAsk)
    }

    @Test("B2: Add Money asks for an account made through the old onboarding")
    func addMoneyAsk_oldOnboarding() {
        let (coordinator, _) = makeCoordinator(stored: nil, startedInGroupMoney: false)
        #expect(coordinator.allowsAddMoneyPushAsk)
    }

    @Test("B2 row 21: an inline Add Money success's ask follows the Add Money rule; other flows ask")
    func inlineAsk_byOrigin() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        #expect(!coordinator.allowsPushAsk(after: .addMoney))
        #expect(coordinator.allowsPushAsk(after: .transaction))
    }

    // MARK: - A prompt latched before its cover could present -

    @Test("A3: a local cover that opens before the prompt is on screen takes the latch back, and closing it presents again")
    func localCover_beforePromptAppears_retractsLatch() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        atGroupsRoot(coordinator)
        #expect(coordinator.isPresenting)

        coordinator.beginLocalPresentation()
        #expect(!coordinator.isPresenting)

        coordinator.endLocalPresentation()
        #expect(coordinator.isPresenting)
    }

    @Test("A3: a settling payment that starts before the prompt is on screen takes the latch back")
    func settling_beforePromptAppears_retractsLatch() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        atGroupsRoot(coordinator)
        #expect(coordinator.isPresenting)

        coordinator.beginSettling()
        #expect(!coordinator.isPresenting)

        coordinator.endSettling()
        #expect(coordinator.isPresenting)
    }

    @Test("A3: a router sheet that opens before the prompt is on screen takes the latch back")
    func routerSheet_beforePromptAppears_retractsLatch() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        atGroupsRoot(coordinator)
        #expect(coordinator.isPresenting)

        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: true, hasOpenDialog: false)
        #expect(!coordinator.isPresenting)

        atGroupsRoot(coordinator)
        #expect(coordinator.isPresenting)
    }

    @Test("A3: once the prompt is on screen, a local cover or a settling payment does not take it down")
    func promptOnScreen_staysUntilFinished() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        atGroupsRoot(coordinator)
        coordinator.promptDidAppear()

        coordinator.beginLocalPresentation()
        coordinator.beginSettling()
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: true, hasOpenDialog: true)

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

    /// A coordinator past its cold-launch foreground, off the Groups root, whose account then
    /// becomes funded: only a foreground arm can present it.
    private func fundedAfterColdLaunch() -> AccessKeyBackupCoordinator {
        let (coordinator, _) = makeCoordinator(stored: .required)
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: false, hasOpenDialog: false)
        coordinator.serverBalanceDidLoad(holdings: [], startedAt: Self.clockStart)
        coordinator.appDidBecomeActive()
        coordinator.balanceDidChange(holdings: [Self.usdf(1_000_000)])
        return coordinator
    }

    @Test("Row 6: a Control Center pull (active, inactive, active) does not arm the prompt off the Groups root")
    func foregroundArm_controlCenterPull_doesNotArm() {
        let coordinator = fundedAfterColdLaunch()
        #expect(!coordinator.isPresenting)

        coordinator.appDidBecomeActive()
        #expect(!coordinator.isPresenting)
    }

    @Test("Row 6: coming back from the background arms the prompt off the Groups root")
    func foregroundArm_afterBackground_arms() {
        let coordinator = fundedAfterColdLaunch()

        coordinator.appDidEnterBackground()
        coordinator.appDidBecomeActive()
        #expect(coordinator.isPresenting)
    }

    @Test("Row 6: the cold launch's first active arms the prompt off the Groups root")
    func foregroundArm_coldLaunch_arms() {
        let (coordinator, _) = makeCoordinator(stored: .required, funded: true)
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: false, hasOpenDialog: false)
        #expect(!coordinator.isPresenting)

        coordinator.appDidBecomeActive()
        #expect(coordinator.isPresenting)
    }
}
