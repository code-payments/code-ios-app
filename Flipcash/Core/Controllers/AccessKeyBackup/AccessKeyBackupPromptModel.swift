//
//  AccessKeyBackupPromptModel.swift
//  Flipcash
//

import Foundation
import FlipcashUI
import FlipcashCore

private let logger = Logger(label: "flipcash.access-key-backup-prompt")

/// Drives the blocking backup prompt: Photos save, screenshot detection, the A6a fallback link and
/// the success state (spec A4–A6a).
@MainActor
@Observable
final class AccessKeyBackupPromptModel {

    /// The primary button's state; anything but `.normal` disables it and ignores other input.
    private(set) var buttonState: ButtonState = .normal

    /// The dialog over the prompt.
    var dialogItem: DialogItem?

    /// Whether the static screenshot hint is replaced by "Took a Screenshot Instead?" (A6a).
    private(set) var showsScreenshotLink = false

    @ObservationIgnored private let dependencies: Dependencies

    /// What the prompt calls out to, injectable so the flow can be tested.
    struct Dependencies {
        var photosAccess: () -> PhotosAccess
        var requestPhotosAccess: () async -> PhotosAccess
        var writeImage: () async throws -> Void
        /// Reads the persisted refused-tap marker, which survives iOS relaunching the app.
        var hasRefusedTap: () -> Bool
        var setRefusedTap: (Bool) -> Void
        var pause: (_ milliseconds: Int) async -> Void = { try? await Task.delay(milliseconds: $0) }
        var backedUp: (AccessKeyBackupMethod) -> Void
        var finished: () -> Void
    }

    /// Creates the model for one presentation of the prompt.
    init(dependencies: Dependencies) {
        self.dependencies = dependencies
    }

    // MARK: - Inputs -

    /// The user tapped "Save Access Key to Photos".
    func saveTapped() async {
        guard buttonState.isNormal else { return }
        await run(AccessKeySavePolicy.stepForTap(dependencies.photosAccess()))
    }

    /// The system reported a screenshot while the prompt shows.
    func screenshotTaken() async {
        guard buttonState.isNormal else { return }
        await succeed(method: .screenshot)
    }

    /// The user tapped "Took a Screenshot Instead?".
    func screenshotLinkTapped() {
        guard buttonState.isNormal else { return }
        dialogItem = .info(
            title: "Did You Save Your Access Key?",
            subtitle: "Make sure your screenshot shows all 12 words. It's the only way to recover your account."
        ) {
            .standard("I've Saved It") { [weak self] in
                guard let self, buttonState.isNormal else { return }
                Task { await self.succeed(method: .screenshotConfirmed) }
            };
            .subtle("Go Back") {}
        }
    }

    /// The prompt appeared or the app returned to the foreground with it showing.
    func appDidBecomeActive() async {
        guard buttonState.isNormal else { return }
        guard AccessKeySavePolicy.writesOnForeground(dependencies.photosAccess(), afterRefusedTap: dependencies.hasRefusedTap()) else { return }
        await run(.write)
    }

    // MARK: - Private -

    private func run(_ step: AccessKeySaveStep) async {
        switch step {
        case .requestAuthorization:
            let access = await dependencies.requestPhotosAccess()
            await run(AccessKeySavePolicy.stepAfterRequest(access))

        case .write:
            await write()

        case .stay:
            dependencies.setRefusedTap(true)

        case .failedToSave(let showsScreenshotLink):
            dependencies.setRefusedTap(true)
            if showsScreenshotLink {
                self.showsScreenshotLink = true
            }
            dialogItem = .error(
                title: "Failed to Save",
                subtitle: "Please allow Flipcash access to Photos in Settings in order to save your Access Key."
            ) {
                .destructive("Open Settings") {
                    URL.openSettings()
                };
                .notNow()
            }
        }
    }

    private func write() async {
        buttonState = .loading
        do {
            try await dependencies.writeImage()
        } catch {
            logger.error("Failed to save Access Key to Photos", metadata: ["error": "\(error)"])
            ErrorReporting.captureError(error, reason: "Failed to save Access Key to Photos")
            buttonState = .normal
            await run(AccessKeySavePolicy.stepAfterWriteFailure)
            return
        }
        await succeed(method: .photos)
    }

    private func succeed(method: AccessKeyBackupMethod) async {
        buttonState = .loading
        dependencies.setRefusedTap(false)
        dependencies.backedUp(method)
        await dependencies.pause(150)
        buttonState = .success
        await dependencies.pause(500)
        dependencies.finished()
    }
}
