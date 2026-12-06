//
//  AccessKeyBackupCoordinator.swift
//  Flipcash
//

import Foundation
import FlipcashCore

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

    @ObservationIgnored private var directPaymentHolds = 0
    @ObservationIgnored private var directPaymentTailEnd: Date?
    @ObservationIgnored private var directPaymentTailCheck: Task<Void, Never>?
    @ObservationIgnored private var lastHoldsBalance = false
    /// The signed-in account the record belongs to.
    @ObservationIgnored let owner: PublicKey
    @ObservationIgnored private let store: any AccessKeyBackupStoring
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleep: (TimeInterval) async -> Void

    /// Runs as the prompt leaves after success, to land the user on the Groups tab root (A6 step 3).
    @ObservationIgnored var onPromptFinished: () -> Void = {}

    /// How long after a direct Apple Pay payment ends its balance refreshes still don't count.
    static let directPaymentTail: TimeInterval = 10

    /// Loads the account's record and runs the one-time upgrade migration (A1).
    init(
        owner: PublicKey,
        store: any AccessKeyBackupStoring = KeychainAccessKeyBackupStore(),
        startedInGroupMoney: Bool,
        now: @escaping () -> Date = Date.init,
        sleep: @escaping (TimeInterval) async -> Void = { try? await Task.sleep(for: .seconds($0)) }
    ) {
        self.owner = owner
        self.store = store
        self.now = now
        self.sleep = sleep

        let stored = store.record(for: owner)
        let migrated = AccessKeyBackupPolicy.migrated(stored, startedInGroupMoney: startedInGroupMoney)
        if let migrated, migrated != stored {
            store.setRecord(migrated, for: owner)
        }
        record = migrated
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

    /// Latches funding from a balance update, outside a direct Apple Pay payment.
    func balanceDidChange(holdsBalance: Bool) {
        lastHoldsBalance = holdsBalance
        let updated = AccessKeyBackupPolicy.funded(record, holdsBalance: holdsBalance, inDirectPayment: isInDirectPayment)
        guard updated != record, let updated else { return }
        store.setRecord(updated, for: owner)
        record = updated
        evaluate()
    }

    /// The app came to the foreground: the prompt may present over the restored screen, and push
    /// asks held after a completed prompt are released.
    func appDidBecomeActive() {
        isAwaitingForegroundAfterPrompt = false
        isForegroundArmed = true
        evaluate()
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

    /// A direct Apple Pay request payment started; its balance passes through without counting.
    func beginDirectPayment() {
        directPaymentHolds += 1
        directPaymentTailCheck?.cancel()
        directPaymentTailCheck = nil
    }

    /// Ends a hold from ``beginDirectPayment()``, which keeps suppressing for ``directPaymentTail``;
    /// when the last tail ends, the latest balance is checked again.
    func endDirectPayment() {
        directPaymentHolds = max(0, directPaymentHolds - 1)
        directPaymentTailEnd = now().addingTimeInterval(Self.directPaymentTail)
        directPaymentTailCheck?.cancel()
        directPaymentTailCheck = nil
        guard directPaymentHolds == 0 else { return }
        directPaymentTailCheck = Task { [weak self, sleep] in
            await sleep(Self.directPaymentTail)
            guard !Task.isCancelled else { return }
            self?.directPaymentTailDidEnd()
        }
    }

    /// Money that arrived during the payment and is still held counts once the tail ends.
    private func directPaymentTailDidEnd() {
        guard directPaymentHolds == 0 else { return }
        directPaymentTailCheck = nil
        directPaymentTailEnd = nil
        balanceDidChange(holdsBalance: lastHoldsBalance)
    }

    /// The Access Key was backed up; the flag is written at once so a kill during the success
    /// state does not lose it.
    func recordBackup(method: AccessKeyBackupMethod) {
        guard record?.needsBackup == true else { return }
        store.setRecord(.backedUp, for: owner)
        record = .backedUp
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

    private var isInDirectPayment: Bool {
        if directPaymentHolds > 0 { return true }
        guard let directPaymentTailEnd else { return false }
        return now() < directPaymentTailEnd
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
