//
//  AppearanceControllerTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import UIKit
@testable import Flipcash

/// The Settings > Appearance choice: how it is stored, read back, applied to windows, and kept
/// across relaunch and logout.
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

    @Test("A new choice re-styles every window the controller reaches, without a relaunch")
    func selectAppliesLive() {
        let windows = [UIWindow(), UIWindow()]
        let controller = AppearanceController(defaults: makeDefaults(), windows: { windows })

        controller.select(.dark)
        #expect(windows.allSatisfy { $0.overrideUserInterfaceStyle == .dark })

        controller.select(.light)
        #expect(windows.allSatisfy { $0.overrideUserInterfaceStyle == .light })

        controller.select(.system)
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

        // Picking the System the user already sees is no change, so the value stays.
        controller.select(.system)
        #expect(defaults.string(forKey: key) == "sepia")
    }

    // MARK: - T4: relaunch and logout -

    @Test("The choice survives a relaunch")
    func survivesRelaunch() {
        let defaults = makeDefaults()
        AppearanceController(defaults: defaults, windows: { [] }).select(.dark)

        let relaunched = AppearanceController(defaults: defaults, windows: { [] })

        #expect(relaunched.theme == .dark)
    }

    @Test("Logging out keeps the choice")
    func survivesLogout() {
        // Logout clears what it clears from the standard defaults, so the choice must sit there.
        let standard = UserDefaults.standard
        let prior = standard.object(forKey: key)
        defer { standard.set(prior, forKey: key) }
        standard.set("dark", forKey: key)

        let authenticator = SessionAuthenticator(container: .mock)
        authenticator.systemTraces = SystemTraces(
            removeDeliveredNotifications: {},
            deleteDonatedInteractions: {}
        )
        let priorEmail = CoinbaseOrderEmail.unverifiedEmail
        defer { CoinbaseOrderEmail.unverifiedEmail = priorEmail }

        authenticator.logout()
        AccountManager().resetForLogout()

        #expect(standard.string(forKey: key) == "dark")
        #expect(AppearanceController(defaults: standard, windows: { [] }).theme == .dark)
    }

    // MARK: - T5: immediate persistence -

    @Test("A choice is stored the moment it is made")
    func selectPersistsImmediately() {
        let defaults = makeDefaults()
        let controller = AppearanceController(defaults: defaults, windows: { [] })

        controller.select(.light)
        #expect(defaults.string(forKey: key) == "light")

        controller.select(.dark)
        #expect(defaults.string(forKey: key) == "dark")

        controller.select(.system)
        #expect(defaults.object(forKey: key) == nil)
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
