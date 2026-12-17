//
//  SettingsHelpScreen.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// A row on the Help page.
enum SettingsHelpRow: Hashable, CaseIterable, Identifiable {
    case contactSupport
    case shareAppLogs
    case termsOfService
    case privacyPolicy

    /// The first group: getting help.
    static let support: [Self] = [.contactSupport, .shareAppLogs]

    /// The second group: the legal pages.
    static let legal: [Self] = [.termsOfService, .privacyPolicy]

    var id: Self { self }

    var title: String {
        switch self {
        case .contactSupport: ProfileSettingsCopy.Settings.contactSupport
        case .shareAppLogs:   ProfileSettingsCopy.Settings.shareAppLogs
        case .termsOfService: ProfileSettingsCopy.Settings.termsOfService
        case .privacyPolicy:  ProfileSettingsCopy.Settings.privacyPolicy
        }
    }

    /// The page a legal row opens in the in-app browser: the intro screen's Terms and Privacy URLs.
    var legalURL: URL? {
        switch self {
        case .termsOfService:                .termsOfService
        case .privacyPolicy:                 .privacyPolicy
        case .contactSupport, .shareAppLogs: nil
        }
    }
}

/// The Help page: Contact Support and Share App Logs, then Terms of Service and Privacy Policy
/// (node 15539:1638).
struct SettingsHelpScreen: View {

    @Environment(ToastController.self) private var toasts
    @Environment(\.openURL) private var openURL

    @State private var dialogItem: DialogItem?
    @State private var legalPage: SettingsHelpRow?
    @State private var isExportingLogs = false

    var body: some View {
        SettingsHelpContent(isExportingLogs: isExportingLogs) { row in
            select(row)
        }
        .navigationTitle(ProfileSettingsCopy.Page.help)
        .toolbarTitleDisplayMode(.inline)
        .dialog(item: $dialogItem)
        .sheet(item: $legalPage) { row in
            if let url = row.legalURL {
                SafariView(url: url, entersReaderIfAvailable: false)
            }
        }
    }

    private func select(_ row: SettingsHelpRow) {
        switch row {
        case .contactSupport:
            SupportContact.start(
                open: { url, completion in openURL(url, completion: completion) },
                onFallback: {
                    dialogItem = SupportContact.fallbackTray(pasteboard: .general, onCopied: showCopied)
                }
            )
        case .shareAppLogs:
            shareLogs()
        case .termsOfService, .privacyPolicy:
            legalPage = row
        }
    }

    private func showCopied() {
        toasts.show(.init("Copied", systemImage: "checkmark.circle.fill", duration: .seconds(2)))
    }

    /// Exports the logs, then opens the share sheet with them; the same export Application Logs
    /// shares from Advanced.
    private func shareLogs() {
        guard !isExportingLogs else { return }
        isExportingLogs = true
        Task {
            defer { isExportingLogs = false }
            guard let logs = try? await LogStore.shared.exportLogs() else { return }
            ShareSheet.present(activityItems: [logs]) { _ in }
        }
    }
}

// MARK: - Content -

/// The Help rows drawn from plain values, so a preview can show them without the app's services.
struct SettingsHelpContent: View {

    /// Whether the logs are being exported for Share App Logs, which shows progress in its row.
    let isExportingLogs: Bool
    let onSelect: (SettingsHelpRow) -> Void

    var body: some View {
        Background(color: .backgroundMain) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    group(SettingsHelpRow.support)

                    group(SettingsHelpRow.legal)
                        .padding(.top, ListRowMetrics.sectionTop)
                }
                .padding(.bottom, ListRowMetrics.sectionTop)
            }
        }
    }

    private func group(_ rows: [SettingsHelpRow]) -> some View {
        VStack(spacing: 0) {
            ForEach(rows) { row in
                ListRow(
                    row.title,
                    showsDivider: row != rows.last,
                    action: { onSelect(row) },
                    leading: { EmptyView() },
                    trailing: {
                        if row == .shareAppLogs && isExportingLogs {
                            ProgressView()
                        } else {
                            ListRowChevron()
                        }
                    }
                )
                .rowPressHighlight(.inline())
                .disabled(row == .shareAppLogs && isExportingLogs)
                .accessibilityIdentifier("settings-help-\(row)")
            }
        }
    }
}

// MARK: - Previews -

#Preview("Help") {
    NavigationStack {
        SettingsHelpContent(isExportingLogs: false) { _ in }
            .navigationTitle(ProfileSettingsCopy.Page.help)
            .toolbarTitleDisplayMode(.inline)
    }
}

#Preview("Exporting logs") {
    NavigationStack {
        SettingsHelpContent(isExportingLogs: true) { _ in }
            .navigationTitle(ProfileSettingsCopy.Page.help)
            .toolbarTitleDisplayMode(.inline)
    }
}
