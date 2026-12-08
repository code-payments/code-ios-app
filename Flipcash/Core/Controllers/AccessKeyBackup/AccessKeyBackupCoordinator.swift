//
//  AccessKeyBackupCoordinator.swift
//  Flipcash
//

import Foundation
import FlipcashCore
import Logging

nonisolated private let logger = Logger(label: "flipcash.access-key-backup")

/// Decides when the blocking Access Key backup prompt presents for the signed-in account, and
/// holds every push ask while it is owed (spec A1–A3, B5).
///
/// The shell reports what is on screen, the session reports balances, and the root container
/// presents the prompt while ``isPresenting`` is true. Whether the account is owed the prompt is
/// read from its current balance each time, never stored. The rules are in
/// ``AccessKeyFunding``, ``AccessKeyBackupPolicy`` and ``PushAskGate``.
@MainActor
@Observable
final class AccessKeyBackupCoordinator {

    /// The account's backup record; nil reads as backed up.
    private(set) var record: AccessKeyBackupRecord?

    /// Whether the root container shows the prompt.
    private(set) var isPresenting = false

    /// True from the prompt's completion until the next foreground, while push asks wait (B5).
    private(set) var isAwaitingForegroundAfterPrompt = false

    /// How many Apple Pay request payments are in flight: Pay was tapped and no result has come back.
    /// Two requests' runs can overlap, so this counts them and the prompt waits for the last.
    private var paymentsInFlight = 0

    /// A payment is in flight, so the prompt doesn't present.
    var isPaymentInFlight: Bool { paymentsInFlight > 0 }

    private var isForegroundArmed = false
    /// The next foreground may arm the prompt: true at launch and after the app was backgrounded,
    /// so an active phase that only follows a Control Center pull does not arm it.
    private var isForegroundDue = true
    /// The app went to the background and hasn't come back; false at launch, whose first activation reads the record on its own.
    private var isReturningFromBackground = false
    /// The prompt cover has appeared since ``isPresenting`` last became true.
    private var isPromptOnScreen = false
    private var surface: AccessKeyBackupPolicy.Surface = .unknown
    private var settlingHolds = 0
    private var shellHasOpenPresentation = true
    private var localPresentationHolds = 0
    /// The settled holdings as last reported.
    private var holdings: [AccessKeyFunding.Holding] = []
    /// The first server balance load has finished; a cached balance never counts.
    private var isFirstLoadDone = false
    /// A payment result came back and no balance load that started after it has finished.
    private var isBalanceRefreshOwed = false
    /// When the last payment result came back; a load that started earlier doesn't answer it.
    private var lastResultAt = Date.distantPast
    /// The record in memory failed to write; the next foreground writes it again.
    private var isRecordUnsaved = false
    /// The stored record couldn't be read; the account owes nothing until a foreground reads it.
    private var isRecordUnread = false

    /// The signed-in account the record belongs to.
    @ObservationIgnored let owner: PublicKey
    @ObservationIgnored private let store: any AccessKeyBackupStoring
    @ObservationIgnored private let startedInGroupMoney: Bool
    @ObservationIgnored private let now: () -> Date

    /// Runs as the prompt leaves after success, to land the user on the Groups tab root (A6 step 3).
    @ObservationIgnored var onPromptFinished: () -> Void = {}
    /// Whether a pending top-up record counts as a payment in flight: one from an earlier launch only while its request is open, or not stored and its order not read back as failed; one this process wrote, resumed or retried always counts.
    @ObservationIgnored var hasPendingTopUpRecord: () -> Bool = { false }
    /// Reads a leftover top-up record again; a read that fails or times out leaves it counting.
    @ObservationIgnored var rereadTopUpRecord: () -> Void = {}
    /// Asks the session for a balance load, once a payment result has come back.
    @ObservationIgnored var requestBalanceRefresh: () -> Void = {}
    /// Whether a balance update counts the account as funded whatever it holds, for the debug flag.
    @ObservationIgnored private(set) var treatsAsFunded: () -> Bool = { false }

    /// Loads the account's record and runs the one-time upgrade migration (A1).
    init(
        owner: PublicKey,
        store: any AccessKeyBackupStoring = KeychainAccessKeyBackupStore(),
        startedInGroupMoney: Bool,
        now: @escaping () -> Date = Date.init
    ) {
        self.owner = owner
        self.store = store
        self.startedInGroupMoney = startedInGroupMoney
        self.now = now

        readRecord()
    }

    // MARK: - Reads -

    /// Whether the account is owed the prompt now (A2): not backed up, and its current settled
    /// balance meets the minimum.
    var isEligible: Bool {
        record?.needsBackup == true && isFirstLoadDone && isFunded
    }

