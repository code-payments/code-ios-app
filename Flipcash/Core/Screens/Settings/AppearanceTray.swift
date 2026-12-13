//
//  AppearanceTray.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI

/// The Appearance tray from Settings: System, Light and Dark as a native segmented control.
///
/// A pick applies at once and the tray stays open, so the user sees the result behind it and can
/// pick again; the X closes it.
struct AppearanceTray: View {

    @Environment(AppearanceController.self) private var appearance

    var body: some View {
        Tray(title: "Appearance", actions: []) {
            Picker("Appearance", selection: selection) {
                ForEach(AppearanceTheme.allCases) { theme in
                    Text(theme.title)
                        .tag(theme)
                }
            }
            .pickerStyle(.segmented)
            .labelsHidden()
            .accessibilityIdentifier("appearance-theme-picker")
        }
    }

    private var selection: Binding<AppearanceTheme> {
        Binding(
            get: { appearance.theme },
            set: { appearance.select($0) }
        )
    }
}
