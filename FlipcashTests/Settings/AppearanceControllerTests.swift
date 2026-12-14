//
//  AppearanceControllerTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import UIKit
@testable import Flipcash

/// The Settings > Appearance choice: how it is stored, read back, applied to windows, and kept
/// across relaunch. Logout is covered end to end by `AppearanceSmokeTests`, since a real logout here
/// would wipe the host app's session.
///
/// Each test owns its `UserDefaults` suite and windows. Only the dialog-window test borrows the host
/// app's scene, and it hides the window it adds.
@MainActor
@Suite("Appearance controller")
final class AppearanceControllerTests {

    private let key = DefaultsKey.appearanceTheme.rawValue
    private let suiteName = "AppearanceControllerTests.\(UUID().uuidString)"

    deinit {
        UserDefaults().removePersistentDomain(forName: suiteName)
    }

    private func makeDefaults() -> UserDefaults {
        UserDefaults(suiteName: suiteName)!
    }

    // MARK: - T1: absent is System -

    @Test("No stored value reads as System, which follows the OS")
    func absentReadsAsSystem() {
        let controller = AppearanceController(defaults: makeDefaults(), windows: { [] })

        #expect(controller.theme == .system)
        #expect(controller.theme.userInterfaceStyle == .unspecified)
    }

    // MARK: - T2: stored overrides apply -

