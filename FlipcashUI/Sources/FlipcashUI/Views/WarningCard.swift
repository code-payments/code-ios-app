//
//  WarningCard.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI

/// A tappable warning card in a list: a red mark, a title and subtitle, and a dismiss X.
///
/// The layout is the house checklist-card row: 16 pt padding, the mark in a 24 pt frame, 12 pt
/// between columns and 4 pt between the lines, on a `backgroundRow` fill with card corners. The
/// warning is carried by the `bannerError` mark, so the fill stays neutral. The whole card is the
/// tap target with the house card press; the X takes the trailing column but is laid over the card
/// with its own 44 pt target, so a tap on the X never reaches the card.
public struct WarningCard: View {

    private let title: String
    private let subtitle: String
    private let dismissLabel: String
    private let action: () -> Void
    private let dismiss: () -> Void

    /// A card that runs `action` on tap and `dismiss` on its X, read by VoiceOver as `dismissLabel`.
    public init(
        title: String,
        subtitle: String,
        dismissLabel: String = "Dismiss",
        action: @escaping () -> Void,
        dismiss: @escaping () -> Void
    ) {
        self.title = title
        self.subtitle = subtitle
        self.dismissLabel = dismissLabel
        self.action = action
        self.dismiss = dismiss
    }

    public var body: some View {
        Button(action: action) {
            HStack(alignment: .top, spacing: 12) {
                Image.system(.exclamationmark)
                    .font(.appTextLarge)
                    .foregroundStyle(Color.bannerError)
                    .frame(width: 24, height: 24)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: 4) {
                    Text(title)
                        .font(.appTextMedium)
                        .foregroundStyle(Color.textMain)
                    Text(subtitle)
                        .font(.appTextSmall)
                        .foregroundStyle(Color.textSecondary)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

                // The X's column; the X itself is laid over the card rather than inside its button.
                Color.clear
                    .frame(width: TrayMetrics.closeSize, height: 0)
            }
            .padding(16)
            .background(
                Color.backgroundRow,
                in: RoundedRectangle(cornerRadius: Metrics.buttonRadius, style: .continuous)
            )
            .contentShape(.rect(cornerRadius: Metrics.buttonRadius, style: .continuous))
        }
        .buttonStyle(TrayRowPressStyle())
        .accessibilityLabel(title)
        .accessibilityHint(subtitle)
        .overlay(alignment: .trailing) {
            TrayCloseButton(accessibilityLabel: dismissLabel, action: dismiss)
                .padding(.trailing, 16)
        }
    }
}

#Preview("WarningCard") {
    VStack(spacing: 20) {
        WarningCard(title: "Notifications are off", subtitle: "Tap to turn them on", action: {}, dismiss: {})
        WarningCard(
            title: "A much longer warning title that wraps onto a second line",
            subtitle: "And a subtitle that also runs long enough to wrap",
            action: {},
            dismiss: {}
        )
    }
    .padding(20)
    .frame(maxHeight: .infinity, alignment: .top)
    .background(Color.backgroundMain)
}
