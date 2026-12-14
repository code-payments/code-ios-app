//
//  AppearanceController.swift
//  Flipcash
//

import UIKit
import SwiftUI
import FlipcashCore

private let logger = Logger(label: "flipcash.appearance")

/// The colour scheme the user picks in Settings > Appearance.
enum AppearanceTheme: String, CaseIterable, Identifiable {
    case system
    case light
    case dark

    var id: Self { self }

    /// The segment label shown in the Appearance tray.
    var title: String {
        switch self {
        case .system: String(localized: "System")
        case .light:  String(localized: "Light")
        case .dark:   String(localized: "Dark")
        }
    }

    /// The window override that renders this theme; `.unspecified` follows the OS.
    var userInterfaceStyle: UIUserInterfaceStyle {
        switch self {
        case .system: .unspecified
        case .light:  .light
        case .dark:   .dark
        }
    }
}

/// Owns the app-wide appearance choice: reads it from `UserDefaults`, persists a new choice, and
/// applies it to every window of every connected scene.
///
/// Stored under ``DefaultsKey/appearanceTheme`` as `light` or `dark`; no value means System. A value
/// this build doesn't know reads as System and stays stored until the user picks again. The choice
/// belongs to the device, so logout and account switches leave it alone.
@Observable
final class AppearanceController {

    /// The instance the scene delegate, the dialog window and the SwiftUI environment share.
    static let shared = AppearanceController()

    /// The current choice.
    private(set) var theme: AppearanceTheme

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let windows: @MainActor () -> [UIWindow]

    /// Reads the stored choice from `defaults` without applying it to any window. `windows` lists
    /// the windows a new choice reaches; by default, every window of every connected scene.
    init(defaults: UserDefaults = .standard, windows: @escaping @MainActor () -> [UIWindow] = AppearanceController.connectedWindows) {
        self.defaults = defaults
        self.windows = windows
        self.theme = Self.storedTheme(in: defaults)
    }

    /// Persists `theme`, then applies it to every window the controller reaches.
    func select(_ theme: AppearanceTheme) {
        guard theme != self.theme else { return }

        switch theme {
        case .system:
            defaults.removeObject(forKey: DefaultsKey.appearanceTheme.rawValue)
        case .light, .dark:
            defaults.set(theme.rawValue, forKey: DefaultsKey.appearanceTheme.rawValue)
        }
        self.theme = theme

        logger.info("Appearance theme selected", metadata: ["theme": "\(theme.rawValue)"])

        for window in windows() {
            apply(to: window)
        }
    }

    /// Applies the current choice to every window `scene` holds.
    func apply(to scene: UIWindowScene) {
        for window in scene.windows {
            apply(to: window)
        }
    }

    /// Applies the current choice to `window`.
    func apply(to window: UIWindow) {
        window.overrideUserInterfaceStyle = theme.userInterfaceStyle
    }

    /// Every window of every connected scene.
    static func connectedWindows() -> [UIWindow] {
        UIApplication.shared.connectedScenes
            .compactMap { $0 as? UIWindowScene }
            .flatMap(\.windows)
    }

    private static func storedTheme(in defaults: UserDefaults) -> AppearanceTheme {
        let stored = defaults.string(forKey: DefaultsKey.appearanceTheme.rawValue)
        switch stored.flatMap(AppearanceTheme.init(rawValue:)) {
        case .light:       return .light
        case .dark:        return .dark
        case .system, nil: return .system
        }
    }
}
