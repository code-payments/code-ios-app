//
//  NotificationsOffCard.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI

/// The "Notifications are off" card at the top of the chat list, shown on its cadence (spec B4).
struct NotificationsOffCard: View {

    @Environment(PushController.self) private var pushController
    @Environment(AccessKeyBackupCoordinator.self) private var accessKeyBackup
    @Environment(BetaFlags.self) private var betaFlags
    @Environment(\.openURL) private var openURL
    @Environment(\.scenePhase) private var scenePhase

    @State private var model = NotificationsCardModel()

    private var cadence: NotificationsCardCadence {
        betaFlags.hasEnabled(.shortNotificationsCardCadence) ? .debug : .standard
    }

    var body: some View {
        let status = pushController.authorizationStatus
        let isVisible = model.isVisible(status: status, allowsPushAsk: accessKeyBackup.allowsPushAsk, cadence: cadence)
        let dueDate = model.dueDate(cadence: cadence)

        // A ZStack rather than a Group, so the modifiers below run while the card is hidden.
        ZStack {
            if isVisible {
                WarningCard(
                    title: "Notifications are off",
                    subtitle: "Tap to turn them on",
                    action: openNotificationSettings,
                    dismiss: model.dismiss
                )
                .padding(.horizontal, 20)
                .padding(.vertical, 8)
                .transition(.opacity)
            }
        }
        .animation(.spring(duration: 0.3, bounce: 0), value: isVisible)
        .onChange(of: status, initial: true) { _, status in
            model.observe(status)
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

    private func openNotificationSettings() {
        guard let url = URL(string: UIApplication.openNotificationSettingsURLString) else { return }
        openURL(url)
    }
}
