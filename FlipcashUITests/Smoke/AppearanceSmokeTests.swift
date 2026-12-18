//
//  AppearanceSmokeTests.swift
//  FlipcashUITests
//

import XCTest

/// Drives Advanced › Appearance: the segments, a preview with the tray open, Save, a close that
/// drops the preview, each override, a relaunch, a logout and login, and System going back to
/// whatever the OS draws.
///
/// Whether the app drew light or dark is read from the screen's mean luminance, since a trait
/// isn't visible to XCUITest. The OS appearance isn't set here: on a slim-booted simulator a live
/// change never reaches apps, so the test reads what System draws first and holds the overrides
/// against it. It ends on System, the state a fresh install has.
///
/// **Prerequisites:** the `FLIPCASH_UI_TEST_ACCESS_KEY` account only needs to be loggable in.
@MainActor
final class AppearanceSmokeTests: BaseUITestCase {

    override var requiresAuthentication: Bool { true }

    override func setUp() async throws {
        try await super.setUp()
        executionTimeAllowance = 600
    }

    func testAppearance_overridesHoldAndSystemFollowsTheOS() throws {
        let settings = SettingsUIScreen(app: app)

        assertMainScreenReached()
        settings.openProfile(from: self)
        settings.enterAdvanced(from: self)
        scrollUpToAndTap(settings.appearanceRow, in: settings.scrollView)

        let picker = settings.appearancePicker
        XCTAssertTrue(picker.waitForExistence(timeout: 10), "The Appearance tray never opened")

        // Three segments in order, exactly one selected; a prior failed run may have left any of them.
        XCTAssertEqual(segmentLabels(picker), ["System", "Light", "Dark"])
        XCTAssertEqual(selectedSegments(picker).count, 1)

        // Start from a stored System, whatever a prior failed run left.
        select("System", in: picker)
        if settings.appearanceSave.isEnabled {
            saveAndReopen(settings)
        }
        XCTAssertFalse(settings.appearanceSave.isEnabled, "Save is enabled with the stored choice picked")
        let osDrawn = currentlyDrawn()

        // Light previews at once with the tray open; closing it without Save goes back.
        let opposite = osDrawn == .dark ? "Light" : "Dark"
        select(opposite, in: picker)
        XCTAssertTrue(picker.exists, "Choosing a segment closed the tray")
        assertDrawn(osDrawn == .dark ? .light : .dark, "\(opposite) preview (OS draws \(osDrawn))")
        XCTAssertTrue(settings.appearanceSave.isEnabled, "Save is disabled after a new pick")
        waitAndTap(app.buttons["Close"])
        XCTAssertTrue(picker.waitForNonExistence(timeout: 10), "The X didn't close the tray")
        assertDrawn(osDrawn, "After closing the \(opposite) preview")

        // Dark recolours at once, with the tray still open, and Save keeps it.
        scrollUpToAndTap(settings.appearanceRow, in: settings.scrollView)
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        XCTAssertEqual(selectedSegments(picker), ["System"], "The closed preview was stored")
        select("Dark", in: picker)
        XCTAssertTrue(picker.exists, "Choosing a segment closed the tray")
        assertDrawn(.dark, "Dark (OS draws \(osDrawn))")
        waitAndTap(settings.appearanceSave)
        XCTAssertTrue(picker.waitForNonExistence(timeout: 10), "Save didn't close the tray")
        assertDrawn(.dark, "Dark saved (OS draws \(osDrawn))")

        // A relaunch that keeps the session: without `--ui-testing`, which would log out.
        app.terminate()
        app.launchArguments = ["-AppleLocale", "en_US", "-AppleLanguages", "(en)"]
        app.launch()
        assertMainScreenReached(timeout: 60)
        settings.openProfile(from: self)
        settings.enterAdvanced(from: self)
        XCTAssertTrue(settings.appearanceRow.waitForExistence(timeout: 10))
        assertDrawn(.dark, "Advanced after a relaunch with Dark stored (OS draws \(osDrawn))")

        // Log out and back in: the choice belongs to the device, not the session.
        settings.returnToProfile(from: self)
        settings.enterAccount(from: self)
        scrollUpToAndTap(settings.logOutRow, in: settings.scrollView)
        let dialog = app.otherElements["Are You Sure You Want To Log Out?"]
        XCTAssertTrue(dialog.waitForExistence(timeout: 30), "Expected the logout confirmation")
        assertDrawn(.dark, "The logout dialog with Dark stored (OS draws \(osDrawn))")
        dialog.buttons["Log Out"].tap()
        XCTAssertTrue(app.buttons["Log In"].waitForExistence(timeout: 30), "Expected the intro screen after logout")
        try loginTestAccount()
        assertMainScreenReached(timeout: 60)
        settings.openProfile(from: self)
        settings.enterAdvanced(from: self)
        XCTAssertTrue(settings.appearanceRow.waitForExistence(timeout: 10))
        assertDrawn(.dark, "Advanced after logging back in with Dark stored (OS draws \(osDrawn))")

        scrollUpToAndTap(settings.appearanceRow, in: settings.scrollView)
        XCTAssertTrue(picker.waitForExistence(timeout: 10))
        XCTAssertEqual(selectedSegments(picker), ["Dark"], "Dark didn't survive the relaunch and logout")

        select("Light", in: picker)
        assertDrawn(.light, "Light (OS draws \(osDrawn))")

        select("System", in: picker)
        assertDrawn(osDrawn, "System again")
        waitAndTap(settings.appearanceSave)
        XCTAssertTrue(picker.waitForNonExistence(timeout: 10), "Save didn't close the tray")
        assertDrawn(osDrawn, "System saved")
    }

