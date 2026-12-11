//
//  PushPromptPolicy.swift
//  Flipcash
//

import Foundation
import UserNotifications

/// The priority rule between the Access Key prompt and every push ask (spec B5).
nonisolated enum PushAskGate {

    /// Whether a push ask may fire: never while the Access Key prompt is pending or showing, and
    /// not again until the app next comes to the foreground after it completes.
    static func allows(isBackupPromptPending: Bool, isAwaitingForegroundAfterPrompt: Bool) -> Bool {
        !isBackupPromptPending && !isAwaitingForegroundAfterPrompt
    }

    /// Whether the notifications card may show: never while the Access Key prompt is pending or
    /// showing. The wait for the next foreground applies to push asks only.
    static func allowsNotificationsCard(isBackupPromptPending: Bool) -> Bool {
        !isBackupPromptPending
    }

    /// Whether the Add Money processing screen may ask (spec B2): not while the account owes a
    /// backup, since this deposit is what makes the prompt due.
    static func allowsAddMoneyAsk(owesBackup: Bool, allowsPushAsk: Bool) -> Bool {
        allowsPushAsk && !owesBackup
    }
}

/// When the "Notifications are off" card may show (spec B4).
nonisolated struct NotificationsCardCadence: Equatable, Sendable {

    /// The wait after the first observed denial.
    let afterDenial: TimeInterval
    /// The wait after each dismissal.
    let afterDismissal: TimeInterval

    /// Release cadence: 3 days after denial, 7 days after each dismissal.
    static let standard = NotificationsCardCadence(afterDenial: 3 * 86_400, afterDismissal: 7 * 86_400)
    /// The debug flag's cadence: 3 minutes and 7 minutes.
    static let debug = NotificationsCardCadence(afterDenial: 3 * 60, afterDismissal: 7 * 60)

    /// The earliest moment the card may show for a denial first observed at `deniedAt` and a last
    /// dismissal at `dismissedAt`.
    func dueDate(deniedAt: Date, dismissedAt: Date?) -> Date {
        let afterDenialDue = deniedAt.addingTimeInterval(afterDenial)
        guard let dismissedAt else { return afterDenialDue }
        return max(afterDenialDue, dismissedAt.addingTimeInterval(afterDismissal))
    }

    /// Whether the card shows at `now`: notifications denied, push asks allowed, and the cadence due.
    func isVisible(isDenied: Bool, deniedAt: Date?, dismissedAt: Date?, allowsPushAsk: Bool, now: Date) -> Bool {
        guard isDenied, allowsPushAsk, let deniedAt else { return false }
        return dueDate(deniedAt: deniedAt, dismissedAt: dismissedAt) <= now
    }

    /// The denial time to store after observing `status`: the first observed denial is kept.
    static func recordingDenial(_ stored: Date?, status: UNAuthorizationStatus, now: Date) -> Date? {
        guard stored == nil, status == .denied else { return stored }
        return now
    }
}

/// The one-time push ask after the first message the server accepts (spec B3).
///
/// Its dependencies are injected so the decision can be tested without a real permission prompt.
/// One instance serves the session, so only one decision runs at a time.
final class FirstMessagePushAsk {

    /// Per-install key for `firstMessagePushAskDone`.
    static let doneKey = DefaultsKey.firstMessagePushAskDone.rawValue

    private let defaults: UserDefaults
    private let status: () async -> UNAuthorizationStatus
    private let authorize: () async throws -> Bool
    private var isInFlight = false

    /// Creates the ask over its permission dependencies.
    init(
        defaults: UserDefaults = .standard,
        status: @escaping () async -> UNAuthorizationStatus = { await PushController.fetchStatus().authorizationStatus },
        authorize: @escaping () async throws -> Bool = { try await PushController.authorizeAndRegister() }
    ) {
        self.defaults = defaults
        self.status = status
        self.authorize = authorize
    }

    /// Whether the ask has already run on this install.
    var isDone: Bool { defaults.bool(forKey: Self.doneKey) }

    /// What a send accepted by the server does: nothing once done or while another send's decision
    /// runs, nothing while the Access Key prompt holds push asks (so the next send asks), otherwise
    /// the native prompt when the status is undetermined, then marks the ask done. After the status
    /// lookup it waits for `ready`, then reads the gate again. Returns whether the native prompt was
    /// requested.
    @discardableResult
    func messageAccepted(allowsPushAsk: () -> Bool, ready: () async -> Void = {}) async -> Bool {
        guard !isDone, !isInFlight, allowsPushAsk() else { return false }
        isInFlight = true
        defer { isInFlight = false }
        let status = await status()
        await ready()
        // The backup prompt can become due during the lookup; it wins, and the next send asks.
        guard allowsPushAsk() else { return false }
        defaults.set(true, forKey: Self.doneKey)
        guard status == .notDetermined else { return false }
        _ = try? await authorize()
        return true
    }
}
