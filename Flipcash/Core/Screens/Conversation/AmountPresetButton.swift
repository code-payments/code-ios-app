//
//  AmountPresetButton.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI

/// One chip in a row of preset amounts, or the custom-entry ellipsis beside them (node
/// 10127:118261). The selected one inverts to the action fill.
struct AmountPresetButton<Label: View>: View {

    let isSelected: Bool
    let action: () -> Void
    @ViewBuilder let label: () -> Label

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        let sizing = ControlSizing(height: Metrics.buttonHeight, font: .appTextXL, dynamicTypeSize: dynamicTypeSize)
        Button(action: action) {
            label()
                .font(.appTextXL)
                .tracking(-0.88)
                // Four chips share the row, so a custom amount wider than a preset shrinks to fit
                // rather than wrapping or clipping, at every text size; the chip grows instead.
                .lineLimit(1)
                .minimumScaleFactor(0.5)
                // Keeps a shrunk custom amount clear of the capsule's round ends.
                .padding(.horizontal, 8)
                .foregroundStyle(isSelected ? Color.textAction : Color.textMain)
                .frame(maxWidth: .infinity)
                .controlFrame(sizing)
                .background(
                    isSelected ? Color.action : Color.fillControl,
                    in: ControlCapsule(sizing)
                )
                .contentShape(ControlCapsule(sizing))
        }
        .buttonStyle(.pressable)
        .accessibilityAddTraits(isSelected ? .isSelected : [])
    }
}

/// Lays out ``AmountPresetButton``s in one row, or in two columns at accessibility text sizes.
struct AmountPresetRow<Content: View>: View {

    @ViewBuilder let content: () -> Content

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    var body: some View {
        // A quarter of the row truncates an amount like "$100" at accessibility sizes even at the
        // chip's shrink floor; half of it fits.
        if dynamicTypeSize.isAccessibilitySize {
            LazyVGrid(columns: Array(repeating: GridItem(.flexible(), spacing: 8), count: 2), spacing: 8, content: content)
        } else {
            HStack(spacing: 8, content: content)
        }
    }
}