    private var isFunded: Bool {
        treatsAsFunded() || AccessKeyFunding.funded(holdings)
    }

    /// Whether any push ask may fire (B5).
    var allowsPushAsk: Bool {
        PushAskGate.allows(
            isBackupPromptPending: isEligible || isPresenting,
            isAwaitingForegroundAfterPrompt: isAwaitingForegroundAfterPrompt
        )
    }

    /// Whether the notifications card may show (B5).
    var allowsNotificationsCard: Bool {
        PushAskGate.allowsNotificationsCard(isBackupPromptPending: isEligible || isPresenting)
    }

    /// Whether the Add Money processing screen may ask for push (B2).
    var allowsAddMoneyPushAsk: Bool {
        PushAskGate.allowsAddMoneyAsk(
            owesBackup: record?.needsBackup == true,
            allowsPushAsk: allowsPushAsk
        )
    }

    /// Whether the ask held after an in-place success may present, by the flow that made it.
    func allowsPushAsk(after origin: TransactionNotificationPrompt.Origin) -> Bool {
        switch origin {
        case .transaction: allowsPushAsk
        case .addMoney: allowsAddMoneyPushAsk
        }
    }

    // MARK: - Inputs -

    /// Records what the shell has on screen.
    func updateSurface(isGroupsRootIdle: Bool, hasOpenPresentation: Bool, hasOpenDialog: Bool) {
        shellHasOpenPresentation = hasOpenPresentation
        let updated = AccessKeyBackupPolicy.Surface(
            isGroupsRootIdle: isGroupsRootIdle,
            hasOpenPresentation: hasOpenPresentation || localPresentationHolds > 0,
            hasOpenDialog: hasOpenDialog,
            isSettling: settlingHolds > 0
        )
        guard updated != surface else { return }
        surface = updated
        evaluate()
    }

    /// A tray or dialog a screen presents itself is open; the prompt waits until it closes.
    func beginLocalPresentation() {
        localPresentationHolds += 1
        surface.hasOpenPresentation = true
        evaluate()
    }

    /// Ends a hold from ``beginLocalPresentation()``.
    func endLocalPresentation() {
        localPresentationHolds = max(0, localPresentationHolds - 1)
        surface.hasOpenPresentation = shellHasOpenPresentation || localPresentationHolds > 0
        evaluate()
    }

    /// The settled balances changed; the prompt reads them as they are now.
    func balanceDidChange(holdings: [AccessKeyFunding.Holding]) {
        self.holdings = holdings
        evaluate()
    }

    /// A balance load from the server finished; `startedAt` is when it began. The first one makes
    /// the balance readable, and one that began after a payment result answers it.
    func serverBalanceDidLoad(holdings: [AccessKeyFunding.Holding], startedAt: Date) {
        self.holdings = holdings
        isFirstLoadDone = true
        if startedAt >= lastResultAt { isBalanceRefreshOwed = false }
        evaluate()
    }

    /// A leftover top-up record's standing was resolved after the last check, so the prompt asks again.
    func topUpRecordDidResolve() {
        evaluate()
    }

    /// Pay was tapped and the wallet sheet is opening, or a payment resumes after a relaunch. While
    /// a payment is in flight the prompt doesn't present.
    func paymentDidStart() {
        paymentsInFlight += 1
    }

    /// One payment was sent, failed, or its sheet closed before a charge; each start gets one end.
    /// The prompt waits for the balance load that follows the result, then reads the balance, and
    /// for any other payment still in flight.
    func paymentDidEnd() {
        guard paymentsInFlight > 0 else { return }
        paymentsInFlight -= 1
        isBalanceRefreshOwed = true
        lastResultAt = now()
        if hasPendingTopUpRecord() { rereadTopUpRecord() }
        requestBalanceRefresh()
        evaluate()
    }

    /// Counts the account as funded whenever `isOn` reads true, for the debug flag, and checks
    /// again each time an observable value `isOn` reads changes.
    func observeFundingOverride(_ isOn: @escaping () -> Bool) {
        treatsAsFunded = isOn
        trackFundingOverride()
    }

    /// The app became active: push asks held after a completed prompt are released, and a launch
    /// or a return from the background lets the prompt present over the restored screen.
    func appDidBecomeActive() {
        isAwaitingForegroundAfterPrompt = false
        let followsBackground = isReturningFromBackground
        isReturningFromBackground = false
        if isForegroundDue {
            isForegroundArmed = true
            isForegroundDue = false
        }
        if followsBackground, !isPaymentInFlight, hasPendingTopUpRecord() {
            rereadTopUpRecord()
        }
        if isRecordUnread { readRecord() }
        retryUnsavedRecord()
        evaluate()
    }

