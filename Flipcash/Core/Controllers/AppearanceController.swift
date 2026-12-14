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

/// Owns the app-wide appearance choice: reads it from `UserDefaults`, previews a draft from the open
/// Appearance tray, stores it on Save, and applies what is shown to every window of every connected
/// scene.
///
/// Stored under ``DefaultsKey/appearanceTheme`` as `light` or `dark`; no value means System. A value
/// this build doesn't know reads as System and stays stored until the user saves another. The draft
/// lives only in memory, so a relaunch draws the stored choice. The choice belongs to the device, so
/// logout and account switches leave it alone.
@Observable
final class AppearanceController {

    /// The instance the scene delegate, the dialog window and the SwiftUI environment share.
    static let shared = AppearanceController()

    /// The stored choice.
    private(set) var theme: AppearanceTheme

    /// The choice previewed in the open tray, while it differs from ``theme``.
    private(set) var draft: AppearanceTheme?

    /// What the windows draw: the draft while there is one, otherwise the stored choice.
    var shown: AppearanceTheme { draft ?? theme }

    @ObservationIgnored private let defaults: UserDefaults
    @ObservationIgnored private let windows: @MainActor () -> [UIWindow]

    /// Reads the stored choice from `defaults` without applying it to any window. `windows` lists
    /// the windows a new choice reaches; by default, every window of every connected scene.
    init(defaults: UserDefaults = .standard, windows: @escaping @MainActor () -> [UIWindow] = AppearanceController.connectedWindows) {
        self.defaults = defaults
        self.windows = windows
        self.theme = Self.storedTheme(in: defaults)
    }

    /// Draws `theme` on every window the controller reaches without storing it; picking the stored
    /// choice again drops the draft.
    func preview(_ theme: AppearanceTheme) {
        let draft = theme == self.theme ? nil : theme
        guard draft != self.draft else { return }
        self.draft = draft
        applyToWindows()
    }

    /// Stores the draft, if there is one. The windows already draw it, so nothing redraws.
    func save() {
        guard let draft else { return }

        switch draft {
        case .system:
            defaults.removeObject(forKey: DefaultsKey.appearanceTheme.rawValue)
        case .light, .dark:
            defaults.set(draft.rawValue, forKey: DefaultsKey.appearanceTheme.rawValue)
        }
        theme = draft
        self.draft = nil

        logger.info("Appearance theme saved", metadata: ["theme": "\(draft.rawValue)"])
    }

    /// Drops the draft and draws the stored choice again; for System, whatever the OS draws.
    func discard() {
        guard draft != nil else { return }
        draft = nil
        applyToWindows()
    }

    /// Applies what is shown to every window `scene` holds.
    func apply(to scene: UIWindowScene) {
        for window in scene.windows {
            apply(to: window)
        }
    }

    /// Applies what is shown to `window`, so a window created during a preview takes the draft.
    func apply(to window: UIWindow) {
        window.overrideUserInterfaceStyle = shown.userInterfaceStyle
    }

    private func applyToWindows() {
        for window in windows() {
            apply(to: window)
        }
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
