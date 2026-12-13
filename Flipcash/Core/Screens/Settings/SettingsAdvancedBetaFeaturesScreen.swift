//
//  SettingsAdvancedBetaFeaturesScreen.swift
//  Flipcash
//
//  Created by Raul Riera on 2026-06-18.
//

import SwiftUI
import FlipcashUI
import FlipcashCore

private let logger = Logger(label: "flipcash.betaflags")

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

    @State private var isConfirmingUnlinkEmail: Bool = false
    @State private var isConfirmingUnlinkPhone: Bool = false
    @State private var unlinkAlertTitle: String?
    @State private var unlinkAlertMessage: String?
    @State private var isShowingUnlinkAlert: Bool = false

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
                            isConfirmingUnlinkEmail = true
                        }
                        unlinkRow(title: "Unlink Phone", isDisabled: session.profile?.phone == nil) {
                            isConfirmingUnlinkPhone = true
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
        .alert(
            "Unlink Email?",
            isPresented: $isConfirmingUnlinkEmail
        ) {
            Button("Unlink Email", role: .destructive) {
                Task { await unlinkEmail() }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This will unlink the email from your account.")
        }
        .alert(
            "Unlink Phone?",
            isPresented: $isConfirmingUnlinkPhone
        ) {
            Button("Unlink Phone", role: .destructive) {
                Task { await unlinkPhone() }
            }
            Button("Cancel", role: .cancel) { }
        } message: {
            Text("This will unlink the phone from your account.")
        }
        .alert(
            unlinkAlertTitle ?? "",
            isPresented: $isShowingUnlinkAlert,
            presenting: unlinkAlertMessage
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

    private func unlinkEmail() async {
        guard let email = session.profile?.email else {
            logger.warning("Unlink email invoked but profile has no email")
            return
        }

        do {
            try await container.flipClient.unlinkEmail(email: email, owner: session.ownerKeyPair)
            try? await session.updateProfile()
        } catch {
            showUnlinkAlert(title: "Unlink Failed", message: "\(error)")
        }
    }

    private func unlinkPhone() async {
        guard let phone = session.profile?.phone else {
            logger.warning("Unlink phone invoked but profile has no phone")
            return
        }

        do {
            try await container.flipClient.unlinkPhone(phone: phone.e164, owner: session.ownerKeyPair)
            try? await session.updateProfile()
        } catch {
            showUnlinkAlert(title: "Unlink Failed", message: "\(error)")
        }
    }

    private func showUnlinkAlert(title: String, message: String) {
        unlinkAlertTitle = title
        unlinkAlertMessage = message
        isShowingUnlinkAlert = true
    }
}
