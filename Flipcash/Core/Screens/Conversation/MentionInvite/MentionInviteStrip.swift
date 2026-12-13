//
//  MentionInviteStrip.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import FlipcashCore
import FlipcashUI

/// The composer-docked Liquid Glass strip that offers a DM invite to a non-member @mentioned in a
/// group message, without dropping the keyboard.
///
/// Free and existing-DM invites send inline inside the button (spinner → checkmark → next person or
/// collapse). Paid invites show the start-chat fee and open ``MentionInviteTray`` only when the
/// sender taps `View Invite`.
struct MentionInviteStrip: View {

    let offers: MentionInviteOffers
    let offer: MentionInviteOffer

    @Environment(\.barCardCollapsed) private var collapsed
    @Environment(\.accessibilityReduceMotion) private var reduceMotion

    @State private var shakePhase: Double = 0
    @State private var errorHapticTrigger = 0

    /// The margin around the strip's glass card, matching ``ComposerReplyStrip`` and the composer
    /// row below it so every bar surface shares one edge.
    private static let inset: CGFloat = 12
    private static let shape = RoundedRectangle(cornerRadius: BarMetrics.cornerRadius)

    private var isPaid: Bool {
        offer.route == .paidStart
    }

    private var isBusy: Bool {
        offer.phase == .sending || offer.phase == .sent
    }

    private var subtitle: String {
        if let amount = offer.payment?.amount {
            return "\(amount.formatted()) to start a chat"
        }
        return MentionInviteOffers.Copy.notInGroup
    }

    private var baseTitle: String {
        isPaid ? MentionInviteOffers.Copy.viewInvite : MentionInviteOffers.Copy.sendInvite
    }

    private var activeTitle: String {
        !isPaid && offer.failure != nil ? MentionInviteOffers.Copy.tryAgain : baseTitle
    }

    private var buttonState: ButtonState {
        guard !isPaid else { return .normal }
        return switch offer.phase {
        case .sending: .loading
        case .sent: .success
        case .ready, .paymentUnknown, .paymentSent: .normal
        }
    }

    var body: some View {
        ZStack {
            ViewThatFits(in: .horizontal) {
                compactRow
                expandedStack
            }
            .id(offer.key)
            .transition(.opacity)
        }
        .animation(ChatMotion.reflow.animation, value: offer.key)
        .frame(maxWidth: .infinity, minHeight: BarMetrics.contentHeight, alignment: .leading)
        .clipShape(Self.shape)
        .modifier(BarCardGlass(id: .reply))
        .padding(.horizontal, Self.inset)
        .padding(.top, collapsed ? 0 : Self.inset)
        .padding(.bottom, collapsed ? 0 : Self.inset - BarMetrics.contentPadding)
        .task(id: offer.key) {
            await offer.payment?.prewarm()
        }
        .sensoryFeedback(.error, trigger: errorHapticTrigger)
        .task(id: offer.failure) {
            guard !isPaid, offer.failure != nil else {
                stopShake()
                return
            }
            // Play announcement, haptic, and shake once per failure even if the strip yields and remounts.
            guard !offer.hasPlayedFailure else { return }
            offer.hasPlayedFailure = true
            errorHapticTrigger += 1
            AccessibilityNotification.Announcement(MentionInviteOffers.Copy.failure).post()
            if !reduceMotion {
                withAnimation(.linear(duration: 0.4)) {
                    shakePhase += 1
                }
            }
        }
        .accessibilityElement(children: .contain)
        .accessibilityIdentifier("mention-invite-strip")
    }

    private var compactRow: some View {
        HStack(alignment: .center, spacing: 8) {
            textColumn(fixedWidth: true)
                .padding(.vertical, 4)
            Spacer(minLength: 4)
            HStack(alignment: .center, spacing: 0) {
                primaryButton(compact: true)
                closeButton
            }
        }
        .padding(.leading, 14)
        .padding(.vertical, 4)
    }

    private var expandedStack: some View {
        VStack(alignment: .leading, spacing: 10) {
            HStack(alignment: .center, spacing: 8) {
                textColumn(fixedWidth: false)
                    .frame(maxWidth: .infinity, alignment: .leading)
                closeButton
                    .padding(.trailing, -14)
                    .padding(.vertical, -5)
            }
            primaryButton(compact: false)
        }
        .padding(.horizontal, 14)
        .padding(.top, 10)
        .padding(.bottom, 12)
    }

