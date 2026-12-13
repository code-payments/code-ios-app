//
//  AppearanceTray.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI

/// The Appearance tray from Settings: System, Light and Dark as a native segmented control.
///
/// The title sits in the header, level with the X. A pick applies at once and the tray stays open,
/// so the user sees the result behind it and can pick again; the X closes it.
struct AppearanceTray: View {

    @Environment(AppearanceController.self) private var appearance
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    @State private var flow = TrayFlow(root: Step.only)

    var body: some View {
        // At accessibility sizes the header row, shared with the X, is too narrow for the word,
        // which would break mid-word; the title drops into the page, under the X, instead.
        let titleInHeader = !dynamicTypeSize.isAccessibilitySize
        TrayStack(
            flow: flow,
            icon: { _ in nil },
            headerTitle: { _ in titleInHeader ? Self.title : nil },
            actions: { _ in [] }
        ) { _ in
            if titleInHeader {
                TrayPage { picker }
            } else {
                TrayPage(title: Self.title) { picker }
            }
        }
    }

    private static let title = "Appearance"

    private var picker: some View {
        Picker(Self.title, selection: selection) {
            ForEach(AppearanceTheme.allCases) { theme in
                Text(theme.title)
                    .tag(theme)
            }
        }
        .pickerStyle(.segmented)
        .labelsHidden()
        .accessibilityIdentifier("appearance-theme-picker")
    }

    private enum Step: Hashable {
        case only
    }

    private var selection: Binding<AppearanceTheme> {
        Binding(
            get: { appearance.theme },
            set: { appearance.select($0) }
        )
    }
}