    @Test("A stored Light or Dark reads back and overrides a window", arguments: [
        (stored: "light", theme: AppearanceTheme.light, style: UIUserInterfaceStyle.light),
        (stored: "dark",  theme: AppearanceTheme.dark,  style: UIUserInterfaceStyle.dark),
    ])
    func storedOverrideApplies(stored: String, theme: AppearanceTheme, style: UIUserInterfaceStyle) {
        let defaults = makeDefaults()
        defaults.set(stored, forKey: key)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))

        let controller = AppearanceController(defaults: defaults, windows: { [window] })
        controller.apply(to: window)

        #expect(controller.theme == theme)
        #expect(window.overrideUserInterfaceStyle == style)
        #expect(window.traitCollection.userInterfaceStyle == style)
    }

    @Test("A preview re-styles every window the controller reaches, without a relaunch")
    func previewAppliesLive() {
        let windows = [UIWindow(), UIWindow()]
        let controller = AppearanceController(defaults: makeDefaults(), windows: { windows })

        controller.preview(.dark)
        #expect(windows.allSatisfy { $0.overrideUserInterfaceStyle == .dark })

        controller.preview(.light)
        #expect(windows.allSatisfy { $0.overrideUserInterfaceStyle == .light })

        controller.preview(.system)
        #expect(windows.allSatisfy { $0.overrideUserInterfaceStyle == .unspecified })
    }

    // MARK: - T3: unknown value -

    @Test("An unknown stored value reads as System and stays stored")
    func unknownValueReadsAsSystemUntouched() {
        let defaults = makeDefaults()
        defaults.set("sepia", forKey: key)

        let controller = AppearanceController(defaults: defaults, windows: { [] })
        #expect(controller.theme == .system)
        #expect(defaults.string(forKey: key) == "sepia")

        // Picking the System the user already sees is no change, so there is nothing to save.
        controller.preview(.system)
        #expect(controller.draft == nil)
        controller.save()
        #expect(defaults.string(forKey: key) == "sepia")
    }

    // MARK: - T4: relaunch -

    @Test("A saved choice survives a relaunch")
    func survivesRelaunch() {
        let defaults = makeDefaults()
        let controller = AppearanceController(defaults: defaults, windows: { [] })
        controller.preview(.dark)
        controller.save()

        let relaunched = AppearanceController(defaults: defaults, windows: { [] })

        #expect(relaunched.theme == .dark)
    }

    // MARK: - T5, T12: preview writes nothing, Save stores -

    @Test("A preview stores nothing; Save stores the draft", arguments: [
        (theme: AppearanceTheme.light, stored: "light" as String?),
        (theme: AppearanceTheme.dark,  stored: "dark" as String?),
    ])
    func saveStoresDraft(theme: AppearanceTheme, stored: String?) {
        let defaults = makeDefaults()
        let controller = AppearanceController(defaults: defaults, windows: { [] })

        controller.preview(theme)
        #expect(defaults.object(forKey: key) == nil)
        #expect(controller.theme == .system)
        #expect(controller.shown == theme)

        controller.save()
        #expect(defaults.string(forKey: key) == stored)
        #expect(controller.theme == theme)
        #expect(controller.draft == nil)
    }

    @Test("Saving System removes the stored value")
    func saveSystemRemovesStoredValue() {
        let defaults = makeDefaults()
        defaults.set("dark", forKey: key)
        let controller = AppearanceController(defaults: defaults, windows: { [] })

        controller.preview(.system)
        #expect(defaults.string(forKey: key) == "dark")
        controller.save()

        #expect(defaults.object(forKey: key) == nil)
        #expect(controller.theme == .system)
    }

    @Test("Previewing each value, then discarding, stores nothing", arguments: [nil, "light", "dark"] as [String?])
    func previewThenDiscardWritesNothing(stored: String?) {
        let defaults = makeDefaults()
        defaults.set(stored, forKey: key)
        let controller = AppearanceController(defaults: defaults, windows: { [] })

        for theme in AppearanceTheme.allCases {
            controller.preview(theme)
        }
        controller.discard()

        #expect(defaults.string(forKey: key) == stored)
        #expect(controller.draft == nil)
    }

    // MARK: - T13: Save has something to store only when the pick differs -

    @Test("There is a draft only while the pick differs from the stored choice")
    func draftOnlyWhileDifferent() {
        let defaults = makeDefaults()
        defaults.set("dark", forKey: key)
        let controller = AppearanceController(defaults: defaults, windows: { [] })
        #expect(controller.draft == nil)

        controller.preview(.light)
        #expect(controller.draft == .light)

        controller.preview(.dark)
        #expect(controller.draft == nil, "Picking the stored choice again leaves nothing to save")
    }

    @Test("A second Save stores nothing more")
    func secondSaveIsNoOp() {
        let defaults = makeDefaults()
        let controller = AppearanceController(defaults: defaults, windows: { [] })
        controller.preview(.dark)
        controller.save()
        defaults.set("light", forKey: key)

        controller.save()

        #expect(defaults.string(forKey: key) == "light")
    }

    // MARK: - T14, T18: discard -

    @Test("Discarding draws the stored choice again; a stored System follows the OS", arguments: [
        (stored: nil as String?, style: UIUserInterfaceStyle.unspecified),
        (stored: "light" as String?, style: UIUserInterfaceStyle.light),
        (stored: "dark" as String?, style: UIUserInterfaceStyle.dark),
    ])
    func discardRestoresStored(stored: String?, style: UIUserInterfaceStyle) {
        let defaults = makeDefaults()
        defaults.set(stored, forKey: key)
        let window = UIWindow()
        let controller = AppearanceController(defaults: defaults, windows: { [window] })
        controller.apply(to: window)

        controller.preview(style == .dark ? .light : .dark)
        #expect(window.overrideUserInterfaceStyle != style)

        controller.discard()
        #expect(window.overrideUserInterfaceStyle == style)
    }

    @Test("A System preview over a stored Dark follows the OS, and saving it redraws nothing")
    func systemPreviewOverForcedTheme() {
        let defaults = makeDefaults()
        defaults.set("dark", forKey: key)
        let window = UIWindow()
        let controller = AppearanceController(defaults: defaults, windows: { [window] })
        controller.apply(to: window)

        controller.preview(.system)
        #expect(window.overrideUserInterfaceStyle == .unspecified)

        controller.save()
        #expect(window.overrideUserInterfaceStyle == .unspecified)
        #expect(controller.shown == .system)
    }

    @Test("A window created during a preview takes the draft")
    func newWindowTakesDraft() {
        let controller = AppearanceController(defaults: makeDefaults(), windows: { [] })
        controller.preview(.dark)

        let window = UIWindow()
        controller.apply(to: window)

        #expect(window.overrideUserInterfaceStyle == .dark)
    }

    // MARK: - T15: the draft is never stored -

    @Test("A controller built while a draft is open reads the stored choice")
    func newControllerIgnoresDraft() {
        let defaults = makeDefaults()
        defaults.set("light", forKey: key)
        let controller = AppearanceController(defaults: defaults, windows: { [] })
        controller.preview(.dark)

        let relaunched = AppearanceController(defaults: defaults, windows: { [] })

        #expect(relaunched.theme == .light)
        #expect(relaunched.draft == nil)
    }

    // MARK: - T7: first draw -

    @Test("A window gets the stored choice before it is first shown")
    func firstDrawUsesStoredChoice() {
        let defaults = makeDefaults()
        defaults.set("dark", forKey: key)
        let controller = AppearanceController(defaults: defaults, windows: { [] })

        // Scene connect and the dialog window apply to a window that has not drawn yet.
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 100, height: 100))
        #expect(window.isHidden)
        controller.apply(to: window)

        #expect(window.traitCollection.userInterfaceStyle == .dark)
    }

    // MARK: - Wiring -

    @Test("The dialog window takes the stored choice when it is created")
    func dialogWindowAppliesStoredChoice() throws {
        let defaults = makeDefaults()
        defaults.set("dark", forKey: key)
        let controller = AppearanceController(defaults: defaults, windows: { [] })
        let scene = try #require(
            UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first
        )

        let dialog = DialogWindow(
            sessionAuthenticator: SessionAuthenticator(container: .mock),
            windowScene: scene,
            appearance: controller
        )
        defer { dialog.hostWindow?.isHidden = true }

        #expect(dialog.hostWindow?.overrideUserInterfaceStyle == .dark)
    }
}
