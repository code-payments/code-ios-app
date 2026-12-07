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
/// The shell reports what is on screen, the session reports balance changes, and the root
/// container presents the prompt while ``isPresenting`` is true. Every rule is in
/// ``AccessKeyBackupPolicy`` and ``PushAskGate``.
@MainActor
@Observable
final class AccessKeyBackupCoordinator {

    /// The account's backup record; nil reads as backed up.
    private(set) var record: AccessKeyBackupRecord?

    /// Whether the root container shows the prompt.
    private(set) var isPresenting = false

    /// True from the prompt's completion until the next foreground, while push asks wait (B5).
    private(set) var isAwaitingForegroundAfterPrompt = false

    private var isForegroundArmed = false
    private var surface: AccessKeyBackupPolicy.Surface = .unknown
    private var settlingHolds = 0
    private var shellHasOpenPresentation = true
    private var localPresentationHolds = 0
    /// The latest balance seen outside a hold while the record or the stored holds were unreadable,
    /// replayed once both read.
    private var balanceSeenUnread: Bool?
    /// The latest balance update, held or not; applied when holds end at the cap without a check.
    private var latestHoldsBalance = false
    /// An end-of-hold check found the account funded while the record was unreadable; latched
    /// once the record reads.
    private var isFundedSeenUnread = false
    /// The record in memory failed to write; the next foreground writes it again.
    private var isRecordUnsaved = false
    /// The stored record couldn't be read; the account owes nothing until a foreground reads it.
    private var isRecordUnread = false

    /// The signed-in account the record belongs to.
    @ObservationIgnored let owner: PublicKey
    @ObservationIgnored private let store: any AccessKeyBackupStoring
    @ObservationIgnored private let startedInGroupMoney: Bool

    /// The account's pass-through payment holds, which keep balance updates from making it eligible.
    @ObservationIgnored let holds: AccessKeyPaymentHolds

    /// Runs as the prompt leaves after success, to land the user on the Groups tab root (A6 step 3).
    @ObservationIgnored var onPromptFinished: () -> Void = {}
    /// Whether a balance update counts the account as funded whatever it holds, for the debug flag.
    @ObservationIgnored private(set) var treatsAsFunded: () -> Bool = { false }

    /// Loads the account's record and its payment holds, and runs the one-time upgrade migration (A1).
    init(
        owner: PublicKey,
        store: any AccessKeyBackupStoring = KeychainAccessKeyBackupStore(),
        holdStore: any AccessKeyHoldStoring,
        startedInGroupMoney: Bool,
        now: @escaping () -> Date = Date.init,
        sleep: @escaping (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    ) {
        self.owner = owner
        self.store = store
        self.startedInGroupMoney = startedInGroupMoney
        self.holds = AccessKeyPaymentHolds(account: owner, store: holdStore, now: now, sleep: sleep)

        readRecord()

        holds.onEligible = { [weak self] in self?.latchFunded() }
        holds.onLateRead = { [weak self] in self?.replayBalanceSeenUnread() }
        holds.onCapRelease = { [weak self] in
            guard let self else { return }
            balanceDidChange(holdsBalance: latestHoldsBalance)
        }
    }

    // MARK: - Reads -

    /// Whether the account is owed the prompt now (A2).
    var isEligible: Bool {
        AccessKeyBackupPolicy.isEligible(record)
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
    }

    /// Ends a hold from ``beginLocalPresentation()``.
    func endLocalPresentation() {
        localPresentationHolds = max(0, localPresentationHolds - 1)
        surface.hasOpenPresentation = shellHasOpenPresentation || localPresentationHolds > 0
        evaluate()
    }

    /// Latches funding from a balance update, outside a pass-through payment hold.
    func balanceDidChange(holdsBalance: Bool) {
        latestHoldsBalance = holdsBalance
        // A balance seen during a hold is the end-of-hold check's to decide, so it isn't replayed.
        if (isRecordUnread || holds.isUnread) && holds.holds.isEmpty { balanceSeenUnread = holdsBalance }
        latch(AccessKeyBackupPolicy.funded(record, holdsBalance: holdsBalance || treatsAsFunded(), inDirectPayment: holds.isHolding))
    }

    /// Counts the account as funded whenever `isOn` reads true, for the debug flag, and checks
    /// funding again each time an observable value `isOn` reads changes.
    func observeFundingOverride(_ isOn: @escaping () -> Bool) {
        treatsAsFunded = isOn
        trackFundingOverride()
    }

    /// The app came to the foreground: the prompt may present over the restored screen, and push
    /// asks held after a completed prompt are released.
    func appDidBecomeActive() {
        isAwaitingForegroundAfterPrompt = false
        isForegroundArmed = true
        if isRecordUnread {
            readRecord()
            replayBalanceSeenUnread()
        }
        retryUnsavedRecord()
        evaluate()
        Task { [holds] in await holds.appDidBecomeActive() }
    }

    /// A processing screen or a settling payment is showing; the prompt waits until it ends.
    func beginSettling() {
        settlingHolds += 1
        surface.isSettling = true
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
    /// unread, so nothing is migrated, written or latched until a later read succeeds.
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

    /// Checks the balance seen while the record or the holds were unreadable, once both have read.
    private func replayBalanceSeenUnread() {
        guard !isRecordUnread, !holds.isUnread else { return }
        if isFundedSeenUnread {
            isFundedSeenUnread = false
            latch(AccessKeyBackupPolicy.funded(record, holdsBalance: true, inDirectPayment: false))
        }
        if let seen = balanceSeenUnread {
            balanceSeenUnread = nil
            balanceDidChange(holdsBalance: seen)
        }
    }

    /// An end-of-hold check found the account funded.
    private func latchFunded() {
        // The holds are deleted after this; an unread record latches the finding once it reads.
        if isRecordUnread { isFundedSeenUnread = true }
        latch(AccessKeyBackupPolicy.funded(record, holdsBalance: true, inDirectPayment: false))
    }

    private func latch(_ updated: AccessKeyBackupRecord?) {
        guard updated != record, let updated else { return }
        record = updated
        save(updated)
        evaluate()
    }

    private func trackFundingOverride() {
        withObservationTracking {
            _ = treatsAsFunded()
        } onChange: {
            // Runs before the change lands; the check reads the new value on the main actor.
            Task { @MainActor [weak self] in
                guard let self else { return }
                latch(AccessKeyBackupPolicy.funded(record, holdsBalance: treatsAsFunded(), inDirectPayment: holds.isHolding))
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

    private func evaluate() {
        guard !isPresenting else { return }
        // A foreground only counts for a prompt already owed; money that arrives later waits for
        // the Groups root (row 2). The arm survives a settling payment or an open sheet.
        if record != .requiredFunded {
            isForegroundArmed = false
        }
        if AccessKeyBackupPolicy.shouldPresent(isEligible: isEligible, isForegroundArmed: isForegroundArmed, surface: surface) {
            isPresenting = true
        }
    }
}
