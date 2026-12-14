//
//  AppearanceTray.swift
//  Flipcash
//

import SwiftUI
import UIKit
import FlipcashUI

/// The Appearance tray from Settings: System, Light and Dark as a native segmented control.
///
/// The title sits in the header, level with the X. A pick previews at once across the app and the
/// tray stays open, so the user sees the result behind it and can pick again. Save stores the pick
/// and closes the tray; closing it any other way, or tearing it down, goes back to the stored choice.
struct AppearanceTray: View {

    @Environment(AppearanceController.self) private var appearance
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.dismiss) private var dismiss

    @State private var flow = TrayFlow(root: Step.only)

    var body: some View {
        // At accessibility sizes the header row, shared with the X, is too narrow for the word,
        // which would break mid-word; the title drops into the page, under the X, instead.
        let titleInHeader = !dynamicTypeSize.isAccessibilitySize
        TrayStack(
            flow: flow,
            icon: { _ in nil },
            headerTitle: { _ in titleInHeader ? Self.title : nil },
            actions: { _ in [save] }
        ) { _ in
            if titleInHeader {
                TrayPage { picker }
            } else {
                TrayPage(title: Self.title) { picker }
            }
        }
        // Runs after a Save too, when there is no draft left to drop.
        .onDisappear { appearance.discard() }
    }

    /// Enabled only while the pick differs from the stored choice, so a second tap finds nothing to
    /// store.
    private var save: TrayAction {
        TrayAction("Save", isEnabled: appearance.draft != nil) {
            appearance.save()
            dismiss()
        }
    }

    private static let title = "Appearance"

    /// The floating sheet draws the card at 96% of its size, so these lay out the design's 34pt
    /// control at its drawn size.
    private enum Layout {
        static let pickerHeight: CGFloat = 34.5
        static let pickerTop: CGFloat = 3
        static let pickerBottom: CGFloat = 2
    }

    private var picker: some View {
        ThemeSegments(selection: selection, height: Layout.pickerHeight)
            .accessibilityIdentifier("appearance-theme-picker")
            .padding(.top, Layout.pickerTop)
            .padding(.bottom, Layout.pickerBottom)
    }

    private enum Step: Hashable {
        case only
    }

    private var selection: Binding<AppearanceTheme> {
        Binding(
            get: { appearance.shown },
            set: { appearance.preview($0) }
        )
    }
}

/// UIKit's segmented control at a set height; SwiftUI's segmented `Picker` draws the same control
/// but holds it at 32pt, or 49pt at `.large`.
private struct ThemeSegments: UIViewRepresentable {

    @Binding var selection: AppearanceTheme
    let height: CGFloat

    func makeUIView(context: Context) -> UISegmentedControl {
        let control = UISegmentedControl(items: AppearanceTheme.allCases.map(\.title))
        control.accessibilityIdentifier = "appearance-theme-picker"
        // The glass thumb alone marks the pick faintly, so the picked title is heavier. Every title
        // keeps the main text colour, since a dimmer one fell below 4.5:1 on the glass. 13pt is the
        // control's own title size, fixed because the 34pt control doesn't grow.
        control.setTitleTextAttributes([
            .font: UIFont.default(fixedSize: 13, weight: .regular),
            .foregroundColor: UIColor(Color.textMain),
        ], for: .normal)
        control.setTitleTextAttributes([
            .font: UIFont.default(fixedSize: 13, weight: .semibold),
            .foregroundColor: UIColor(Color.textMain),
        ], for: .selected)
        control.addTarget(context.coordinator, action: #selector(Coordinator.changed(_:)), for: .valueChanged)
        return control
    }

    func updateUIView(_ control: UISegmentedControl, context: Context) {
        context.coordinator.selection = $selection
        control.selectedSegmentIndex = AppearanceTheme.allCases.firstIndex(of: selection) ?? UISegmentedControl.noSegment
    }

    func sizeThatFits(_ proposal: ProposedViewSize, uiView: UISegmentedControl, context: Context) -> CGSize? {
        CGSize(width: proposal.width ?? uiView.intrinsicContentSize.width, height: height)
    }

    func makeCoordinator() -> Coordinator {
        Coordinator(selection: $selection)
    }

    @MainActor
    final class Coordinator: NSObject {
        var selection: Binding<AppearanceTheme>

        init(selection: Binding<AppearanceTheme>) {
            self.selection = selection
        }

        @objc func changed(_ control: UISegmentedControl) {
            let themes = AppearanceTheme.allCases
            guard themes.indices.contains(control.selectedSegmentIndex) else { return }
            selection.wrappedValue = themes[control.selectedSegmentIndex]
        }
    }
}
