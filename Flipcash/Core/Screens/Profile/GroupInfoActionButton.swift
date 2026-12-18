//
//  GroupInfoActionButton.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashCore
import FlipcashUI

/// What the joined private page's Mute button says about the viewer's mute at one instant.
nonisolated enum GroupInfoMuteButtonState: Equatable {
    /// The chat is audible, or its timed mute has lapsed.
    case unmuted
    /// A timed mute that ends at the date.
    case mutedUntil(Date)
    /// A mute with no end.
    case mutedAlways

    /// Reads the viewer's mute as of `now`; a timed mute already past is unmuted.
    init(_ mute: ConversationMuteState?, now: Date) {
        switch mute {
        case .until(let expiry) where expiry > now:
            self = .mutedUntil(expiry)
        case .until, nil:
            self = .unmuted
        case .forever:
            self = .mutedAlways
        }
    }

    /// A visible tip DM can open the tray without viewer state. Group Info waits for it.
    init?(tapping conversation: Conversation?, now: Date) {
        guard let conversation, !conversation.isHidden,
              conversation.type == .tipDm || conversation.viewerState != nil else { return nil }
        self.init(conversation.viewerState?.mute, now: now)
    }

    /// Whether a tap unmutes rather than opening the duration tray.
    var isMuted: Bool {
        switch self {
        case .unmuted:                  false
        case .mutedUntil, .mutedAlways: true
        }
    }

    /// The label under the button.
    var title: String {
        switch self {
        case .unmuted:                "Mute"
        case .mutedUntil(let expiry): "Until \(expiry.formattedRelatively(useTimeForToday: true))"
        case .mutedAlways:            "Muted"
        }
    }

    /// What VoiceOver reads for the button.
    var accessibilityLabel: String {
        switch self {
        case .unmuted:                "Mute"
        case .mutedUntil(let expiry): "Muted until \(expiry.formattedRelatively(useTimeForToday: true))"
        case .mutedAlways:            "Muted"
        }
    }

    /// What a tap does, read after the label while muted.
    var accessibilityHint: String? {
        isMuted ? "Unmutes" : nil
    }
}

/// One of the joined private page's actions: a glass capsule with its icon and a label beneath,
/// tinted amber while it reports a state that will lapse.
struct GroupInfoActionButton: View {

    let title: String
    let icon: Image
    var isTinted = false
    /// Person profiles let the label grow within the available width.
    var wrapsLabel = false
    let action: () -> Void

    var body: some View {
        Button(action: action) {
            VStack(spacing: Metrics.labelGap) {
                icon
                    .renderingMode(.template)
                    .resizable()
                    .scaledToFit()
                    .frame(width: Metrics.iconSize, height: Metrics.iconSize)
                    .frame(width: Metrics.capsuleWidth, height: Metrics.capsuleHeight)
                    .modifier(ActionGlass(isTinted: isTinted))
                ZStack {
                    Text(title)
                        .font(.default(size: 14, weight: .medium))
                        .lineLimit(wrapsLabel ? nil : 1)
                        .fixedSize(horizontal: !wrapsLabel, vertical: true)
                        // A new title is a new view, so it fades in over the old one where it
                        // stands instead of the one label sliding between two widths.
                        .id(title)
                        .transition(.opacity)
                }
                .frame(width: wrapsLabel ? nil : Metrics.columnWidth)
            }
            .foregroundStyle(isTinted ? Color.warning : Color.textMain)
            .frame(minWidth: Metrics.columnWidth, maxWidth: wrapsLabel ? nil : Metrics.columnWidth)
            .contentShape(Rectangle())
        }
        .buttonStyle(.plain)
    }

    /// The drawn button's metrics (node 16064:3026).
    enum Metrics {
        /// The width each button claims in the row.
        static let columnWidth: CGFloat = 88
        /// Space between two buttons in the row.
        static let columnGap: CGFloat = 24
        static let capsuleWidth: CGFloat = 80
        static let capsuleHeight: CGFloat = 56
        static let iconSize: CGFloat = 24
        static let labelGap: CGFloat = 8
        /// How long a changed label takes to fade over the old one.
        static let labelFade: TimeInterval = 0.25
    }
}

/// Liquid Glass on iOS 26, tinted with the warning colour at 30% when muted; the shipped material
/// fallback before it.
private struct ActionGlass: ViewModifier {

    let isTinted: Bool

    func body(content: Content) -> some View {
        if #available(iOS 26, *) {
            content
                .glassEffect(isTinted ? .regular.tint(Color.warning.opacity(0.3)).interactive() : .regular.interactive(), in: .capsule)
        } else {
            content
                .background(isTinted ? AnyShapeStyle(Color.warning.opacity(0.3)) : AnyShapeStyle(.ultraThinMaterial), in: Capsule())
        }
    }
}

/// The page's Mute button: opens the duration tray while the chat is audible, and unmutes in one
/// tap while it is muted.
struct GroupInfoMuteButton: View {

    let conversationID: ConversationID
    /// Allows the deadline to wrap on a person profile.
    var wrapsLabel = false
    /// Opens the shipped duration tray.
    let onMute: () -> Void

    @Environment(ConversationController.self) private var conversationController
    @Environment(SessionContainer.self) private var sessionContainer

    /// The instant the state is read against, moved on when a timed mute lapses with no event.
    @State private var now = Date.now
    @State private var isUnmuting = false

    private var conversation: Conversation? {
        conversationController.conversation(withID: conversationID)
    }

    private var state: GroupInfoMuteButtonState {
        GroupInfoMuteButtonState(conversation?.viewerState?.mute, now: now)
    }

    private var muteExpiry: Date? {
        guard case .until(let expiry) = conversation?.viewerState?.mute else { return nil }
        return expiry
    }

    var body: some View {
        let state = state
        GroupInfoActionButton(
            title: state.title,
            icon: Image.icon(.bell2Off),
            isTinted: state.isMuted,
            wrapsLabel: wrapsLabel,
            action: tap
        )
        .disabled(isUnmuting)
        // Opacity alone, with no bounce: nothing moves, so the same fade serves Reduce Motion.
        .animation(.spring(duration: GroupInfoActionButton.Metrics.labelFade, bounce: 0), value: state)
        .accessibilityLabel(state.accessibilityLabel)
        .accessibilityHint(state.accessibilityHint ?? "")
        .accessibilityAddTraits(state.isMuted ? .isSelected : [])
        .accessibilityIdentifier("chat-profile-mute")
        .task(id: muteExpiry) {
            now = .now
            guard let muteExpiry, muteExpiry > .now else { return }
            try? await Task.sleep(for: .seconds(muteExpiry.timeIntervalSinceNow))
            guard !Task.isCancelled else { return }
            now = .now
        }
    }

    private func tap() {
        let instant = Date.now
        guard !isUnmuting, let state = GroupInfoMuteButtonState(tapping: conversation, now: instant) else { return }
        now = instant
        if state.isMuted {
            Task { await unmute() }
        } else {
            onMute()
        }
    }

    /// The tray's own unmute, made here because the tray is only for picking a duration.
    private func unmute() async {
        isUnmuting = true
        defer { isUnmuting = false }
        let chatType = conversation?.type
        do {
            try await conversationController.unmute([conversationID])
            Analytics.chatUnmuted(chatType: chatType, error: nil)
        } catch {
            Analytics.chatUnmuted(chatType: chatType, error: error)
            sessionContainer.session.dialogItem = .error(
                title: "Something Went Wrong",
                subtitle: "We were unable to unmute this chat. Please try again"
            )
            ErrorReporting.captureError(error, reason: "Failed to unmute chat")
        }
    }
}
