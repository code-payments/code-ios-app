//
//  TextLinkButtonStyle.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI

/// A full-width text button with no fill, at least 44 pt high, for a help or escape link under the screen's
/// actions, like "Can't Find Your Access Key?" or a sheet's Cancel.
///
/// ```swift
/// Button("Cancel") {
///     dismiss()
/// }
/// .buttonStyle(.textLink)
/// ```
public struct TextLinkButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @Environment(\.multilineTextAlignment) private var inheritedAlignment

    /// Creates the text-link style.
    public init() {}

    public func makeBody(configuration: Configuration) -> some View {
        let sizing = ControlSizing(height: Metrics.buttonHeightThin, font: .appTextMedium, dynamicTypeSize: dynamicTypeSize)
        return configuration.label
            .font(.appTextMedium)
            // Lines wrapped by a larger text size center under each other; at the default size a
            // link keeps the alignment it inherits.
            .multilineTextAlignment(sizing.grows ? .center : inheritedAlignment)
            .foregroundStyle(Color.textMain.opacity(isEnabled ? 0.6 : 0.3))
            .frame(maxWidth: .infinity)
            .controlFrame(sizing)
            .contentShape(.rect)
            .buttonPress(isPressed: configuration.isPressed)
    }
}

extension ButtonStyle where Self == TextLinkButtonStyle {
    /// A full-width text button with no fill, for a help or escape link.
    public static var textLink: TextLinkButtonStyle {
        .init()
    }
}

// MARK: - Previews -

#Preview {
    Background(color: .backgroundMain) {
        VStack(spacing: Metrics.buttonGap) {
            Button("Log In") {}
                .buttonStyle(.filled)
            Button("Can't Find Your Access Key?") {}
                .buttonStyle(.textLink)
            Button("Can't Find Your Access Key?") {}
                .buttonStyle(.textLink)
                .disabled(true)
        }
        .padding(20)
    }
}
