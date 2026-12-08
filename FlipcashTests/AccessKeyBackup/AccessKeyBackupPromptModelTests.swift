//
//  AccessKeyBackupPromptModelTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
import FlipcashUI
@testable import Flipcash

/// Spec A4–A6a: the Photos save, screenshot and fallback paths of the backup prompt.
@Suite("Access Key backup prompt")
@MainActor
struct AccessKeyBackupPromptModelTests {

    private struct WriteFailure: Error {}

    @MainActor
    private final class Fake {
        var access: PhotosAccess
        var answer: PhotosAccess
        var writeFails = false
        /// Stands in for the persisted marker, so a second model reads it as a relaunch would.
        var refusedTap = false
        var requests = 0
        var writes = 0
        var methods: [AccessKeyBackupMethod] = []
        var finished = 0
        var pauses: [Int] = []
        /// Holds the screenshot settle wait until ``releaseSettle()``, so a test can act during it.
        var holdsSettle = false
        private(set) var heldSettle: CheckedContinuation<Void, Never>?

        init(access: PhotosAccess, answer: PhotosAccess = .authorized) {
            self.access = access
            self.answer = answer
        }

        func model() -> AccessKeyBackupPromptModel {
            AccessKeyBackupPromptModel(dependencies: .init(
                photosAccess: { self.access },
                requestPhotosAccess: {
                    self.requests += 1
                    self.access = self.answer
                    return self.answer
                },
                writeImage: {
                    self.writes += 1
                    if self.writeFails { throw WriteFailure() }
                },
                hasRefusedTap: { self.refusedTap },
                setRefusedTap: { self.refusedTap = $0 },
                pause: { milliseconds in
                    self.pauses.append(milliseconds)
                    guard self.holdsSettle, milliseconds == AccessKeyBackupPromptModel.screenshotSettleMilliseconds else { return }
                    await withCheckedContinuation { self.heldSettle = $0 }
                },
                backedUp: { self.methods.append($0) },
                finished: { self.finished += 1 }
            ))
        }

        /// Starts a screenshot and returns once the model is inside the held settle wait.
        func screenshotHeld(on model: AccessKeyBackupPromptModel) async -> Task<Void, Never> {
            holdsSettle = true
            let screenshot = Task { await model.screenshotTaken() }
            while heldSettle == nil { await Task.yield() }
            return screenshot
        }

        func releaseSettle() {
            heldSettle?.resume()
            heldSettle = nil
        }
    }

    private static let deniedSubtitle = "Please allow Flipcash access to Photos in Settings to save your Access Key, or close this dialog and take a screenshot."
    private static let settingsOnlySubtitle = "Please allow Flipcash access to Photos in Settings in order to save your Access Key."

    /// Gives a resumed task enough turns to reach its next suspension point.
    private func settle() async {
        for _ in 0..<50 { await Task.yield() }
    }

    // MARK: - Policy -

    @Test("A4: a tap requests, writes, or fails by Photos access")
    func stepForTap() {
        #expect(AccessKeySavePolicy.stepForTap(.notDetermined) == .requestAuthorization)
        #expect(AccessKeySavePolicy.stepForTap(.authorized) == .write)
        #expect(AccessKeySavePolicy.stepForTap(.denied) == .failedToSave(showsScreenshotLink: false))
        #expect(AccessKeySavePolicy.stepForTap(.restricted) == .failedToSave(showsScreenshotLink: true))
    }

    @Test("A4: Don't Allow stays without a dialog")
    func stepAfterRequest() {
        #expect(AccessKeySavePolicy.stepAfterRequest(.authorized) == .write)
        #expect(AccessKeySavePolicy.stepAfterRequest(.denied) == .stay)
        #expect(AccessKeySavePolicy.stepAfterRequest(.restricted) == .failedToSave(showsScreenshotLink: true))
    }

    @Test("A4 step 5: foreground writes only after a refused tap, once authorized")
    func writesOnForeground() {
        #expect(AccessKeySavePolicy.writesOnForeground(.authorized, afterRefusedTap: true))
        #expect(!AccessKeySavePolicy.writesOnForeground(.authorized, afterRefusedTap: false))
        #expect(!AccessKeySavePolicy.writesOnForeground(.denied, afterRefusedTap: true))
    }

    // MARK: - Device rows -

    @Test("Row 7: not determined, Allow saves and finishes")
    func row7() async {
        let fake = Fake(access: .notDetermined, answer: .authorized)
        let model = fake.model()
        await model.saveTapped()
        #expect(fake.requests == 1)
        #expect(fake.writes == 1)
        #expect(fake.methods == [.photos])
        #expect(fake.finished == 1)
        #expect(model.buttonState == .success)
    }

