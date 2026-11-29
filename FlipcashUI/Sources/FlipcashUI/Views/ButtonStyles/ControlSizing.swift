//
//  ControlSizing.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI

/// How a capsule control sizes itself around its label as the text size changes: up to the
/// default size it keeps its designed height and shrinks a long label onto one line; above it the
/// label wraps at full size and the control grows with it.
public struct ControlSizing: Equatable, Sendable {

    /// The control's height with one line at the default text size.
    public let height: CGFloat

    /// Whether the label wraps and grows the control instead of shrinking onto one line.
    public let grows: Bool

    /// The space above and below the label; zero up to the default size, where the height alone
    /// sets the control.
    public let verticalPadding: CGFloat

    /// The corner radius of the control with one line of text, so it reads as a capsule there and
    /// keeps that radius when wrapped lines make it taller.
    public let cornerRadius: CGFloat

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
        cornerRadius = max(height, lineHeight + 2 * inset) / 2
    }
}

/// A control's fill: a capsule with one line of text, and a rounded rectangle with the one-line
/// capsule's radius once wrapped lines make it taller, so the lines stay inside the fill.
nonisolated public struct ControlCapsule: Shape {

    /// The radius of the control's one-line capsule.
    public var cornerRadius: CGFloat

    /// A fill for a control sized by `sizing`.
    public init(_ sizing: ControlSizing) {
        cornerRadius = sizing.cornerRadius
    }

    public func path(in rect: CGRect) -> Path {
        // Half a point of slack so a one-line control that lands a hair over its radius stays a capsule.
        if rect.height / 2 <= cornerRadius + 0.5 {
            Capsule().path(in: rect)
        } else {
            RoundedRectangle(cornerRadius: cornerRadius, style: .circular).path(in: rect)
        }
    }
}

extension View {

    /// Fits a control's label for `sizing`: one line that shrinks to `minimumScaleFactor` up to
    /// the default text size, and centered lines at full size above it.
    public func controlLabel(_ sizing: ControlSizing, minimumScaleFactor: CGFloat) -> some View {
        modifier(ControlLabel(sizing: sizing, minimumScaleFactor: minimumScaleFactor))
    }

    /// Makes a control at least `sizing.height` tall, growing with its label above the default
    /// text size.
    public func controlFrame(_ sizing: ControlSizing) -> some View {
        padding(.vertical, sizing.verticalPadding)
            .frame(minHeight: sizing.minimumHeight)
    }
}

private struct ControlLabel: ViewModifier {
    @Environment(\.multilineTextAlignment) private var inheritedAlignment

    let sizing: ControlSizing
    let minimumScaleFactor: CGFloat

    func body(content: Content) -> some View {
        content
            .lineLimit(sizing.grows ? nil : 1)
            .minimumScaleFactor(sizing.grows ? 1 : minimumScaleFactor)
            // Centering only wrapped lines: up to the default size the label keeps the alignment
            // it inherits, which is how it rendered before it could wrap.
            .multilineTextAlignment(sizing.grows ? .center : inheritedAlignment)
    }
}