    /// The app went to the background; its next return counts as a foreground.
    func appDidEnterBackground() {
        isForegroundDue = true
        isReturningFromBackground = true
    }

    /// The prompt cover is on screen; from here only ``promptDidFinish()`` takes it down (A3).
    func promptDidAppear() {
        // An appearance that lands after the prompt was withdrawn must not pin the next latch.
        guard isPresenting else { return }
        isPromptOnScreen = true
    }

    /// A processing screen or a settling payment is showing; the prompt waits until it ends.
    func beginSettling() {
        settlingHolds += 1
        surface.isSettling = true
        evaluate()
    }

    /// Ends a hold from ``beginSettling()``.
    func endSettling() {
        settlingHolds = max(0, settlingHolds - 1)
        surface.isSettling = settlingHolds > 0
        evaluate()
    }

    /// The Access Key was backed up; the flag is written at once so a kill during the success
    /// state does not lose it.
    func recordBackup(method: AccessKeyBackupMethod) {
        // An unread record may owe a backup; the backup stands over whatever a later read finds.
        guard isRecordUnread || record?.needsBackup == true else { return }
        isRecordUnread = false
        record = .backedUp
        save(.backedUp)
    }

    /// The prompt finished its success state and leaves; push asks wait for the next foreground.
    func promptDidFinish() {
        guard isPresenting, record?.needsBackup != true else { return }
        // Navigates while the cover still hides the tabs, so the user never sees the screen left.
        onPromptFinished()
        isPresenting = false
        isPromptOnScreen = false
        isForegroundArmed = false
        isAwaitingForegroundAfterPrompt = true
    }

    #if DEBUG
    /// Puts the account back to owing a backup, so the prompt can be exercised on a device.
    func resetForTesting() {
        AccountManager.debugResetAccessKeyBackupRecord(for: owner)
        AccessKeyRefusedTapMarker(owner: owner).set(false)
        record = .required
        isAwaitingForegroundAfterPrompt = false
        evaluate()
    }
    #endif

    // MARK: - Private -

    /// Reads the stored record and runs the upgrade migration (A1); a failed read leaves the record
    /// unread, so nothing is migrated or written until a later read succeeds.
    private func readRecord() {
        let stored: AccessKeyBackupRecord?
        do {
            stored = try store.record(for: owner)
        } catch {
            isRecordUnread = true
            logger.warning("Failed to read the Access Key backup record", metadata: ["error": "\(error)"])
            return
        }
        isRecordUnread = false
        let migrated = AccessKeyBackupPolicy.migrated(stored, startedInGroupMoney: startedInGroupMoney)
        if let migrated, migrated != stored {
            isRecordUnsaved = !store.setRecord(migrated, for: owner)
        }
        record = migrated
    }

    private func trackFundingOverride() {
        withObservationTracking {
            _ = treatsAsFunded()
        } onChange: {
            // Runs before the change lands; the check reads the new value on the main actor.
            Task { @MainActor [weak self] in
                guard let self else { return }
                evaluate()
                trackFundingOverride()
            }
        }
    }

    private func save(_ updated: AccessKeyBackupRecord) {
        isRecordUnsaved = !store.setRecord(updated, for: owner)
        if isRecordUnsaved {
            logger.warning("Failed to save the Access Key backup record", metadata: ["record": "\(updated)"])
        }
    }

    private func retryUnsavedRecord() {
        guard isRecordUnsaved, let record else { return }
        save(record)
    }

    /// Presents the prompt when the gate opens. A prompt whose cover has not appeared yet is
    /// withdrawn when the gate closes, because a cover cannot present over a screen's own sheet
    /// and would otherwise stay latched with nothing shown; one already on screen stays (A3).
    private func evaluate() {
        guard !isPresenting || !isPromptOnScreen else { return }
        // A foreground only counts for a prompt already owed; money that arrives later waits for
        // the Groups root (row 2). The arm survives a settling payment, an open sheet, and the
        // wait for the first balance load.
        if isFirstLoadDone && !isEligible {
            isForegroundArmed = false
        }
        let presentation = AccessKeyFunding.Presentation(
            backedUp: record?.needsBackup != true,
            firstLoadDone: isFirstLoadDone,
            atPresentationPoint: AccessKeyBackupPolicy.isAtPresentationPoint(isForegroundArmed: isForegroundArmed, surface: surface),
            paymentInFlight: isPaymentInFlight,
            pendingTopUpRecord: hasPendingTopUpRecord(),
            balanceRefreshOwed: isBalanceRefreshOwed,
            holdings: holdings,
            treatsAsFunded: treatsAsFunded()
        )
        let shouldPresent = AccessKeyFunding.shouldPresent(presentation)
        if shouldPresent != isPresenting {
            isPresenting = shouldPresent
        }
    }
}
