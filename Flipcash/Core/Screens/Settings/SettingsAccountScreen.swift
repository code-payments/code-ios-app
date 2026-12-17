//
//  SettingsAccountScreen.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// A row on the Account page.
enum SettingsAccountRow: Hashable, CaseIterable {
    case accessKey
    case accountInfo
    case switchAccounts
    case logOut
    case deleteAccount

    /// The navigation rows, in order, for the given gates.
    static func navigation(canViewAccountInfo: Bool, canSwitchAccounts: Bool) -> [Self] {
        allCases.filter { row in
            switch row {
            case .accessKey:      true
            case .accountInfo:    canViewAccountInfo
            case .switchAccounts: canSwitchAccounts
            case .logOut, .deleteAccount: false
            }
        }
    }

    /// The rows that end the session, in order, below the navigation group.
    static let exits: [Self] = [.logOut, .deleteAccount]
}

/// The Account page: the Access Key, the gated account tools, then Log Out and Delete Account
/// (node 15539:1405).
struct SettingsAccountScreen: View {

    @Environment(AppRouter.self) private var router
    @Environment(BetaFlags.self) private var betaFlags
    @Environment(SessionAuthenticator.self) private var sessionAuthenticator
    @Environment(ContactSyncController.self) private var contactSyncController

    @State private var dialogItem: DialogItem?
    @State private var exit = SettingsAccountExit()
    @State private var accessKeyRoute = SettingsTrayRoute()

    var body: some View {
        Background(color: .backgroundMain) {
            ScrollView(showsIndicators: false) {
                VStack(alignment: .leading, spacing: 0) {
                    let rows = SettingsAccountRow.navigation(
                        canViewAccountInfo: betaFlags.canViewAccountInfo,
                        canSwitchAccounts: betaFlags.canSwitchAccounts
                    )
                    ForEach(rows, id: \.self) { row in
                        navigationRow(row, showsDivider: row != rows.last)
                    }

                    VStack(spacing: 0) {
                        ForEach(SettingsAccountRow.exits, id: \.self) { row in
                            exitRow(row)
                        }
                    }
                    .padding(.top, ListRowMetrics.sectionTop)
                }
                .padding(.bottom, ListRowMetrics.sectionTop)
            }
        }
        .navigationTitle(ProfileSettingsCopy.Page.account)
        .toolbarTitleDisplayMode(.inline)
        .dialog(item: $dialogItem)
    }

    // MARK: - Rows -

    @ViewBuilder
    private func navigationRow(_ row: SettingsAccountRow, showsDivider: Bool) -> some View {
        switch row {
        case .accessKey:
            chevronRow("Access Key", showsDivider: showsDivider) {
                dialogItem = SettingsConfirmationTray.viewAccessKey {
                    accessKeyRoute.run { router.push(.accessKey) }
                }
            }
        case .accountInfo:
            chevronRow("Account Info", showsDivider: showsDivider) {
                router.push(.accountInfo)
            }
            .accessibilityIdentifier("settings-account-info-row")
        case .switchAccounts:
            chevronRow("Switch Accounts", badge: .beta, showsDivider: showsDivider) {
                router.push(.settingsAccountSelection)
            }
            .accessibilityIdentifier("account-switch-accounts-row")
        case .logOut, .deleteAccount:
            EmptyView()
        }
    }

    @ViewBuilder
    private func exitRow(_ row: SettingsAccountRow) -> some View {
        switch row {
        case .logOut:
            ListRow("Log Out", action: {
                dialogItem = SettingsConfirmationTray.logOut { leave(.logOut) }
            }, leading: { EmptyView() }, trailing: { EmptyView() })
            .rowPressHighlight(.inline())
            .accessibilityIdentifier("settings-log-out-row")
        case .deleteAccount:
            ListRow("Delete Account", tone: .destructive, showsDivider: false, action: {
                dialogItem = SettingsConfirmationTray.deleteAccount { leave(.deleteAccount) }
            }, leading: { EmptyView() }, trailing: { EmptyView() })
            .rowPressHighlight(.inline())
            .accessibilityIdentifier("settings-delete-account-row")
        case .accessKey, .accountInfo, .switchAccounts:
            EmptyView()
        }
    }

    private func chevronRow(
        _ title: LocalizedStringKey,
        badge: Badge? = nil,
        showsDivider: Bool,
        action: @escaping () -> Void
    ) -> some View {
        ListRow(title, showsDivider: showsDivider, action: action) {
            EmptyView()
        } trailing: {
            HStack(spacing: 8) {
                if let badge {
                    badge
                }
                ListRowChevron()
            }
        }
        .rowPressHighlight(.inline())
    }

    // MARK: - Actions -

    private func leave(_ kind: SettingsAccountExit.Kind) {
        exit.run(kind, effects: .live(
            router: router,
            contactSyncController: contactSyncController,
            sessionAuthenticator: sessionAuthenticator
        ))
    }
}