    @Test("Row 8: Don't Allow stays without a dialog; the next tap shows Failed to Save")
    func row8() async {
        let fake = Fake(access: .notDetermined, answer: .denied)
        let model = fake.model()
        await model.saveTapped()
        #expect(model.dialogItem == nil)
        #expect(fake.methods.isEmpty)

        await model.saveTapped()
        #expect(model.dialogItem?.title == "Failed to Save")
        #expect(model.dialogItem?.subtitle == Self.deniedSubtitle)
        #expect(!model.showsScreenshotLink)
        #expect(fake.requests == 1)
    }

    @Test("Row 9: allowed in Settings, the return writes without a tap")
    func row9() async {
        let fake = Fake(access: .denied)
        let model = fake.model()
        await model.saveTapped()
        fake.access = .authorized
        await model.appDidBecomeActive()
        #expect(fake.writes == 1)
        #expect(fake.methods == [.photos])
        #expect(fake.finished == 1)
    }

    @Test("Row 10: still denied on return, the prompt stays")
    func row10() async {
        let fake = Fake(access: .denied)
        let model = fake.model()
        await model.saveTapped()
        await model.appDidBecomeActive()
        #expect(fake.writes == 0)
        #expect(fake.finished == 0)
    }

    @Test("Row 9: the relaunch iOS forces after the Settings change writes without a tap")
    func row9Relaunch() async {
        let fake = Fake(access: .denied)
        await fake.model().saveTapped()
        #expect(fake.refusedTap)

        fake.access = .authorized
        let relaunched = fake.model()
        await relaunched.appDidBecomeActive()

        #expect(fake.writes == 1)
        #expect(fake.methods == [.photos])
        #expect(fake.finished == 1)
        #expect(!fake.refusedTap)
    }

    @Test("Row 8: Don't Allow on the native prompt sets the marker")
    func row8SetsMarker() async {
        let fake = Fake(access: .notDetermined, answer: .denied)
        await fake.model().saveTapped()
        #expect(fake.refusedTap)
    }

    @Test("Row 6: a foreground or relaunch with no refused tap does not write")
    func foregroundWithoutTap() async {
        let fake = Fake(access: .authorized)
        let model = fake.model()
        await model.appDidBecomeActive()
        await fake.model().appDidBecomeActive()
        #expect(fake.writes == 0)
    }

    @Test("A4 step 5: a screenshot clears the marker")
    func screenshotClearsMarker() async {
        let fake = Fake(access: .denied)
        let model = fake.model()
        await model.saveTapped()
        model.dialogItem = nil
        await model.screenshotTaken()
        #expect(!fake.refusedTap)
    }

    @Test("Row 12: a screenshot sets the flag at once and shows the checkmark after the settle wait")
    func row12() async {
        let fake = Fake(access: .notDetermined)
        let model = fake.model()
        let screenshot = await fake.screenshotHeld(on: model)

        #expect(fake.methods == [.screenshot])
        #expect(model.buttonState == .normal)
        #expect(fake.finished == 0)

        fake.releaseSettle()
        await screenshot.value
        #expect(fake.pauses.first == 750)
        #expect(model.buttonState == .success)
        #expect(fake.methods == [.screenshot])
        #expect(fake.finished == 1)
        #expect(fake.requests == 0)
    }

    @Test("Row 12a: with the screenshot editor open, the checkmark waits for the app to be active again")
    func row12a() async {
        let fake = Fake(access: .notDetermined)
        let model = fake.model()
        model.scenePhaseChanged(isActive: true)
        let screenshot = await fake.screenshotHeld(on: model)

        model.scenePhaseChanged(isActive: false)
        fake.releaseSettle()
        await settle()
        #expect(model.buttonState == .normal)
        #expect(fake.finished == 0)
        #expect(fake.methods == [.screenshot])

        model.scenePhaseChanged(isActive: true)
        await screenshot.value
        #expect(model.buttonState == .success)
        #expect(fake.methods == [.screenshot])
        #expect(fake.finished == 1)
    }

    @Test("Row 12a: an app back to active before the settle wait ends gets only the wait")
    func row12aReturnsDuringWait() async {
        let fake = Fake(access: .notDetermined)
        let model = fake.model()
        let screenshot = await fake.screenshotHeld(on: model)

        model.scenePhaseChanged(isActive: false)
        model.scenePhaseChanged(isActive: true)
        fake.releaseSettle()
        await screenshot.value
        #expect(fake.finished == 1)
    }

    @Test("A5: a second screenshot during the settle wait is ignored")
    func secondScreenshotDuringWait() async {
        let fake = Fake(access: .notDetermined)
        let model = fake.model()
        let screenshot = await fake.screenshotHeld(on: model)

        await model.screenshotTaken()
        #expect(fake.methods == [.screenshot])

        fake.releaseSettle()
        await screenshot.value
        #expect(fake.methods == [.screenshot])
        #expect(fake.finished == 1)
    }

