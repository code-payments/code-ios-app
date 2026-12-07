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

/// Spec A1–A3 and B2/B5 as the coordinator applies them to a running session.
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

    /// Holds each tail sleep until the test ends it.
    private final class TailSleeper {
        private var waiting: [CheckedContinuation<Void, Never>] = []

        var pending: Int { waiting.count }

        func sleep(_ interval: TimeInterval) async {
            await withCheckedContinuation { waiting.append($0) }
        }

        /// Ends every pending sleep and lets the woken tasks run.
        func endAll() async {
            let woken = waiting
            waiting.removeAll()
            woken.forEach { $0.resume() }
            for _ in 0..<20 { await Task.yield() }
        }

        /// Waits until `count` sleeps are pending.
        func waitForPending(_ count: Int) async {
            for _ in 0..<100 where pending < count { await Task.yield() }
        }
    }

    private static let owner = PublicKey.mock

    private func makeCoordinator(
        stored: AccessKeyBackupRecord?,
        startedInGroupMoney: Bool = true,
        store: MemoryStore = MemoryStore(),
        clock: Clock = Clock(),
        sleeper: TailSleeper = TailSleeper(),
        holdStore: MemoryAccessKeyHoldStore = MemoryAccessKeyHoldStore()
    ) -> (AccessKeyBackupCoordinator, MemoryStore) {
        if let stored {
            store.records[Self.owner] = stored
        }
        let coordinator = AccessKeyBackupCoordinator(
            owner: Self.owner,
            store: store,
            holdStore: holdStore,
            startedInGroupMoney: startedInGroupMoney,
            now: { clock.now },
            sleep: { await sleeper.sleep($0) }
        )
        return (coordinator, store)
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

    // MARK: - Pass-through payments -

    private static let heldRequest = PaymentRequestID(data: Data([9]))

    @Test("Item 1: a balance reported during the hold isn't replayed when the server shows the wallet empty")
    func passThrough_staleBalance_notReplayed() async {
        let sleeper = TailSleeper()
        let (coordinator, store) = makeCoordinator(stored: .required, sleeper: sleeper)
        let server = FakeAccessKeyHoldServer()
        server.balanceResult = [0]
        coordinator.holds.attach(server: server)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.holds.begin(Self.heldRequest)
        coordinator.balanceDidChange(holdsBalance: true)
        coordinator.holds.paymentDidSucceed(Self.heldRequest)
        await sleeper.waitForPending(1)
        await sleeper.endAll()

        #expect(!coordinator.isPresenting)
        #expect(store.records[Self.owner] == .required)
    }

    @Test("Item 7: a beta flag change after the check doesn't replay a balance dropped during the hold")
    func passThrough_staleBalance_notReplayedOnFlagChange() async {
        var storedOptions = Defaults<Set<String>>(.betaFlags)
        var appliedDefaults = Defaults<Set<String>>(.appliedBetaFlagDefaults)
        let savedOptions = storedOptions.wrappedValue
        let savedDefaults = appliedDefaults.wrappedValue
        let flags = BetaFlags()
        flags.set(.treatAccessKeyBackupAsFunded, enabled: false)
        storedOptions.wrappedValue = savedOptions
        appliedDefaults.wrappedValue = savedDefaults
        let sleeper = TailSleeper()
        let (coordinator, store) = makeCoordinator(stored: .required, sleeper: sleeper)
        coordinator.observeFundingOverride { flags.hasEnabled(.treatAccessKeyBackupAsFunded) }
        let server = FakeAccessKeyHoldServer()
        server.balanceResult = [0]
        coordinator.holds.attach(server: server)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.holds.begin(Self.heldRequest)
        coordinator.balanceDidChange(holdsBalance: true)
        coordinator.holds.paymentDidSucceed(Self.heldRequest)
        await sleeper.waitForPending(1)
        await sleeper.endAll()
        flags.set(.vibrateOnScan, enabled: !flags.hasEnabled(.vibrateOnScan))
        storedOptions.wrappedValue = savedOptions
        appliedDefaults.wrappedValue = savedDefaults
        await settleHoldTasks()

        #expect(!coordinator.isPresenting)
        #expect(store.records[Self.owner] == .required)
    }

    @Test("Item 7: a hold stored before a kill holds the first balance update after launch")
    func passThrough_restoredHold_holdsFirstBalance() {
        let holdStore = MemoryAccessKeyHoldStore()
        let start = Clock().now
        holdStore.setAccessKeyHold(AccessKeyHold(
            account: Self.owner.base58,
            requestID: Self.heldRequest.data,
            start: start,
            anchor: start,
            cursor: nil,
            charge: .authorized,
            resolvedAt: nil,
            resolution: nil
        ))
        let (coordinator, store) = makeCoordinator(stored: .required, holdStore: holdStore)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.balanceDidChange(holdsBalance: true)

        #expect(!coordinator.isPresenting)
        #expect(store.records[Self.owner] == .required)
    }

    @Test("Item 3: a balance held while the stored holds were unreadable latches once a read finds none")
    func unreadHolds_balanceLatchesAfterRead() async {
        let holdStore = MemoryAccessKeyHoldStore()
        holdStore.failsReads = true
        let (coordinator, store) = makeCoordinator(stored: .required, holdStore: holdStore)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.balanceDidChange(holdsBalance: true)
        #expect(store.records[Self.owner] == .required)

        holdStore.failsReads = false
        coordinator.appDidBecomeActive()
        await settleHoldTasks()

        #expect(store.records[Self.owner] == .requiredFunded)
    }

    @Test("ak-hold-04: a funded account prompts once the hold store stays unreadable past the read retries")
    func unreadableHolds_promptsAfterRetries() async {
        let holdStore = MemoryAccessKeyHoldStore()
        holdStore.failsReads = true
        let sleeper = TailSleeper()
        let (coordinator, store) = makeCoordinator(stored: .required, sleeper: sleeper, holdStore: holdStore)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.balanceDidChange(holdsBalance: true)
        #expect(!coordinator.isPresenting)

        for _ in 0..<5 { await sleeper.endAll() }

        #expect(store.records[Self.owner] == .requiredFunded)
        #expect(coordinator.isPresenting)
    }

    @Test("ak-hold-04: a funded account prompts on the next balance update once an owed check clears its holds at the cap")
    func owedCheckPastCap_nextBalancePrompts() async {
        let clock = Clock()
        let sleeper = TailSleeper()
        let (coordinator, store) = makeCoordinator(stored: .required, clock: clock, sleeper: sleeper)
        let server = FakeAccessKeyHoldServer()
        server.feedItems = nil
        coordinator.holds.attach(server: server)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.holds.begin(Self.heldRequest)
        coordinator.holds.paymentDidSucceed(Self.heldRequest)
        await sleeper.endAll()
        coordinator.balanceDidChange(holdsBalance: true)
        #expect(!coordinator.isPresenting)

        clock.now = clock.now.addingTimeInterval(AccessKeyFunding.holdCap)
        await sleeper.endAll()
        await sleeper.endAll()
        coordinator.balanceDidChange(holdsBalance: true)

        #expect(store.records[Self.owner] == .requiredFunded)
        #expect(coordinator.isPresenting)
    }

    @Test("Row 3o: an owed check cleared at the cap applies the last balance seen at once, without another update")
    func owedCheckPastCap_appliesLastBalance() async {
        let clock = Clock()
        let sleeper = TailSleeper()
        let (coordinator, store) = makeCoordinator(stored: .required, clock: clock, sleeper: sleeper)
        let server = FakeAccessKeyHoldServer()
        server.feedItems = nil
        coordinator.holds.attach(server: server)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.holds.begin(Self.heldRequest)
        coordinator.holds.paymentDidSucceed(Self.heldRequest)
        await sleeper.endAll()
        coordinator.balanceDidChange(holdsBalance: true)
        #expect(!coordinator.isPresenting)

        clock.now = clock.now.addingTimeInterval(AccessKeyFunding.holdCap)
        await sleeper.endAll()
        await sleeper.endAll()

        #expect(!coordinator.holds.isHolding)
        #expect(store.records[Self.owner] == .requiredFunded)
        #expect(coordinator.isPresenting)
    }

    @Test("Row 3o: an owed check cleared at the cap doesn't prompt when the last balance seen was empty")
    func owedCheckPastCap_emptyLastBalance_noPrompt() async {
        let clock = Clock()
        let sleeper = TailSleeper()
        let (coordinator, store) = makeCoordinator(stored: .required, clock: clock, sleeper: sleeper)
        let server = FakeAccessKeyHoldServer()
        server.feedItems = nil
        coordinator.holds.attach(server: server)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.holds.begin(Self.heldRequest)
        coordinator.balanceDidChange(holdsBalance: true)
        coordinator.holds.paymentDidSucceed(Self.heldRequest)
        await sleeper.endAll()
        coordinator.balanceDidChange(holdsBalance: false)

        clock.now = clock.now.addingTimeInterval(AccessKeyFunding.holdCap)
        await sleeper.endAll()
        await sleeper.endAll()

        #expect(!coordinator.holds.isHolding)
        #expect(store.records[Self.owner] == .required)
        #expect(!coordinator.isPresenting)
    }

    @Test("Round 5 item 1: a balance seen while the record can't be read latches once a later read succeeds")
    func unreadRecord_balanceLatchesAfterRead() async {
        let store = MemoryStore()
        store.records[Self.owner] = .required
        store.failsReads = true
        let (coordinator, _) = makeCoordinator(stored: nil, startedInGroupMoney: false, store: store)
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.balanceDidChange(holdsBalance: true)
        #expect(!coordinator.isEligible)

        store.failsReads = false
        coordinator.appDidBecomeActive()
        await settleHoldTasks()

        #expect(coordinator.isEligible)
        #expect(coordinator.isPresenting)
        #expect(store.records[Self.owner] == .requiredFunded)
    }

    @Test("Round 5 item 1: a balance seen during a hold while the record can't be read isn't replayed when the server shows the wallet empty")
    func unreadRecord_staleHoldBalance_notReplayed() async {
        let store = MemoryStore()
        store.records[Self.owner] = .required
        store.failsReads = true
        let sleeper = TailSleeper()
        let (coordinator, _) = makeCoordinator(stored: nil, startedInGroupMoney: false, store: store, sleeper: sleeper)
        let server = FakeAccessKeyHoldServer()
        server.balanceResult = [0]
        coordinator.holds.attach(server: server)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.holds.begin(Self.heldRequest)
        coordinator.balanceDidChange(holdsBalance: true)
        coordinator.holds.paymentDidSucceed(Self.heldRequest)
        await sleeper.waitForPending(1)
        await sleeper.endAll()

        store.failsReads = false
        coordinator.appDidBecomeActive()
        await settleHoldTasks()

        #expect(!coordinator.isEligible)
        #expect(store.records[Self.owner] == .required)
    }

    @Test("Round 5 item 1: a balance seen while the stored holds were unreadable isn't latched when the read finds an open hold")
    func unreadHolds_readFindsOpenHold_balanceHeld() async {
        let holdStore = MemoryAccessKeyHoldStore()
        let start = Clock().now
        holdStore.setAccessKeyHold(AccessKeyHold(
            account: Self.owner.base58,
            requestID: Self.heldRequest.data,
            start: start,
            anchor: start,
            cursor: nil,
            charge: .authorized,
            resolvedAt: nil,
            resolution: nil
        ))
        holdStore.failsReads = true
        let (coordinator, store) = makeCoordinator(stored: .required, holdStore: holdStore)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.balanceDidChange(holdsBalance: true)
        holdStore.failsReads = false
        coordinator.appDidBecomeActive()
        await settleHoldTasks()

        #expect(store.records[Self.owner] == .required)
    }

    @Test("Round 5 item 1: an end-of-hold finding made while the record can't be read latches once it reads, over a later empty balance")
    func unreadRecord_endOfHoldFinding_kept() async {
        let store = MemoryStore()
        store.records[Self.owner] = .required
        store.failsReads = true
        let sleeper = TailSleeper()
        let (coordinator, _) = makeCoordinator(stored: nil, startedInGroupMoney: false, store: store, sleeper: sleeper)
        let server = FakeAccessKeyHoldServer()
        server.balanceResult = [5]
        coordinator.holds.attach(server: server)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.holds.begin(Self.heldRequest)
        coordinator.holds.paymentDidSucceed(Self.heldRequest)
        await sleeper.waitForPending(1)
        await sleeper.endAll()
        coordinator.balanceDidChange(holdsBalance: false)

        store.failsReads = false
        coordinator.appDidBecomeActive()
        await settleHoldTasks()

        #expect(coordinator.isEligible)
        #expect(store.records[Self.owner] == .requiredFunded)
    }

    @Test("Round 5 item 1: an unread record runs no migration, and a later read keeps a stored funded record")
    func unreadRecord_noMigrationUntilRead() async {
        let store = MemoryStore()
        store.records[Self.owner] = .requiredFunded
        store.failsReads = true
        let (coordinator, _) = makeCoordinator(stored: nil, startedInGroupMoney: true, store: store)
        #expect(!coordinator.isEligible)

        store.failsReads = false
        coordinator.appDidBecomeActive()

        #expect(coordinator.isEligible)
        #expect(store.records[Self.owner] == .requiredFunded)
    }

    @Test("Round 5 item 1: a backup made while the record can't be read stands once the read succeeds")
    func unreadRecord_backupKept() async {
        let store = MemoryStore()
        store.records[Self.owner] = .requiredFunded
        store.failsReads = true
        let (coordinator, _) = makeCoordinator(stored: nil, startedInGroupMoney: false, store: store)

        coordinator.recordBackup(method: .settings)
        store.failsReads = false
        coordinator.appDidBecomeActive()

        #expect(!coordinator.isEligible)
        #expect(coordinator.record == .backedUp)
        #expect(store.records[Self.owner] == .backedUp)
    }

    @Test("Item 5: a backup the store fails to write counts at once and is written on the next foreground")
    func recordBackup_failedWrite_retriedOnForeground() {
        let (coordinator, store) = makeCoordinator(stored: .requiredFunded)
        store.failsWrites = true

        coordinator.recordBackup(method: .photos)
        #expect(coordinator.record == .backedUp)
        #expect(!coordinator.isEligible)

        store.failsWrites = false
        coordinator.appDidBecomeActive()

        #expect(store.records[Self.owner] == .backedUp)
    }

    @Test("Item 5: funding the store fails to write still prompts and is written on the next foreground")
    func balanceChange_failedWrite_retriedOnForeground() {
        let (coordinator, store) = makeCoordinator(stored: .required)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        store.failsWrites = true

        coordinator.balanceDidChange(holdsBalance: true)
        #expect(coordinator.record == .requiredFunded)
        #expect(coordinator.isPresenting)

        store.failsWrites = false
        coordinator.appDidBecomeActive()

        #expect(store.records[Self.owner] == .requiredFunded)
    }

    @Test("Item 11: turning the debug funding flag on re-checks funding at once")
    func debugFlagTurnedOn_latchesAtOnce() async {
        var storedOptions = Defaults<Set<String>>(.betaFlags)
        var appliedDefaults = Defaults<Set<String>>(.appliedBetaFlagDefaults)
        let savedOptions = storedOptions.wrappedValue
        let savedDefaults = appliedDefaults.wrappedValue
        let flags = BetaFlags()
        flags.set(.treatAccessKeyBackupAsFunded, enabled: false)
        let (coordinator, store) = makeCoordinator(stored: .required)
        coordinator.observeFundingOverride { flags.hasEnabled(.treatAccessKeyBackupAsFunded) }
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        coordinator.balanceDidChange(holdsBalance: false)
        #expect(store.records[Self.owner] == .required)

        flags.set(.treatAccessKeyBackupAsFunded, enabled: true)
        // The stored copy goes back before any suspension; the in-memory flag keeps the change.
        storedOptions.wrappedValue = savedOptions
        appliedDefaults.wrappedValue = savedDefaults
        await settleHoldTasks()

        #expect(store.records[Self.owner] == .requiredFunded)
        #expect(coordinator.isPresenting)
    }

    @Test("Row 3m: a prompt already owed still shows after a held payment sends and empties the wallet")
    func passThrough_owedPromptSurvivesLaterPayment() async {
        let sleeper = TailSleeper()
        let (coordinator, store) = makeCoordinator(stored: .requiredFunded, sleeper: sleeper)
        let server = FakeAccessKeyHoldServer()
        server.balanceResult = [0]
        coordinator.holds.attach(server: server)

        coordinator.holds.begin(Self.heldRequest)
        coordinator.holds.paymentDidSucceed(Self.heldRequest)
        await sleeper.waitForPending(1)
        await sleeper.endAll()
        coordinator.balanceDidChange(holdsBalance: false)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)

        #expect(coordinator.isPresenting)
        #expect(store.records[Self.owner] == .requiredFunded)
    }

    // MARK: - A2 -

    @Test("A2 row 1: money arriving on the Groups root presents the prompt")
    func receiveOnGroupsRoot_presents() {
        let (coordinator, store) = makeCoordinator(stored: .required)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        #expect(!coordinator.isPresenting)

        coordinator.balanceDidChange(holdsBalance: true)

        #expect(coordinator.isPresenting)
        #expect(store.records[Self.owner] == .requiredFunded)
    }

    @Test("The Treat Access Key Backup as Funded flag counts an empty wallet as funded")
    func treatAsFundedFlag_latchesWithoutBalance() {
        let (coordinator, store) = makeCoordinator(stored: .required)
        coordinator.observeFundingOverride { true }
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.balanceDidChange(holdsBalance: false)

        #expect(coordinator.isPresenting)
        #expect(store.records[Self.owner] == .requiredFunded)
    }

    @Test("A2 row 1: money arriving during a settling payment presents after it ends")
    func receiveWhileSettling_presentsAfter() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        coordinator.beginSettling()

        coordinator.balanceDidChange(holdsBalance: true)
        #expect(!coordinator.isPresenting)

        coordinator.endSettling()
        #expect(coordinator.isPresenting)
    }

    @Test("A2 row 2: money arriving in a chat waits for the Groups root")
    func receiveInChat_waitsForGroupsRoot() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        coordinator.appDidBecomeActive()
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.balanceDidChange(holdsBalance: true)
        #expect(!coordinator.isPresenting)

        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        #expect(coordinator.isPresenting)
    }

    @Test("A2 row 2: money arriving in a chat presents on the next foreground")
    func receiveInChat_presentsOnForeground() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: false, hasOpenDialog: false)
        coordinator.balanceDidChange(holdsBalance: true)
        #expect(!coordinator.isPresenting)

        coordinator.appDidBecomeActive()
        #expect(coordinator.isPresenting)
    }

    @Test("A2 row 4: an account funded at upgrade presents at the next safe screen")
    func fundedAtUpgrade_presentsAtSafeScreen() {
        let (coordinator, _) = makeCoordinator(stored: nil)
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: true, hasOpenDialog: false)
        coordinator.balanceDidChange(holdsBalance: true)
        #expect(!coordinator.isPresenting)

        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        #expect(coordinator.isPresenting)
    }

    @Test("A2: a tray open on the Groups root holds the prompt, on the root and on foreground, until it closes")
    func localPresentation_holdsPrompt() {
        let (coordinator, _) = makeCoordinator(stored: .requiredFunded)
        coordinator.beginLocalPresentation()
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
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
        let (coordinator, _) = makeCoordinator(stored: .requiredFunded)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: true, hasOpenDialog: false)
        coordinator.beginLocalPresentation()
        coordinator.endLocalPresentation()
        #expect(!coordinator.isPresenting)

        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        #expect(coordinator.isPresenting)
    }

    @Test("A2: a foreground with a sheet open stays pending, and closing the sheet presents it off the Groups root")
    func foreground_sheetOpen_presentsWhenSheetCloses() {
        let (coordinator, _) = makeCoordinator(stored: .requiredFunded)
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: true, hasOpenDialog: false)
        coordinator.appDidBecomeActive()
        #expect(!coordinator.isPresenting)

        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: false, hasOpenDialog: false)
        #expect(coordinator.isPresenting)
    }

    @Test("A2: a foreground with only a dialog open presents")
    func foreground_dialogOpen_presents() {
        let (coordinator, _) = makeCoordinator(stored: .requiredFunded)
        coordinator.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: false, hasOpenDialog: true)
        coordinator.appDidBecomeActive()
        #expect(coordinator.isPresenting)
    }

    @Test("A2: a dialog on the Groups root holds the in-use prompt until it closes")
    func inUse_dialogOpen_holdsPrompt() {
        let (coordinator, _) = makeCoordinator(stored: .required)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: true)
        coordinator.balanceDidChange(holdsBalance: true)
        #expect(!coordinator.isPresenting)

        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        #expect(coordinator.isPresenting)
    }

    @Test("A2 row 15: an account backed up in Settings is never prompted")
    func backedUp_neverPrompts() {
        let (coordinator, _) = makeCoordinator(stored: .backedUp)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        coordinator.appDidBecomeActive()
        coordinator.balanceDidChange(holdsBalance: true)
        #expect(!coordinator.isPresenting)
    }

    @Test("A2 rows 17, 18: an account made through the old onboarding is never prompted")
    func oldOnboarding_neverPrompts() {
        let (coordinator, _) = makeCoordinator(stored: nil, startedInGroupMoney: false)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        coordinator.appDidBecomeActive()
        coordinator.balanceDidChange(holdsBalance: true)
        #expect(!coordinator.isPresenting)
        #expect(coordinator.allowsPushAsk)
    }

    // MARK: - A3 -

    @Test("A3 row 6: a prompt killed mid-way presents again at the next launch")
    func relaunch_presentsAgain() {
        let store = MemoryStore()
        let (first, _) = makeCoordinator(stored: .required, store: store)
        first.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        first.balanceDidChange(holdsBalance: true)
        #expect(first.isPresenting)

        let (relaunched, _) = makeCoordinator(stored: nil, store: store)
        relaunched.appDidBecomeActive()
        relaunched.updateSurface(isGroupsRootIdle: false, hasOpenPresentation: false, hasOpenDialog: false)
        #expect(relaunched.isPresenting)
    }

    @Test("A3: the prompt cannot finish before the backup is recorded")
    func finish_requiresBackup() {
        let (coordinator, _) = makeCoordinator(stored: .requiredFunded)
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
        let (coordinator, _) = makeCoordinator(stored: .requiredFunded)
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
        let (coordinator, store) = makeCoordinator(stored: .requiredFunded)
        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)

        coordinator.recordBackup(method: .screenshot)

        #expect(store.records[Self.owner] == .backedUp)
        #expect(coordinator.isPresenting)
    }

    // MARK: - B5 -

    @Test("B5 row 28: push asks wait while the prompt is pending")
    func pushAsk_heldWhilePending() {
        let (coordinator, _) = makeCoordinator(stored: .requiredFunded)
        #expect(!coordinator.allowsPushAsk)

        coordinator.updateSurface(isGroupsRootIdle: true, hasOpenPresentation: false, hasOpenDialog: false)
        #expect(coordinator.isPresenting)
        #expect(!coordinator.allowsPushAsk)
    }

    @Test("B5: push asks wait until the next foreground after the prompt completes")
    func pushAsk_heldUntilForeground() {
        let (coordinator, _) = makeCoordinator(stored: .requiredFunded)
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
        let (coordinator, _) = makeCoordinator(stored: .requiredFunded)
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
}
