//
//  NotificationsOffCard.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI

/// The "Notifications are off" card, shown on its cadence as the chat list's first row, above
/// the search field's slot (spec B4).
///
/// The cadence runs in `NotificationsOffCardDriver`, on a view that stays mounted: the card's row
/// is removed while select mode is on, while a search shows results, and whenever the cadence
/// hides it, so its own observers would stop with it.
struct NotificationsOffCard: View {

    let model: NotificationsCardModel

    @Environment(\.openURL) private var openURL

    var body: some View {
        WarningCard(
            title: "Notifications are off",
            subtitle: "Tap to turn them on",
            action: openNotificationSettings,
            dismiss: model.dismiss
        )
    }

    private func openNotificationSettings() {
        guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
        openURL(url)
    }
}

/// Keeps `isVisible` in step with the notifications card's cadence for `model`.
struct NotificationsOffCardDriver: ViewModifier {

    let model: NotificationsCardModel
    @Binding var isVisible: Bool

    @Environment(PushController.self) private var pushController
    @Environment(AccessKeyBackupCoordinator.self) private var accessKeyBackup
    @Environment(BetaFlags.self) private var betaFlags
    @Environment(\.scenePhase) private var scenePhase

    // The status arrives asynchronously after launch; until then the card appears without motion.
    @State private var hasKnownStatus = false

    private var cadence: NotificationsCardCadence {
        betaFlags.hasEnabled(.shortNotificationsCardCadence) ? .debug : .standard
    }

    func body(content: Content) -> some View {
        let status = pushController.authorizationStatus
        let visible = model.isVisible(status: status, allowsPushAsk: accessKeyBackup.allowsNotificationsCard, cadence: cadence)
        let dueDate = model.dueDate(cadence: cadence)

        content
            .onChange(of: status, initial: true) { _, status in
                if status != .notDetermined { hasKnownStatus = true }
                model.observe(status)
            }
            .onChange(of: visible, initial: true) { _, visible in
                withAnimation(hasKnownStatus ? (visible ? Self.entrance : Self.exit) : nil) {
                    isVisible = visible
                }
            }
            .onChange(of: scenePhase) { _, phase in
                if phase == .active { model.refresh() }
            }
            // Wakes at the due date, so the card appears without a relaunch.
            .task(id: dueDate) {
                guard let dueDate else { return }
                let wait = dueDate.timeIntervalSinceNow
                if wait > 0 {
                    try? await Task.sleep(for: .seconds(wait))
                    guard !Task.isCancelled else { return }
                }
                model.refresh()
            }
    }

    /// Bounce 0, because the search field and the rows below move with the card.
    private static let entrance: Animation = .spring(duration: 0.3, bounce: 0)
    /// About 25% quicker than the entrance, as an exit is.
    private static let exit: Animation = .spring(duration: 0.22, bounce: 0)
}