    @Test("A5: Save during the settle wait is ignored")
    func saveDuringWait() async {
        let fake = Fake(access: .authorized)
        let model = fake.model()
        let screenshot = await fake.screenshotHeld(on: model)

        await model.saveTapped()
        await model.appDidBecomeActive()
        model.screenshotLinkTapped()
        #expect(fake.writes == 0)
        #expect(model.dialogItem == nil)

        fake.releaseSettle()
        await screenshot.value
        #expect(fake.methods == [.screenshot])
        #expect(fake.finished == 1)
    }

    @Test("A5: a prompt that leaves during the wait never runs the success state")
    func leavesDuringWait() async {
        let fake = Fake(access: .notDetermined)
        let model = fake.model()
        let screenshot = await fake.screenshotHeld(on: model)

        model.scenePhaseChanged(isActive: false)
        fake.releaseSettle()
        await settle()
        model.promptDisappeared()
        await screenshot.value
        #expect(fake.methods == [.screenshot])
        #expect(fake.finished == 0)
        #expect(model.buttonState == .normal)
    }

    @Test("A6: input during the success state is ignored")
    func successIgnoresInput() async {
        let fake = Fake(access: .authorized)
        let model = fake.model()
        await model.saveTapped()
        await model.screenshotTaken()
        await model.saveTapped()
        #expect(fake.methods == [.photos])
        #expect(fake.finished == 1)
    }

    @Test("Row 14a: restricted shows Failed to Save and the screenshot link")
    func row14aRestricted() async {
        let fake = Fake(access: .restricted)
        let model = fake.model()
        await model.saveTapped()
        #expect(model.dialogItem?.title == "Failed to Save")
        #expect(model.dialogItem?.subtitle == Self.settingsOnlySubtitle)
        #expect(model.showsScreenshotLink)
    }

    @Test("Row 14a: a write error shows Failed to Save and the screenshot link")
    func row14aWriteError() async {
        let fake = Fake(access: .authorized)
        fake.writeFails = true
        let model = fake.model()
        await model.saveTapped()
        #expect(model.dialogItem?.title == "Failed to Save")
        #expect(model.dialogItem?.subtitle == Self.settingsOnlySubtitle)
        #expect(model.showsScreenshotLink)
        #expect(model.buttonState == .normal)
        #expect(fake.methods.isEmpty)
    }

    @Test("Row 14a: the link opens the confirmation; I've Saved It backs up as screenshot_confirmed")
    func row14aConfirmation() async throws {
        let fake = Fake(access: .restricted)
        let model = fake.model()
        await model.saveTapped()
        model.screenshotLinkTapped()
        let dialog = try #require(model.dialogItem)
        #expect(dialog.title == "Did You Save Your Access Key?")
        #expect(dialog.actions.map(\.title) == ["I've Saved It", "Go Back"])
        #expect(fake.methods.isEmpty)

        dialog.actions[0].action()
        while fake.finished == 0 { await Task.yield() }
        #expect(fake.methods == [.screenshotConfirmed])
        #expect(!fake.refusedTap)
    }

    @Test("Row 14c: denied shows Failed to Save pointing to Settings or a screenshot, with no confirmation link")
    func row14c() async throws {
        let fake = Fake(access: .denied)
        let model = fake.model()
        await model.saveTapped()
        let dialog = try #require(model.dialogItem)
        #expect(dialog.title == "Failed to Save")
        #expect(dialog.subtitle == Self.deniedSubtitle)
        #expect(dialog.actions.map(\.title) == ["Open Settings", "Not Now"])
        #expect(!model.showsScreenshotLink)
    }

    @Test("A5: a screenshot while Failed to Save covers the key is ignored")
    func screenshotUnderFailedToSaveIgnored() async {
        let fake = Fake(access: .denied)
        let model = fake.model()
        await model.saveTapped()
        #expect(model.dialogItem?.title == "Failed to Save")

        await model.screenshotTaken()
        #expect(fake.methods.isEmpty)
        #expect(fake.finished == 0)

        model.dialogItem = nil
        await model.screenshotTaken()
        #expect(fake.methods == [.screenshot])
    }

    @Test("A5: a screenshot while the confirmation covers the key is ignored")
    func screenshotUnderConfirmationIgnored() async {
        let fake = Fake(access: .restricted)
        let model = fake.model()
        await model.saveTapped()
        model.dialogItem = nil
        model.screenshotLinkTapped()
        #expect(model.dialogItem?.title == "Did You Save Your Access Key?")

        await model.screenshotTaken()
        #expect(fake.methods.isEmpty)
        #expect(fake.finished == 0)
    }
}
