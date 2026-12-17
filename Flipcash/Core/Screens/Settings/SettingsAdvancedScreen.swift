//
//  SettingsAdvancedScreen.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// A row in the Advanced page's Developer section.
enum SettingsAdvancedDeveloperRow: Hashable, CaseIterable {
    case developerFlags
    case contracts
    case unlinkEmail
    case unlinkPhone

    /// The rows shown, in order. Developer Flags stays reachable wherever Beta Features held
    /// something beyond the public flags: an unlocked device, a staff account, or a debug build.
    /// The rest need the unlock.
    static func visible(accessGranted: Bool, hasStaffFlags: Bool, isDebugBuild: Bool) -> [Self] {
        allCases.filter { row in
            switch row {
            case .developerFlags:
                accessGranted || hasStaffFlags || isDebugBuild
            case .contracts, .unlinkEmail, .unlinkPhone:
                accessGranted
            }
        }
    }

    /// True in a debug build, which adds the Design and Prompts tools to Beta Features.
    static var isDebugBuild: Bool {
        #if DEBUG
        true
        #else
        false
        #endif
    }
}

/// The Advanced page: the chat cash bill toggle, Appearance, Application Logs, the currency rows
/// behind their flag, and the Developer section once it has anything to show (nodes 15539:1733,
/// 15551:2812).
struct SettingsAdvancedScreen: View {

    @Environment(AppRouter.self) private var router
    @Environment(BetaFlags.self) private var betaFlags
    @Environment(Session.self) private var session
    @Environment(Container.self) private var container

    @State private var dialogItem: DialogItem?
    @State private var isShowingAppearance = false
    @State private var unlinkFailure: String?

