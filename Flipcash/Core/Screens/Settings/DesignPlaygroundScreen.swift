//
//  DesignPlaygroundScreen.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

#if DEBUG
import SwiftUI
import FlipcashUI

/// The debug-only Design Playground, pushed from Beta Features: each showcase tray and the
/// swipe showcase, opened over a plain screen.
struct DesignPlaygroundScreen: View {

    /// The tray the showcase has up over this screen.
    @State private var showcaseTray: TrayKind?
    /// Whether the swipe showcase is up over this screen.
    @State private var isShowingSwipeShowcase = false

    var body: some View {
        Background(color: .backgroundMain) {
            LazyTable(spacing: 0) {
                SettingsSectionHeader("Tray Showcase")
                ForEach(TrayKind.allCases) { kind in
                    row(title: kind.name) { showcaseTray = kind }
                        .accessibilityIdentifier("tray-showcase-\(kind.rawValue)")
                }
                SettingsSectionHeader("Swipe Showcase")
                row(title: "Swipe to Send") { isShowingSwipeShowcase = true }
                    .accessibilityIdentifier("swipe-showcase")
            }
        }
        .navigationTitle("Design Playground")
        .toolbarTitleDisplayMode(.inline)
        // Each showcase tray comes up over this screen, as it would over any other.
        .tray(item: $showcaseTray, isDismissable: showcaseTray?.isDismissable ?? true) { kind in
            kind.tray
        }
        // The swipe showcase comes up in a sheet, as the send screen does.
        .sheet(isPresented: $isShowingSwipeShowcase) {
            SwipeShowcaseHost()
                .presentationDragIndicator(.visible)
        }
    }

    private func row(title: String, action: @escaping () -> Void) -> some View {
        Button(action: action) {
            HStack {
                Text(title)
                    .font(.appTextMedium)
                    .foregroundStyle(.textMain)
                    .padding([.top, .bottom], 10)
                Spacer()
            }
            .padding(.horizontal, 20)
            .padding(.vertical, 10)
            .vSeparator(color: .rowSeparator, position: .bottom)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }
}
#endif
