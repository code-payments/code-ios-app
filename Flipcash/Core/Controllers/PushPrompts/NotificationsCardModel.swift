//
//  NotificationsCardModel.swift
//  Flipcash
//

import Foundation
import UserNotifications

/// The "Notifications are off" card's per-install cadence state (spec B4).
///
/// Visibility is read against `evaluatedAt`, not the wall clock, so the view re-renders exactly
/// when the model moves it: on a status change, a dismissal, a foreground, or the due date.
@Observable
final class NotificationsCardModel {

    /// The first time the app observed notifications off.
    private(set) var deniedAt: Date?
    /// The last time the card was dismissed with its X.
    private(set) var dismissedAt: Date?
    /// The moment visibility was last evaluated.
    private(set) var evaluatedAt: Date

    private let defaults: UserDefaults
    private let now: () -> Date

    /// A model reading and writing its dates in `defaults`, with `now` as its clock.
    init(defaults: UserDefaults = .standard, now: @escaping () -> Date = { Date() }) {
        self.defaults = defaults
        self.now = now
        self.deniedAt = defaults.object(forKey: DefaultsKey.pushDeniedAt.rawValue) as? Date
        self.dismissedAt = defaults.object(forKey: DefaultsKey.pushBarDismissedAt.rawValue) as? Date
        self.evaluatedAt = now()
    }

    /// Records the first observed denial and re-evaluates.
    func observe(_ status: UNAuthorizationStatus) {
        let recorded = NotificationsCardCadence.recordingDenial(deniedAt, status: status, now: now())
        if recorded != deniedAt {
            deniedAt = recorded
            defaults.set(recorded, forKey: DefaultsKey.pushDeniedAt.rawValue)
        }
        refresh()
    }

    /// Whether the card shows for `status` under `cadence`, as of the last evaluation.
    func isVisible(status: UNAuthorizationStatus, allowsPushAsk: Bool, cadence: NotificationsCardCadence) -> Bool {
        cadence.isVisible(
            isDenied: status == .denied,
            deniedAt: deniedAt,
            dismissedAt: dismissedAt,
            allowsPushAsk: allowsPushAsk,
            now: evaluatedAt
        )
    }

    /// The next moment the card may show under `cadence`, or `nil` before any denial is observed.
    func dueDate(cadence: NotificationsCardCadence) -> Date? {
        deniedAt.map { cadence.dueDate(deniedAt: $0, dismissedAt: dismissedAt) }
    }

    /// Hides the card and records the dismissal, which starts the next wait.
    func dismiss() {
        let dismissed = now()
        dismissedAt = dismissed
        defaults.set(dismissed, forKey: DefaultsKey.pushBarDismissedAt.rawValue)
        refresh()
    }

    /// Re-evaluates visibility against the current time.
    func refresh() {
        evaluatedAt = now()
    }
}