    var body: some View {
        Background(color: .backgroundMain) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    SettingsAdvancedToggleRow(
                        title: BetaFlags.Option.chatCashBill.localizedTitle,
                        subtitle: BetaFlags.Option.chatCashBill.localizedDescription,
                        isOn: betaFlags.bindingFor(option: .chatCashBill)
                    )
                    .accessibilityIdentifier("settings-chat-cash-bill-row")

                    plainRow("Appearance") {
                        isShowingAppearance = true
                    }
                    .accessibilityIdentifier("settings-appearance-row")

                    plainRow("Application Logs", showsDivider: !showsCurrencies) {
                        router.push(.settingsApplicationLogs)
                    }

                    if showsCurrencies {
                        ForEach(CurrencyShortcut.allCases, id: \.self) { row in
                            plainRow(LocalizedStringKey(row.title), showsDivider: row != CurrencyShortcut.allCases.last) {
                                row.open(using: router)
                            }
                            .accessibilityIdentifier(row.settingsRowAccessibilityIdentifier)
                        }
                    }

                    let developerRows = SettingsAdvancedDeveloperRow.visible(
                        accessGranted: betaFlags.accessGranted,
                        hasStaffFlags: !BetaFlags.developerOptions(
                            isStaff: betaFlags.staffStanding(of: session),
                            accessGranted: false
                        ).isEmpty,
                        isDebugBuild: SettingsAdvancedDeveloperRow.isDebugBuild
                    )
                    if !developerRows.isEmpty {
                        ListSectionTitle(LocalizedStringKey(ProfileSettingsCopy.Settings.developerSection))
                        ForEach(developerRows, id: \.self) { row in
                            developerRow(row, showsDivider: row != developerRows.last)
                        }
                    }
                }
                .padding(.bottom, ListRowMetrics.sectionTop)
            }
        }
        .navigationTitle(ProfileSettingsCopy.Page.advanced)
        .toolbarTitleDisplayMode(.inline)
        .dialog(item: $dialogItem)
        .tray(isPresented: $isShowingAppearance) {
            AppearanceTray()
        }
        .alert(
            "Unlink Failed",
            isPresented: Binding(get: { unlinkFailure != nil }, set: { if !$0 { unlinkFailure = nil } }),
            presenting: unlinkFailure
        ) { _ in
            Button("OK", role: .cancel) { }
        } message: { message in
            Text(message)
        }
    }

    private var showsCurrencies: Bool {
        betaFlags.hasEnabled(.currencySettingsRows)
    }

    // MARK: - Rows -

    @ViewBuilder
    private func developerRow(_ row: SettingsAdvancedDeveloperRow, showsDivider: Bool) -> some View {
        switch row {
        case .developerFlags:
            plainRow(LocalizedStringKey(ProfileSettingsCopy.Settings.developerFlags), showsDivider: showsDivider) {
                router.push(.settingsAdvancedBetaFeatures)
            }
            .accessibilityIdentifier("settings-developer-flags-row")
        case .contracts:
            plainRow("Contracts", showsDivider: showsDivider) {
                router.push(.settingsAdvancedBetaFeatures)
            }
            .accessibilityIdentifier("settings-contracts-row")
        case .unlinkEmail:
            plainRow(LocalizedStringKey(ProfileSettingsCopy.Tray.unlinkEmailAction), showsChevron: false, showsDivider: showsDivider, isEnabled: session.profile?.email != nil) {
                dialogItem = SettingsConfirmationTray.unlinkEmail { unlink(.email) }
            }
            .accessibilityIdentifier("settings-unlink-email-row")
        case .unlinkPhone:
            plainRow(LocalizedStringKey(ProfileSettingsCopy.Tray.unlinkPhoneAction), showsChevron: false, showsDivider: showsDivider, isEnabled: session.profile?.phone != nil) {
                dialogItem = SettingsConfirmationTray.unlinkPhone { unlink(.phone) }
            }
            .accessibilityIdentifier("settings-unlink-phone-row")
        }
    }

    private func plainRow(
        _ title: LocalizedStringKey,
        showsChevron: Bool = true,
        showsDivider: Bool = true,
        isEnabled: Bool = true,
        action: @escaping () -> Void
    ) -> some View {
        ListRow(title, showsDivider: showsDivider, action: action) {
            EmptyView()
        } trailing: {
            if showsChevron {
                ListRowChevron()
            }
        }
        .disabled(!isEnabled)
        .rowPressHighlight(.inline(), isEnabled: isEnabled)
    }

    // MARK: - Actions -

    private func unlink(_ target: SettingsAdvancedUnlink.Target) {
        Task {
            unlinkFailure = await SettingsAdvancedUnlink.unlink(target, session: session, container: container)
        }
    }
}

/// A settings toggle on the list row's metrics (node 15551:2817): title, a subtitle that wraps,
/// and the success-tinted switch, with the row divider inset from the text.
private struct SettingsAdvancedToggleRow: View {

    let title: String
    let subtitle: String
    @Binding var isOn: Bool

    @Environment(\.displayScale) private var displayScale

    var body: some View {
        Toggle(isOn: $isOn) {
            VStack(alignment: .leading, spacing: ListRowMetrics.subtitleGap) {
                Text(title)
                    .font(.default(size: 16, weight: .medium))
                    .foregroundStyle(Color.textMain)
                Text(subtitle)
                    .font(.appTextSmall)
                    .foregroundStyle(Color.textSecondary)
                    .multilineTextAlignment(.leading)
                    .fixedSize(horizontal: false, vertical: true)
            }
        }
        .tint(.success)
        .padding(.vertical, ListRowMetrics.verticalPadding)
        .padding(.trailing, ListRowMetrics.margin)
        .frame(minHeight: ListRowMetrics.minHeight)
        .overlay(alignment: .bottom) {
            Rectangle()
                .fill(Color.rowSeparator)
                .frame(height: 1 / displayScale)
                .padding(.trailing, ListRowMetrics.dividerTrailingInset)
        }
        .padding(.leading, ListRowMetrics.margin)
    }
}
