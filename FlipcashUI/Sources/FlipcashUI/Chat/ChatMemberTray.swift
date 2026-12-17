//
//  ChatMemberTray.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI

/// Sizes a ``ChatMemberTray`` caller draws its parts at.
public enum ChatMemberTrayMetrics {
    /// The avatar's side, in points.
    public static let avatarSize: CGFloat = 88
}

/// The tray a group transcript opens on another member's avatar: their photo, name and handle,
/// an optional status line and note, one full-width capsule, the X on the trailing side and a ⋯
/// menu level with it on the leading side.
public struct ChatMemberTray<Avatar: View, MenuContent: View>: View {

    private let name: String
    private let handle: String?
    private let status: String?
    private let note: String?
    private let action: TrayAction?
    private let avatar: Avatar
    private let menu: MenuContent

    @State private var flow = TrayFlow(root: 0)

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    /// Creates a tray for a member called `name`, with `handle` under it when known, then `status`
    /// in the warning colour and `note` in the secondary colour, then `action` as the one capsule
    /// when there is one; `menu` holds the ⋯ menu's rows.
    public init(
        name: String,
        handle: String?,
        status: String? = nil,
        note: String? = nil,
        action: TrayAction?,
        @ViewBuilder avatar: () -> Avatar,
        @ViewBuilder menu: () -> MenuContent
    ) {
        self.name = name
        self.handle = handle
        self.status = status
        self.note = note
        self.action = action
        self.avatar = avatar()
        self.menu = menu()
    }

    public var body: some View {
        // A lone primary leaves the X in place; with no action there is no action bar.
        TrayStack(flow: flow, actions: { _ in action.map { [$0] } ?? [] }) { _ in
            TrayPage {
                identity
            }
        }
        // The header holds only the X; the ⋯ sits on the card's padding level with it.
        .overlay(alignment: .topLeading) {
            moreButton
                .padding(TrayMetrics.padding)
        }
    }

    private var identity: some View {
        VStack(spacing: 0) {
            avatar
                .frame(width: ChatMemberTrayMetrics.avatarSize, height: ChatMemberTrayMetrics.avatarSize)
                .clipShape(Circle())
                .accessibilityHidden(true)

            Text(name)
                // SF Pro until type tokens are decided (Phase 2), as the tray's own title.
                .font(.system(size: TrayMetrics.scaled(TrayMetrics.titleSize, .title2, dynamicTypeSize), weight: TrayMetrics.titleWeight))
                .tracking(TrayMetrics.titleTracking)
                .foregroundStyle(Color.textMain)
                // Wraps rather than truncating once the text grows past the default size.
                .lineLimit(dynamicTypeSize > .large ? nil : 1)
                .padding(.top, Self.avatarToName)
                .accessibilityAddTraits(.isHeader)
                .accessibilityIdentifier("member-tray-name")

            if let handle {
                Text(handle)
                    .font(.system(size: TrayMetrics.scaled(TrayMetrics.bodySize, .subheadline, dynamicTypeSize), weight: .medium))
                    .foregroundStyle(Color.textSecondary)
                    .lineLimit(dynamicTypeSize > .large ? nil : 1)
                    .padding(.top, Self.nameToHandle)
                    .accessibilityIdentifier("member-tray-handle")
            }

            if let status {
                Text(status)
                    .font(.appTextSmall)
                    .foregroundStyle(Color.warning)
                    .padding(.top, TrayMetrics.titleToBody)
                    .accessibilityIdentifier("member-tray-restriction")
            }

            if let note {
                Text(note)
                    .font(.appTextSmall)
                    .foregroundStyle(Color.textSecondary)
                    .padding(.top, status == nil ? TrayMetrics.titleToBody : Self.statusToNote)
                    .accessibilityIdentifier("member-tray-membership-note")
            }
        }
        .multilineTextAlignment(.center)
        .frame(maxWidth: .infinity)
        // The last line keeps 36 pt above the capsule, where the stack's own gap is 24; with no
        // capsule the stack drops its gap and so does this. The 12 pt the stack puts under the
        // header stays: content pulled above the page region is clipped.
        .padding(.bottom, action == nil ? 0 : Self.identityToActions - TrayMetrics.contentToActions)
    }

    private var moreButton: some View {
        let size = TrayMetrics.closeSize
        return Menu {
            menu
        } label: {
            Image.system(.ellipsis)
                .renderingMode(.template)
                .font(.system(size: Self.moreGlyphSize, weight: .semibold))
                .foregroundStyle(Color.textMain)
                .frame(width: size, height: size)
                .background(TrayMetrics.closeFill, in: Circle())
                .frame(width: TrayMetrics.closeHitSize, height: TrayMetrics.closeHitSize)
                .contentShape(Rectangle())
        }
        .menuStyle(.button)
        .buttonStyle(TrayDimPressStyle())
        // Lays out at the circle's size, as the X does, so the tap target overhangs the padding.
        .padding(-(TrayMetrics.closeHitSize - size) / 2)
        .accessibilityLabel("More")
        .accessibilityIdentifier("member-tray-more")
    }

    // MARK: - Metrics

    private static var avatarToName: CGFloat { 14 }
    private static var nameToHandle: CGFloat { 4 }
    private static var statusToNote: CGFloat { 4 }
    private static var identityToActions: CGFloat { 36 }
    private static var moreGlyphSize: CGFloat { 15 }
}

#Preview("ChatMemberTray") {
    Color.backgroundMain
        .ignoresSafeArea()
        .tray(isPresented: .constant(true)) {
            ChatMemberTray(
                name: "Ted Livingston",
                handle: "@ted",
                status: "Restricted · 6h 12m left",
                action: TrayAction("Message") {}
            ) {
                Circle().fill(Color.textSecondary)
            } menu: {
                Button("Report", role: .destructive) {}
            }
        }
}
