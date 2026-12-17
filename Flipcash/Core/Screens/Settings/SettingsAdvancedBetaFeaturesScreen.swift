//
//  SettingsAdvancedBetaFeaturesScreen.swift
//  Flipcash
//
//  Created by Raul Riera on 2026-06-18.
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// The single Beta Features screen, reached from Advanced.
///
/// Everyone sees the public-beta flags; unlocking developer access (ten taps on
/// the version footer) adds the developer flags and the account-unlink actions
/// that used to live on a separate Beta Flags screen. Staff on a device that is
/// not unlocked see the staff flags (``BetaFlags/Option/staffOptions``) alone.
struct SettingsAdvancedBetaFeaturesScreen: View {

    @Environment(BetaFlags.self) private var betaFlags
    @Environment(Session.self) private var session
    @Environment(Container.self) private var container
    @Environment(AccessKeyBackupCoordinator.self) private var accessKeyBackup
    @Environment(AppRouter.self) private var router

    @State private var dialogItem: DialogItem?
    @State private var unlinkFailure: String?

    private let publicOptions = BetaFlags.Option.allCases.filter { $0.availability == .publicBeta }

    private var developerOptions: [BetaFlags.Option] {
        BetaFlags.developerOptions(isStaff: betaFlags.staffStanding(of: session), accessGranted: betaFlags.accessGranted)
    }

    // MARK: - Body -

    var body: some View {
        Background(color: .backgroundMain) {
            if isEmpty {
                ContentUnavailableView {
                    Text("No Beta Features")
                        .font(.appTextLarge)
                        .foregroundStyle(Color.textMain)
                } description: {
                    Text("There are no beta features available right now.")
                        .font(.appTextMedium)
                        .foregroundStyle(Color.textSecondary)
                }
            } else {
                LazyTable(spacing: 0) {
                    #if DEBUG
                    SettingsSectionHeader("Design")
                    unlinkRow(title: "Design Playground", isDisabled: false) { router.push(.settingsDesignPlayground) }
                        .accessibilityIdentifier("design-playground")
                    SettingsSectionHeader("Prompts")
                    unlinkRow(title: "Reset Access Key Backup", isDisabled: false) { accessKeyBackup.resetForTesting() }
                        .accessibilityIdentifier("reset-access-key-backup")
                    // The card reads its dates at launch, so the reset shows after a relaunch.
                    unlinkRow(title: "Reset Push Prompts", isDisabled: false) { resetPushPrompts() }
                        .accessibilityIdentifier("reset-push-prompts")
                    #endif

                    ForEach(publicOptions) { option in
                        BetaFlagToggleRow(option: option, isOn: betaFlags.bindingFor(option: option))
                    }

                    if !developerOptions.isEmpty {
                        SettingsSectionHeader("Developer")

                        if betaFlags.accessGranted {
                            BetaFlagToggleRow(
                                title: BetaFlags.coinbaseTitle,
                                detail: BetaFlags.coinbaseDescription,
                                isOn: betaFlags.coinbaseBinding(serverHasCoinbase: session.userFlags?.hasCoinbase ?? false)
                            )
                            .accessibilityIdentifier("beta-flag-enable-coinbase")

                            if betaFlags.coinbaseOverride != nil {
                                unlinkRow(title: "Follow server", isDisabled: false) { betaFlags.clearCoinbaseOverride() }
                                    .accessibilityIdentifier("beta-flag-follow-server")
                            }
                        }

                        ForEach(developerOptions) { option in
                            BetaFlagToggleRow(option: option, isOn: betaFlags.bindingFor(option: option))
                        }
                    }

                    if betaFlags.accessGranted {
                        SettingsSectionHeader("Account")

                        unlinkRow(title: "Unlink Email", isDisabled: session.profile?.email == nil) {
                            dialogItem = SettingsConfirmationTray.unlinkEmail { unlink(.email) }
                        }
                        unlinkRow(title: "Unlink Phone", isDisabled: session.profile?.phone == nil) {
                            dialogItem = SettingsConfirmationTray.unlinkPhone { unlink(.phone) }
                        }

                        SettingsSectionHeader("Contracts")

                        ForEach(ContractInfo.all) { info in
                            ContractInfoRow(info: info)
                        }
                    }
                }
            }
        }
        .navigationTitle("Beta Features")
        .toolbarTitleDisplayMode(.inline)
        .dialog(item: $dialogItem)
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

    /// True only when there's nothing at all to show — no public flags, no developer
    /// access to reveal the rest, and so no Contracts section either.
    private var isEmpty: Bool {
        !betaFlags.hasVisibleOptions && !betaFlags.accessGranted && developerOptions.isEmpty
    }

    // MARK: - Subviews -

    private func unlinkRow(title: String, isDisabled: Bool, action: @escaping () -> Void) -> some View {
        RowPressButton(action: action) {
            HStack {
                Text(title)
                    .font(.appTextMedium)
                    .foregroundStyle(.textMain)
                    .padding([.top, .bottom], 10)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .vSeparator(color: .rowSeparator, position: .bottom)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        .disabled(isDisabled)
        .rowPressHighlight(.inline(), isEnabled: !isDisabled)
    }

    // MARK: - Actions -

    #if DEBUG
    /// Clears the first-message ask and the notifications card's dates, as on a fresh install.
    private func resetPushPrompts() {
        let keys: [DefaultsKey] = [.firstMessagePushAskDone, .pushDeniedAt, .pushBarDismissedAt]
        for key in keys {
            UserDefaults.standard.removeObject(forKey: key.rawValue)
        }
    }
    #endif

    private func unlink(_ target: SettingsAdvancedUnlink.Target) {
        Task {
            unlinkFailure = await SettingsAdvancedUnlink.unlink(target, session: session, container: container)
        }
    }
}
