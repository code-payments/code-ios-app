//
//  SettingsPrivacyScreen.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// A row on the Privacy page.
enum SettingsPrivacyRow: Hashable, CaseIterable {
    case blockedPeople
    case trustedWebsites

    /// The rows shown, in order; Trusted Websites only exempts hosts from the external-link
    /// warning, so it hides while that warning is off.
    static func visible(linkConfirmationEnabled: Bool) -> [Self] {
        allCases.filter { row in
            switch row {
            case .blockedPeople:   true
            case .trustedWebsites: linkConfirmationEnabled
            }
        }
    }

    /// The trailing count for `count`: nothing until it has loaded, then the number, zero included.
    static func countText(_ count: Int?) -> String? {
        count.map { String($0) }
    }
}

/// The Privacy page: Blocked People and Trusted Websites, each with its count (node 15539:1446).
struct SettingsPrivacyScreen: View {

    @Environment(AppRouter.self) private var router
    @Environment(BlocklistController.self) private var blocklistController
    @Environment(TrustedWebsites.self) private var trustedWebsites

    @State private var hasLoadedBlocked = false

    var body: some View {
        Background(color: .backgroundMain) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    let rows = SettingsPrivacyRow.visible(linkConfirmationEnabled: ExternalLinkOpener.confirmationEnabled)
                    ForEach(rows, id: \.self) { row in
                        privacyRow(row, showsDivider: row != rows.last)
                    }
                }
                .padding(.bottom, ListRowMetrics.sectionTop)
            }
        }
        .navigationTitle(ProfileSettingsCopy.Page.privacy)
        .toolbarTitleDisplayMode(.inline)
        .task {
            await blocklistController.refresh()
            // A failed refresh keeps the cached list, which may be stale, so the count stays hidden.
            hasLoadedBlocked = blocklistController.hasRefreshed
        }
    }

    @ViewBuilder
    private func privacyRow(_ row: SettingsPrivacyRow, showsDivider: Bool) -> some View {
        switch row {
        case .blockedPeople:
            countRow(
                ProfileSettingsCopy.Settings.blockedPeople,
                count: hasLoadedBlocked ? blocklistController.blockedUsers.count : nil,
                showsDivider: showsDivider
            ) {
                router.push(.blockedUsers)
            }
            .accessibilityIdentifier("settings-blocked-row")
        case .trustedWebsites:
            countRow("Trusted Websites", count: trustedWebsites.entries.count, showsDivider: showsDivider) {
                router.push(.trustedWebsites)
            }
            .accessibilityIdentifier("settings-trusted-websites-row")
        }
    }

    private func countRow(
        _ title: String,
        count: Int?,
        showsDivider: Bool,
        action: @escaping () -> Void
    ) -> some View {
        ListRow(title, showsDivider: showsDivider, action: action) {
            EmptyView()
        } trailing: {
            HStack(spacing: 8) {
                if let text = SettingsPrivacyRow.countText(count) {
                    Text(text)
                        .font(.appTextMedium)
                        .foregroundStyle(Color.textSecondary)
                }
                ListRowChevron()
            }
        }
        .rowPressHighlight(.inline())
    }
}
