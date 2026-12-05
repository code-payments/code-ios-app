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
                pause: { _ in },
                backedUp: { self.methods.append($0) },
                finished: { self.finished += 1 }
            ))
        }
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

    @Test("Row 12: a screenshot backs up and finishes")
    func row12() async {
        let fake = Fake(access: .notDetermined)
        let model = fake.model()
        await model.screenshotTaken()
        #expect(fake.methods == [.screenshot])
        #expect(fake.finished == 1)
        #expect(fake.requests == 0)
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
        #expect(model.showsScreenshotLink)
    }

    @Test("Row 14a: a write error shows Failed to Save and the screenshot link")
    func row14aWriteError() async {
        let fake = Fake(access: .authorized)
        fake.writeFails = true
        let model = fake.model()
        await model.saveTapped()
        #expect(model.dialogItem?.title == "Failed to Save")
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

    @Test("Row 14c: denied shows Failed to Save; the hint stays static")
    func row14c() async {
        let fake = Fake(access: .denied)
        let model = fake.model()
        await model.saveTapped()
        #expect(model.dialogItem?.title == "Failed to Save")
        #expect(!model.showsScreenshotLink)
    }
}
