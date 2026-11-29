//
//  ControlSizing.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI

/// How a control with no capsule fill, a text link or a tile, sizes itself around its label as
/// the text size changes: up to the default size it keeps its designed height; above it the
/// control grows with its label, keeping the default size's space above and below it.
public struct ControlSizing: Equatable, Sendable {

    /// The control's height with one line at the default text size.
    public let height: CGFloat

    /// Whether the control grows with its label, which it does only above the default text size.
    public let grows: Bool

    /// The space above and below the label; zero up to the default size, where the height alone
    /// sets the control.
    public let verticalPadding: CGFloat

    /// The least height of the control: one line of its label at the current text size, so an
    /// icon-only label stays as tall as a text one beside it.
    public let minimumHeight: CGFloat

    /// The sizing of a control `height` tall whose label is set in `font`.
    public init(height: CGFloat, font: AppFont, dynamicTypeSize: DynamicTypeSize) {
        self.init(
            height: height,
            defaultLineHeight: font.lineHeight(at: .large),
            lineHeight: font.lineHeight(at: dynamicTypeSize),
            dynamicTypeSize: dynamicTypeSize
        )
    }

    /// The sizing of a control `height` tall whose label's line is `defaultLineHeight` at the
    /// default text size and `lineHeight` at `dynamicTypeSize`.
    public init(height: CGFloat, defaultLineHeight: CGFloat, lineHeight: CGFloat, dynamicTypeSize: DynamicTypeSize) {
        // The inset that centers one default-size line in `height`, carried to larger sizes.
        let inset = ((height - defaultLineHeight) / 2).rounded(.down)
        self.height = height
        grows = dynamicTypeSize > .large
        verticalPadding = grows ? inset : 0
        minimumHeight = grows ? max(height, lineHeight + 2 * inset) : height
    }
}

extension View {

    /// Makes a control at least `sizing.height` tall, growing with its label above the default
    /// text size.
    public func controlFrame(_ sizing: ControlSizing) -> some View {
        padding(.vertical, sizing.verticalPadding)
            .frame(minHeight: sizing.minimumHeight)
    }
}
