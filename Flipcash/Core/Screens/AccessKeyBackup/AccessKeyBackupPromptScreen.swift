//
//  AccessKeyBackupPromptScreen.swift
//  Flipcash
//

import SwiftUI
import Photos
import FlipcashUI
import FlipcashCore

/// The blocking Access Key backup prompt the root container covers the app with (spec A3–A6a).
struct AccessKeyBackupPromptScreen: View {

    @Environment(\.scenePhase) private var scenePhase

    @State private var model: AccessKeyBackupPromptModel

    private let mnemonic: MnemonicPhrase
    private let coordinator: AccessKeyBackupCoordinator

    /// Creates the prompt for `mnemonic`, reporting the backup to `coordinator`.
    init(mnemonic: MnemonicPhrase, coordinator: AccessKeyBackupCoordinator) {
        self.mnemonic = mnemonic
        self.coordinator = coordinator
        _model = State(initialValue: AccessKeyBackupPromptModel(dependencies: .live(
            mnemonic: mnemonic,
            coordinator: coordinator
        )))
    }

    var body: some View {
        NavigationStack {
            Background(color: .backgroundMain) {
                VStack(spacing: 0) {
                    Spacer()

                    VStack(alignment: .center, spacing: 30) {
                        accessKey

                        VStack(spacing: 12) {
                            Text("Your Access Key is the only way to recover your account and money. Please keep it private and safe.")
                                .font(.appTextSmall)
                                .foregroundStyle(.textMain)

                            Text("You can also take a screenshot of this screen to continue.")
                                .font(.appTextCaption)
                                .foregroundStyle(.textSecondary)
                        }
                        .multilineTextAlignment(.center)
                        .padding(.horizontal, 20)
                    }
                    .padding(.bottom, 40)

                    Spacer()

                    VStack(spacing: Metrics.buttonGap) {
                        Button {
                            Task { await model.saveTapped() }
                        } label: {
                            ButtonStateLabel("Save Access Key to Photos", state: model.buttonState)
                        }
                        .buttonStyle(.filled)
                        .disabled(!model.buttonState.isNormal)

                        screenshotLink
                    }
                }
                .ignoresSafeArea(.keyboard)
                .foregroundStyle(.textMain)
                .padding([.horizontal, .top], 20)
                .bottomEdgePaddingUnderTextLink()
                .navigationTitle("Save Your Access Key")
                .toolbarTitleDisplayMode(.inline)
            }
        }
        .interactiveDismissDisabled()
        .dialog(item: $model.dialogItem)
        .onReceive(NotificationCenter.default.publisher(for: UIApplication.userDidTakeScreenshotNotification)) { _ in
            Task { await model.screenshotTaken() }
        }
        // `initial` covers the cold launch iOS forces when the Photos setting changes.
        .onChange(of: scenePhase, initial: true) { _, phase in
            model.scenePhaseChanged(isActive: phase == .active)
            guard phase == .active else { return }
            Task { await model.appDidBecomeActive() }
        }
        .onAppear {
            coordinator.promptDidAppear()
        }
        .onDisappear {
            model.promptDisappeared()
        }
    }

    @ViewBuilder
    private var accessKey: some View {
        let card = AccessKey(mnemonic: mnemonic, url: .login(with: mnemonic))
        #if DEBUG
        // Simulators cannot take a screenshot that posts the notification; three taps stand in.
        card.onTapGesture(count: 3) {
            Task { await model.screenshotTaken() }
        }
        #else
        card
        #endif
    }

    /// The A6a link; while it's off it still holds its height at every text size, so Save doesn't
    /// move when it appears.
    private var screenshotLink: some View {
        Button("Took a Screenshot Instead?", action: model.screenshotLinkTapped)
            .buttonStyle(.textLink)
            .disabled(!model.buttonState.isNormal)
            .opacity(model.showsScreenshotLink ? 1 : 0)
            .allowsHitTesting(model.showsScreenshotLink)
            .accessibilityHidden(!model.showsScreenshotLink)
    }
}

// MARK: - Live dependencies -

extension AccessKeyBackupPromptModel.Dependencies {

    /// Photos and the coordinator, as the running app uses them.
    static func live(mnemonic: MnemonicPhrase, coordinator: AccessKeyBackupCoordinator) -> Self {
        let marker = AccessKeyRefusedTapMarker(owner: coordinator.owner)
        return Self(
            photosAccess: {
                PhotosAccess(PHPhotoLibrary.authorizationStatus(for: .addOnly))
            },
            requestPhotosAccess: {
                PhotosAccess(await PHPhotoLibrary.requestAuthorization(for: .addOnly))
            },
            writeImage: {
                #if DEBUG
                if ProcessInfo.processInfo.arguments.contains(forcePhotosWriteErrorArgument) {
                    throw ForcedPhotosWriteError()
                }
                #endif
                try await PhotoLibrary.saveSecretRecoveryPhraseSnapshot(for: mnemonic)
            },
            hasRefusedTap: { marker.isSet },
            setRefusedTap: { marker.set($0) },
            backedUp: { [weak coordinator] method in
                coordinator?.recordBackup(method: method)
            },
            finished: { [weak coordinator] in
                coordinator?.promptDidFinish()
            }
        )
    }
}

#if DEBUG
/// Launch argument that makes every Photos write fail, to reach the A6a fallback on a simulator.
private let forcePhotosWriteErrorArgument = "-AccessKeyForcePhotosWriteError"

private struct ForcedPhotosWriteError: Error {}
#endif

private extension PhotosAccess {
    nonisolated init(_ status: PHAuthorizationStatus) {
        switch status {
        case .notDetermined:          self = .notDetermined
        case .authorized, .limited:   self = .authorized
        case .denied:                 self = .denied
        case .restricted:             self = .restricted
        @unknown default:             self = .denied
        }
    }
}