    // MARK: - Helpers -

    private enum Drawn { case light, dark }

    private func saveAndReopen(_ settings: SettingsUIScreen) {
        waitAndTap(settings.appearanceSave)
        XCTAssertTrue(settings.appearancePicker.waitForNonExistence(timeout: 10), "Save didn't close the tray")
        scrollUpToAndTap(settings.appearanceRow, in: settings.scrollView)
        XCTAssertTrue(settings.appearancePicker.waitForExistence(timeout: 10))
    }

    private func currentlyDrawn() -> Drawn {
        Thread.sleep(forTimeInterval: 1)
        return meanLuminance() > 0.45 ? .light : .dark
    }

    private func segmentLabels(_ picker: XCUIElement) -> [String] {
        picker.buttons.allElementsBoundByIndex
            .sorted { $0.frame.minX < $1.frame.minX }
            .map(\.label)
    }

    private func selectedSegments(_ picker: XCUIElement) -> [String] {
        picker.buttons.allElementsBoundByIndex
            .filter(\.isSelected)
            .map(\.label)
    }

    private func select(_ label: String, in picker: XCUIElement) {
        let segment = picker.buttons[label]
        waitAndTap(segment)
        let selected = expectation(for: NSPredicate(format: "isSelected == true"), evaluatedWith: segment)
        wait(for: [selected], timeout: 5)
        XCTAssertEqual(selectedSegments(picker), [label])
    }

    /// Polls the screen's mean luminance until it reads as `drawn`; the tray's scrim keeps a light
    /// screen near 0.8 and a dark one near 0.05.
    private func assertDrawn(_ drawn: Drawn, _ context: String, timeout: TimeInterval = 5) {
        let deadline = Date().addingTimeInterval(timeout)
        var luminance = meanLuminance()
        while Date() < deadline {
            switch drawn {
            case .light where luminance > 0.6: return
            case .dark where luminance < 0.3: return
            default: break
            }
            Thread.sleep(forTimeInterval: 0.25)
            luminance = meanLuminance()
        }
        XCTFail("\(context): expected \(drawn), mean luminance \(luminance)")
    }

    private func meanLuminance() -> Double {
        guard let image = XCUIScreen.main.screenshot().image.cgImage else { return .nan }
        let width = 24, height = 52
        var pixels = [UInt8](repeating: 0, count: width * height * 4)
        pixels.withUnsafeMutableBytes { buffer in
            let context = CGContext(
                data: buffer.baseAddress, width: width, height: height, bitsPerComponent: 8,
                bytesPerRow: width * 4, space: CGColorSpaceCreateDeviceRGB(),
                bitmapInfo: CGImageAlphaInfo.premultipliedLast.rawValue
            )
            context?.interpolationQuality = .medium
            context?.draw(image, in: CGRect(x: 0, y: 0, width: width, height: height))
        }
        var total = 0.0
        for index in stride(from: 0, to: pixels.count, by: 4) {
            total += 0.2126 * Double(pixels[index]) + 0.7152 * Double(pixels[index + 1]) + 0.0722 * Double(pixels[index + 2])
        }
        return total / Double(width * height) / 255
    }
}
