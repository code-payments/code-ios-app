//
//  WarningCard.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI

/// A tappable warning card at the top of a list: a red mark, a title and subtitle, and a dismiss X.
///
/// The card recipe is `UsernameProgressCard`'s: a `backgroundRow` fill with card corners. The
/// warning is carried by the `bannerError` mark, so the fill stays neutral. The whole card is the
/// tap target with the house card press; the X sits over it with its own 44 pt target, so a tap on
/// the X never reaches the card.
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
            HStack(spacing: WarningCardMetrics.glyphGap) {
                Image.system(.exclamationmark)
                    .font(.appTextLarge)
                    .foregroundStyle(Color.bannerError)
                    .frame(width: WarningCardMetrics.glyphWidth)
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: WarningCardMetrics.lineGap) {
                    Text(title)
                        .font(.appTextMedium)
                        .foregroundStyle(Color.textMain)
                    Text(subtitle)
                        .font(.appTextSmall)
                        .foregroundStyle(Color.textSecondary)
                }
                .multilineTextAlignment(.leading)

                Spacer(minLength: 0)
            }
            .padding(.leading, WarningCardMetrics.leadingInset)
            // Room for the X, which is laid over the card rather than inside its button.
            .padding(.trailing, TrayMetrics.closeHitSize)
            .padding(.vertical, WarningCardMetrics.verticalInset)
            .frame(maxWidth: .infinity, minHeight: WarningCardMetrics.minHeight, alignment: .leading)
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
                .padding(.trailing, WarningCardMetrics.closeInset)
        }
    }
}

/// The card's spacing, measured from the notifications card frame (node 14771:616).
private enum WarningCardMetrics {
    static let minHeight: CGFloat = 70
    static let leadingInset: CGFloat = 14
    static let verticalInset: CGFloat = 14
    static let glyphWidth: CGFloat = 8
    static let glyphGap: CGFloat = 12
    static let lineGap: CGFloat = 3
    /// The X's circle sits this far in from the card's trailing edge; its 44 pt target overhangs it.
    static let closeInset: CGFloat = 12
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
