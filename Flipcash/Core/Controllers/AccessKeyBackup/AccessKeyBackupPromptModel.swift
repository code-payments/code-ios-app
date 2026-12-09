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

    /// Whether "Took a Screenshot Instead?" shows under Save (A6a).
    private(set) var showsScreenshotLink = false

    @ObservationIgnored private let dependencies: Dependencies

    /// Set from a detected screenshot until its success state starts; input is ignored meanwhile.
    @ObservationIgnored private var isAwaitingScreenshotSuccess = false
    @ObservationIgnored private var isActive = true
    @ObservationIgnored private var hasLeft = false
    @ObservationIgnored private var activeWaiter: CheckedContinuation<Void, Never>?

    /// How long a screenshot's success state waits, so it doesn't play under the system's flash and
    /// thumbnail animation (spec A5).
    static let screenshotSettleMilliseconds = 750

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
        guard acceptsInput else { return }
        await run(AccessKeySavePolicy.stepForTap(dependencies.photosAccess()))
    }

    /// The system reported a screenshot while the prompt shows: the backup is recorded at once and
    /// the success state runs after the settle wait, and after the app is active again (spec A5).
    /// A screenshot while one of the prompt's dialogs covers the key is ignored.
    func screenshotTaken() async {
        guard acceptsInput, dialogItem == nil else { return }
        isAwaitingScreenshotSuccess = true
        record(method: .screenshot)
        await dependencies.pause(Self.screenshotSettleMilliseconds)
        if !isActive && !hasLeft {
            logger.info("Screenshot success waits for the app to become active")
            await withCheckedContinuation { activeWaiter = $0 }
        }
        guard !hasLeft else { return }
        await showSuccess()
    }

    /// The user tapped "Took a Screenshot Instead?".
    func screenshotLinkTapped() {
        guard acceptsInput else { return }
        dialogItem = .info(
            title: "Did You Save Your Access Key?",
            subtitle: "Make sure your screenshot shows all 12 words. It's the only way to recover your account."
        ) {
            .standard("I've Saved It") { [weak self] in
                guard let self, acceptsInput else { return }
                Task { await self.succeed(method: .screenshotConfirmed) }
            };
            .subtle("Go Back") {}
        }
    }

    /// The prompt appeared or the app returned to the foreground with it showing.
    func appDidBecomeActive() async {
        guard acceptsInput else { return }
        guard AccessKeySavePolicy.writesOnForeground(dependencies.photosAccess(), afterRefusedTap: dependencies.hasRefusedTap()) else { return }
        await run(.write)
    }

    /// The scene phase changed; a screenshot success waiting on an inactive app resumes on active.
    func scenePhaseChanged(isActive: Bool) {
        self.isActive = isActive
        if isActive {
            resumeActiveWaiter()
        }
    }

    /// The prompt left the screen; a pending screenshot success is dropped.
    func promptDisappeared() {
        hasLeft = true
        resumeActiveWaiter()
    }

    // MARK: - Private -

    private var acceptsInput: Bool {
        buttonState.isNormal && !isAwaitingScreenshotSuccess
    }

    private func resumeActiveWaiter() {
        activeWaiter?.resume()
        activeWaiter = nil
    }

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
            // Without the link, access is denied and a screenshot is the only way on besides Settings.
            let subtitle = showsScreenshotLink
                ? "Please allow Flipcash access to Photos in Settings in order to save your Access Key."
                : "Please allow Flipcash access to Photos in Settings to save your Access Key, or close this dialog and take a screenshot."
            dialogItem = .error(title: "Failed to Save", subtitle: subtitle) {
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
        record(method: method)
        await showSuccess()
    }

    private func record(method: AccessKeyBackupMethod) {
        dependencies.setRefusedTap(false)
        dependencies.backedUp(method)
    }

    private func showSuccess() async {
        buttonState = .loading
        await dependencies.pause(150)
        buttonState = .success
        await dependencies.pause(500)
        dependencies.finished()
    }
}
