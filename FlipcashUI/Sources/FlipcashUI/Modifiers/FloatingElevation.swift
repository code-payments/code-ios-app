//
//  FloatingElevation.swift
//  FlipcashUI
//

import SwiftUI

extension View {

    /// Lifts a floating surface in `shape` — a menu or popover over the screen — off what is behind
    /// it with a soft shadow, in the light appearance only. `amount` scales the shadow from none (0)
    /// to full (1), for a surface that grows out of a control that casts none.
    ///
    /// Drawn outside `shape` only, so a translucent surface such as glass doesn't sample its own
    /// shadow and grey over. Dark has no shadow: the glass already reads lighter than the near-black
    /// page, and a black shadow there would not show.
    public func floatingElevation(in shape: some Shape, amount: CGFloat = 1) -> some View {
        background {
            FloatingElevationShadow(shape: shape)
                .opacity(min(max(amount, 0), 1))
        }
    }
}

/// The shadow of a floating surface: a wide ambient layer and a tight contact layer under the edge,
/// with the shape itself cut out of it.
private struct FloatingElevationShadow<S: Shape>: View {

    let shape: S
    @Environment(\.colorScheme) private var colorScheme

    var body: some View {
        if colorScheme == .light {
            ZStack {
                shape
                    .fill(.black)
                    .shadow(color: .black.opacity(FloatingElevation.ambientOpacity), radius: FloatingElevation.ambientRadius, y: FloatingElevation.ambientOffset)
                shape
                    .fill(.black)
                    .shadow(color: .black.opacity(FloatingElevation.contactOpacity), radius: FloatingElevation.contactRadius, y: FloatingElevation.contactOffset)
                // Removes the casting fill and the shadow under the surface. The stroke takes the
                // fill's anti-aliased edge with it, which would otherwise leave a dark hairline.
                shape
                    .fill(.black)
                    .overlay(shape.stroke(.black, lineWidth: 1))
                    .blendMode(.destinationOut)
            }
            .compositingGroup()
            .allowsHitTesting(false)
            .accessibilityHidden(true)
        }
    }
}

/// The floating elevation's two layers, in points.
private enum FloatingElevation {
    /// The wide, soft layer that sets the surface above the page.
    static let ambientOpacity: Double = 0.12
    static let ambientRadius: CGFloat = 20
    static let ambientOffset: CGFloat = 8
    /// The tight layer under the edge that keeps it crisp against a pale page.
    static let contactOpacity: Double = 0.08
    static let contactRadius: CGFloat = 2
    static let contactOffset: CGFloat = 1
}