    private func textColumn(fixedWidth: Bool) -> some View {
        VStack(alignment: .leading, spacing: 2) {
            Text("@\(offer.typedName)")
                .font(.default(size: 15, weight: .semibold))
                .foregroundStyle(Color.textMain)
                .lineLimit(1)
                .fixedSize(horizontal: fixedWidth, vertical: false)
            Text(subtitle)
                .font(.default(size: 13, weight: .regular))
                .foregroundStyle(Color.textSecondary)
                .lineLimit(fixedWidth ? 1 : 2)
                .fixedSize(horizontal: fixedWidth, vertical: false)
        }
        .accessibilityElement(children: .combine)
        .accessibilityLabel("@\(offer.typedName), \(subtitle)")
    }

    @ViewBuilder
    private func primaryButton(compact: Bool) -> some View {
        let button = Button(action: performPrimary) {
            ZStack {
                // Keeps the wider title's width locked across loading, success, and retry states.
                Text(baseTitle)
                    .lineLimit(1)
                    .hidden()
                    .accessibilityHidden(true)
                if !isPaid, offer.failure != nil {
                    Text(MentionInviteOffers.Copy.tryAgain)
                        .lineLimit(1)
                        .hidden()
                        .accessibilityHidden(true)
                }
                ButtonStateLabel(activeTitle, state: buttonState)
                    .id(activeTitle)
            }
        }
        .disabled(isPaid ? offers.presented != nil : offer.phase != .ready)
        .modifier(StripShake(phase: shakePhase, distance: 6, count: 3))
        .accessibilityLabel(activeTitle)
        .accessibilityIdentifier("mention-invite-strip-action")

        if compact {
            button
                .buttonStyle(StripCapsuleButtonStyle())
                .fixedSize(horizontal: true, vertical: false)
        } else {
            button
                .buttonStyle(.filledCompact)
        }
    }

    private var closeButton: some View {
        Button {
            offers.finish(offer)
        } label: {
            Image.icon(.crossMedium)
                .iconSize(16)
                .foregroundStyle(Color.textSecondary)
                .frame(width: 44, height: 44)
                .contentShape(.rect)
        }
        .buttonStyle(.plain)
        .disabled(isBusy)
        .opacity(isBusy ? 0.25 : 1)
        .accessibilityLabel("Close")
        .accessibilityIdentifier("mention-invite-strip-close")
    }

    private func performPrimary() {
        stopShake()
        if isPaid {
            offers.openTray(for: offer)
        } else {
            Task { await offers.sendFree(offer) }
        }
    }

    private func stopShake() {
        var transaction = Transaction()
        transaction.disablesAnimations = true
        withTransaction(transaction) {
            shakePhase += 1
        }
    }
}

/// Compact inline capsule matching ``JoinRequestCapsuleStyle`` proportions (32pt pill in a ~52pt
/// glass strip) while preserving a 44pt vertical tap target and `.filledCompact`'s subtle disabled
/// fill for ``ButtonStateLabel``'s spinner and checkmark.
private struct StripCapsuleButtonStyle: ButtonStyle {
    @Environment(\.isEnabled) private var isEnabled

    func makeBody(configuration: Configuration) -> some View {
        configuration.label
            .font(.appTextSmall)
            .lineLimit(1)
            .minimumScaleFactor(0.8)
            .padding(.horizontal, 14)
            .foregroundStyle(isEnabled ? Color.textAction : Color.textMain.opacity(0.2))
            .frame(height: 32)
            .background(Capsule().fill(isEnabled ? Color.action : Color.action.opacity(0.1)))
            .padding(.vertical, 6)
            .contentShape(.rect)
            .buttonPress(isPressed: configuration.isPressed)
    }
}

/// Decaying horizontal shake for a failed inline send, matching ``TrayActionButton``'s motion.
private struct StripShake: GeometryEffect {

    var phase: Double
    let distance: CGFloat
    let count: Int

    nonisolated var animatableData: Double {
        get { phase }
        set { phase = newValue }
    }

    nonisolated func effectValue(size: CGSize) -> ProjectionTransform {
        let progress = phase - phase.rounded(.down)
        let swing = sin(progress * Double(count) * 2 * .pi) * (1 - progress)
        return ProjectionTransform(CGAffineTransform(translationX: distance * swing, y: 0))
    }
}
