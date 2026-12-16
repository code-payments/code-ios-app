//
//  YouPhotoPrompt.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI

/// Remembers, per account on this device, that the Add a Profile Photo card on You was closed.
///
/// The dismissal is permanent: it survives restarts and logout, since logout leaves this key alone,
/// and it is never synced.
struct ProfilePhotoCardDismissal {

    private let defaults: UserDefaults

    /// Creates the store over `defaults`.
    init(defaults: UserDefaults = .standard) {
        self.defaults = defaults
    }

    /// Whether the account `userID` closed the card on this device.
    func isDismissed(for userID: UUID) -> Bool {
        dismissedIDs.contains(userID.uuidString)
    }

    /// Records that the account `userID` closed the card.
    func dismiss(for userID: UUID) {
        var ids = dismissedIDs
        guard ids.insert(userID.uuidString).inserted else { return }
        defaults.set(ids.sorted(), forKey: Self.key)
    }

    private var dismissedIDs: Set<String> {
        Set(defaults.stringArray(forKey: Self.key) ?? [])
    }

    // Not a `DefaultsKey` case so the store stays within its own files; logout clears no defaults.
    private static let key = "com.flipcash.profile.photoCardDismissed"
}

/// The white camera badge that sits on an avatar without a photo, on You and on the Money avatar.
struct ProfilePhotoBadge: View {

    /// The badge's sizes for one host.
    struct Style {
        let size: CGFloat
        let iconSize: CGFloat
        let border: CGFloat

        /// On You's 112 avatar.
        static let you = Style(size: 36, iconSize: 20, border: 3)
        /// On the Money avatar in the bar.
        static let money = Style(size: 20, iconSize: 12, border: 2)
    }

    let style: Style

    var body: some View {
        Image.icon(.camera1)
            .renderingMode(.template)
            .iconSize(style.iconSize)
            .foregroundStyle(Color.backgroundMain)
            .frame(width: style.size, height: style.size)
            .background(Circle().fill(Color.textMain))
            .overlay { Circle().strokeBorder(Color.backgroundMain, lineWidth: style.border) }
    }
}

/// The Add a Profile Photo card under You's buttons: a tap opens the photo picker and the X closes
/// it for good.
///
/// The X draws a 28pt circle and takes its own 44pt target laid over the card, so a tap on it never
/// reaches the card.
struct YouPhotoCard: View {

    let action: () -> Void
    let dismiss: () -> Void

    private static let discSize: CGFloat = 40
    private static let discIconSize: CGFloat = 22
    private static let closeSize: CGFloat = 28
    private static let closeGlyphSize: CGFloat = 12
    private static let closeHitSize: CGFloat = 44
    private static let padding: CGFloat = 16

    var body: some View {
        Button(action: action) {
            HStack(spacing: ListRowMetrics.gap) {
                Image.icon(.camera1)
                    .renderingMode(.template)
                    .iconSize(Self.discIconSize)
                    .foregroundStyle(Color.textMain)
                    .frame(width: Self.discSize, height: Self.discSize)
                    .background(Circle().fill(Color.backgroundRow))
                    .accessibilityHidden(true)

                VStack(alignment: .leading, spacing: ListRowMetrics.subtitleGap) {
                    Text(ProfileSettingsCopy.You.photoCardTitle)
                        .font(.appTextMedium)
                        .foregroundStyle(Color.textMain)
                    Text(ProfileSettingsCopy.You.photoCardSubtitle)
                        .font(.appTextBody)
                        .foregroundStyle(Color.textSecondary)
                }
                .multilineTextAlignment(.leading)
                .frame(maxWidth: .infinity, alignment: .leading)

                // The X's column; the X itself sits over the card rather than inside its button.
                Color.clear
                    .frame(width: Self.closeSize, height: 0)
            }
            .padding(Self.padding)
            .background(
                Color.backgroundRow,
                in: RoundedRectangle(cornerRadius: Metrics.buttonRadius, style: .continuous)
            )
            .contentShape(.rect(cornerRadius: Metrics.buttonRadius, style: .continuous))
        }
        .buttonStyle(.plain)
        .accessibilityElement(children: .ignore)
        .accessibilityLabel(ProfileSettingsCopy.You.photoCardTitle)
        .accessibilityHint(ProfileSettingsCopy.You.photoCardSubtitle)
        .accessibilityAddTraits(.isButton)
        .accessibilityIdentifier("you-photo-card")
        .overlay(alignment: .trailing) {
            closeButton
                .padding(.trailing, Self.padding)
        }
    }

    private var closeButton: some View {
        Button(action: dismiss) {
            Image.icon(.crossMedium)
                .renderingMode(.template)
                .iconSize(Self.closeGlyphSize)
                .foregroundStyle(Color.textSecondary)
                .frame(width: Self.closeSize, height: Self.closeSize)
                .background(Circle().fill(Color.backgroundRow))
                .frame(width: Self.closeHitSize, height: Self.closeHitSize)
                .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
        // Lays out at the circle's size so it sits on the card's padding; the target overhangs it.
        .padding(-(Self.closeHitSize - Self.closeSize) / 2)
        .accessibilityLabel("Dismiss")
        .accessibilityIdentifier("you-photo-card-dismiss")
    }
}

#Preview("Photo card") {
    Background(color: .backgroundMain) {
        VStack(spacing: 20) {
            YouPhotoCard(action: {}, dismiss: {})
            HStack(spacing: 20) {
                ProfilePhotoBadge(style: .you)
                ProfilePhotoBadge(style: .money)
            }
        }
        .padding(20)
    }
}
