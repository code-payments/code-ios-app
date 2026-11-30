//
//  TrayOptionTile.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI

/// One choice in a tray's grid of short options, such as preset amounts: a centred label on a
/// rounded tile, raised while selected.
///
/// Lay several out with ``TrayOptionTile/columns(for:)`` in a `LazyVGrid`. A tile behaves as
/// ``TrayOptionRow`` does: a selection snaps, and only the press moves.
public struct TrayOptionTile: View {

    private let title: String
    private let isSelected: Bool
    private let action: () -> Void

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Creates a tile; `isSelected` draws it raised.
    public init(_ title: String, isSelected: Bool = false, action: @escaping () -> Void) {
        self.title = title
        self.isSelected = isSelected
        self.action = action
    }

    public var body: some View {
        let shape = RoundedRectangle(cornerRadius: TrayMetrics.tileRadius, style: .continuous)
        let lineHeight = { (size: CGFloat) in UIFont.systemFont(ofSize: size).lineHeight }
        let sizing = ControlSizing(
            height: TrayMetrics.tileHeight,
            defaultLineHeight: lineHeight(TrayMetrics.rowTextSize),
            lineHeight: lineHeight(TrayMetrics.scaled(TrayMetrics.rowTextSize, .body, dynamicTypeSize)),
            dynamicTypeSize: dynamicTypeSize
        )
        Button(action: action) {
            Text(title)
                // SF Pro until type tokens are decided (Phase 2).
                .font(.system(size: TrayMetrics.scaled(TrayMetrics.rowTextSize, .body, dynamicTypeSize), weight: TrayMetrics.rowTextWeight))
                // A tile is too narrow to wrap an option, so it shrinks onto one line at every
                // size; the tile grows to keep room around it, and the grid widens it at
                // accessibility sizes.
                .lineLimit(1)
                .minimumScaleFactor(0.7)
                .foregroundStyle(isSelected && TrayMetrics.tileSelection == .inverted ? Color.textAction : Color.textMain)
                .padding(.horizontal, 8)
                .frame(maxWidth: .infinity)
                .controlFrame(sizing)
                .background(shape.fill(fill))
                .overlay {
                    if isSelected && TrayMetrics.tileSelection == .outline {
                        shape.strokeBorder(Color.textMain, lineWidth: 2)
                    }
                }
                .contentShape(shape)
                .animation(nil, value: isSelected)
        }
        .buttonStyle(TrayRowPressStyle())
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }

    private var fill: Color {
        guard isSelected else { return TrayMetrics.rowFill }
        switch TrayMetrics.tileSelection {
        case .raised: return TrayMetrics.rowSelectedFill
        case .outline: return TrayMetrics.rowFill
        case .inverted: return .action
        }
    }
}

extension TrayOptionTile {
    /// Three equal columns at the tray's row gap, or two at accessibility text sizes.
    @MainActor public static func columns(for dynamicTypeSize: DynamicTypeSize) -> [GridItem] {
        // A third of the tray truncates a word like "Custom" at accessibility sizes even at the
        // label's shrink floor; half of it fits.
        let count = dynamicTypeSize.isAccessibilitySize ? 2 : 3
        return Array(repeating: GridItem(.flexible(), spacing: TrayMetrics.rowGap), count: count)
    }
}
