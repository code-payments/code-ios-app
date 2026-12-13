//
//  RecipientRow.swift
//  Flipcash
//

import SwiftUI
import UIKit
import FlipcashCore
import FlipcashUI

/// Where a row's trailing accessory sits.
enum RecipientRowAccessoryPlacement {
    /// Centered in a full-height trailing column; the subtitle stays in the
    /// column beside it.
    case trailingColumn
    /// On the title's line (Messages/Mail style); the subtitle spans the row's
    /// full width below — the merged conversation feed.
    case titleLine
}

/// The chrome every conversation row shares: a full-row button with avatar,
/// title/subtitle, and an accessory. Used by the Tips conversations list.
struct RecipientRowScaffold<Trailing: View>: View {

    let avatarID: String
    let title: String
    /// The preview line. Attributed so a caller can style part of it — the
    /// empty-chat placeholder is italic, and a chat's preview sets its author in bold.
    let subtitle: AttributedString?
    let imageData: Data?
    var blurhash: String? = nil
    var accessoryPlacement: RecipientRowAccessoryPlacement = .trailingColumn
    /// The viewer's mute on this chat, drawn right after the title. The mute rather than a
    /// muted flag — ``MuteBell`` owns the countdown, because a timed one lapses with nothing sent.
    var mute: ConversationMuteState? = nil
    /// Select mode: nil outside it; otherwise whether this row is picked. A leading circle shows it
    /// and the row tints while picked.
    var selection: Bool? = nil
    /// Whether a new subtitle cross-fades in. Off for a line that follows typing, such as a search snippet.
    var animatesSubtitle = true
    /// How many lines the subtitle may take before it ends in an ellipsis.
    var subtitleLineLimit = 2
    let accessibilityLabel: String
    let onTap: () -> Void
    @ViewBuilder let trailing: Trailing

    /// Set by ``View/recipientRowPressHighlight(isEnabled:)`` on the list row around this one.
    @Environment(\.recipientRowPressHandler) private var pressHandler

    var body: some View {
        let isSelecting = selection != nil
        if let pressHandler {
            Button {
                if !isSelecting { pressHandler() }
                onTap()
            } label: {
                content(isSelecting: isSelecting)
            }
            .recipientRowChrome(
                accessibilityLabel: accessibilityLabel,
                isSelecting: isSelecting,
                isSelected: selection == true,
                press: pressHandler
            )
            .accessibilityAddTraits(selection == true ? .isSelected : [])
        } else {
            Button(action: onTap) {
                content(isSelecting: isSelecting)
            }
            .recipientRowChrome(
                accessibilityLabel: accessibilityLabel,
                isSelecting: isSelecting,
                isSelected: selection == true
            )
            .accessibilityAddTraits(selection == true ? .isSelected : [])
        }
    }

    private func content(isSelecting: Bool) -> some View {
        // Always laid out, never inserted: an inserted circle with a move transition slid on its
        // own while the content beside it jumped.
        RecipientRowSelectReveal(progress: isSelecting ? 1 : 0) {
            RecipientRowSelectCircle(isSelected: selection == true)
                .opacity(isSelecting ? 1 : 0)
                .accessibilityHidden(!isSelecting)
            RecipientRowBody(
                avatarID: avatarID,
                title: title,
                subtitle: subtitle,
                imageData: imageData,
                blurhash: blurhash,
                accessoryPlacement: accessoryPlacement,
                mute: mute,
                animatesSubtitle: animatesSubtitle,
                subtitleLineLimit: subtitleLineLimit
            ) {
                trailing
            }
        }
        // Inside the row: a List cell doesn't reliably pick up an animation set on the List.
        .animation(.smooth(duration: 0.3), value: isSelecting)
    }
}

/// A list row's press. A reference, so a press redraws only the fill that reads it and leaves
/// the row's value alone: after a scroll, a changed row makes the `List` swap the row's cell,
/// which cancels the touch and drops the tap.
@MainActor @Observable
final class RecipientRowPress {
    var isPressed = false {
        didSet { if isPressed { fades = true } }
    }
    /// `isPressed` drops on release, so the tap sets this to hold the fill into the push.
    private(set) var isOpening = false
    /// Whether the fill fades when it lets go. ``clear()`` turns it off, so a row leaving the screen
    /// or entering select mode drops its fill at once; the next touch or tap turns it back on.
    private(set) var fades = true

    /// How long a tap holds the fill before it fades, counted from the tap. The hold and the fade
    /// together end within a push, so the fill is gone before the user can come back. The hold ends
    /// on this timer, so it doesn't rely on the row's `onAppear` or `onDisappear` to clear it.
    static let openingHold: Duration = .milliseconds(60)

    /// Starts a timer on the hold's clock: the returned sleep ends the given time after this call,
    /// however late it starts.
    @ObservationIgnored private let startTimer: @Sendable (Duration) -> @Sendable () async throws -> Void
    /// The pending end of the current hold, so a test can wait for it.
    @ObservationIgnored private(set) var openingExpiry: Task<Void, Never>?

    /// Times the hold on `clock`.
    init<C: Clock<Duration>>(clock: C = ContinuousClock()) {
        startTimer = { duration in
            let deadline = clock.now.advanced(by: duration)
            return { try await clock.sleep(until: deadline, tolerance: nil) }
        }
    }

    /// Holds the fill for ``openingHold`` from now, restarting the hold if one is already running.
    func open() {
        openingExpiry?.cancel()
        fades = true
        isOpening = true
        // The deadline is set here because the task first runs only after the push's own work on
        // the main thread, which can outlast the whole hold.
        let holdEnds = startTimer(Self.openingHold)
        openingExpiry = Task { [weak self] in
            try? await holdEnds()
            // A cancelled hold was replaced or cleared, and must not end the hold after it.
            guard !Task.isCancelled, let self else { return }
            self.isOpening = false
        }
    }

    /// Drops the press and any hold without starting a fade. A fade already running plays out.
    func clear() {
        openingExpiry?.cancel()
        openingExpiry = nil
        fades = false
        isPressed = false
        isOpening = false
    }
}

/// Tells the list row around a conversation row that its tap landed and the row's action ran.
struct RecipientRowPressHandler {
    let press: RecipientRowPress
    /// Off in select mode, where a tap picks the row instead of opening it.
    let isEnabled: Bool

    func callAsFunction() {
        press.open()
    }
}

extension EnvironmentValues {
    /// Nil unless a list row asked to highlight presses, so other rows keep the plain button.
    @Entry var recipientRowPressHandler: RecipientRowPressHandler? = nil
}

/// Fills a list row edge to edge while its conversation row is pressed, and keeps the fill into
/// the push the tap starts. Set on the row's own background, so it covers the whole cell behind
/// the content without changing the row's insets.
struct RecipientRowPressHighlight: ViewModifier {

    /// Off in select mode, where a tap picks the row instead of opening it.
    let isEnabled: Bool

    @State private var press = RecipientRowPress()

    /// A darker grey than ``Color/fillSubtle`` in light mode, where `fillSubtle` reads as white.
    static let fill = Color(light: .fillSelected, dark: .fillSubtle)

    /// Whether the fill draws.
    static func showsFill(isPressed: Bool, isOpening: Bool, isEnabled: Bool) -> Bool {
        isEnabled && (isPressed || isOpening)
    }

    /// How long the fill takes to fade once it lets go.
    static let fadeOut: Duration = .milliseconds(180)

    /// How the fill moves to `showsFill`: at once when it comes on, so a touch lands even mid-fade,
    /// and with an ease-out when it goes, unless `fades` is off. An opacity change, so it stays
    /// under Reduce Motion.
    static func fillAnimation(showsFill: Bool, fades: Bool) -> Animation? {
        showsFill || !fades ? nil : .easeOut(duration: fadeOut / .seconds(1))
    }

    // Reads no press state, so a press doesn't redraw the row.
    func body(content: Content) -> some View {
        let handler = RecipientRowPressHandler(press: press, isEnabled: isEnabled)
        content
            .environment(\.recipientRowPressHandler, handler)
            .gesture(RecipientRowTouchDown { [press] isPressed in
                // Lift and reset both report a release.
                if press.isPressed != isPressed { press.isPressed = isPressed }
            })
            .listRowBackground(RecipientRowBackground(isSelected: false, press: handler))
            .onAppear { press.clear() }
            .onDisappear { press.clear() }
            .onChange(of: isEnabled) { press.clear() }
    }
}

/// A conversation row's list background: the row fill while picked in select mode, else the press
/// fill when the row has one, else clear. The row's chrome sets it as well as the press modifier,
/// because which of the two `listRowBackground`s a `List` keeps depends on the call site.
///
/// The press fill stays mounted and only its opacity changes, so it can fade out and a new touch
/// can bring it back at once mid-fade. The animation sits on the fill alone, so picking a row in
/// select mode still swaps its background without one.
private struct RecipientRowBackground: View {
    let isSelected: Bool
    let press: RecipientRowPressHandler?

    var body: some View {
        if isSelected {
            Color.backgroundRow
        } else if let press {
            let showsFill = RecipientRowPressHighlight.showsFill(
                isPressed: press.press.isPressed,
                isOpening: press.press.isOpening,
                isEnabled: press.isEnabled
            )
            // The view's opacity, not `Color.opacity`: animations add up, so a touch mid-fade would
            // stack what's left of the fade on the fill's alpha and draw it darker than the fill.
            // A view's opacity stops at 1.
            Rectangle()
                .fill(RecipientRowPressHighlight.fill)
                .opacity(showsFill ? 1 : 0)
                .animation(
                    RecipientRowPressHighlight.fillAnimation(showsFill: showsFill, fades: press.press.fades),
                    value: showsFill
                )
        } else {
            Color.clear
        }
    }
}

/// Reports a finger landing on a row and leaving it as soon as UIKit sees the touch. A `List`'s
/// scroll view holds touches about 150ms before its buttons see them, so a quick tap lifts before
/// `ButtonStyle.Configuration.isPressed` turns on and the fill would never show.
private struct RecipientRowTouchDown: UIGestureRecognizerRepresentable {

    let onPress: (Bool) -> Void

    func makeUIGestureRecognizer(context: Context) -> RecipientRowTouchDownRecognizer {
        RecipientRowTouchDownRecognizer(onPress: onPress)
    }

    func updateUIGestureRecognizer(_ recognizer: RecipientRowTouchDownRecognizer, context: Context) {
        recognizer.onPress = onPress
    }
}

/// Watches touches without ever recognizing, so the row's tap, its swipe actions and context menu,
/// and the list's scroll all still get them. The press ends when the finger lifts, or when a pan
/// (scroll, swipe actions) or a long press (context menu) takes the touch over.
final class RecipientRowTouchDownRecognizer: UIGestureRecognizer {

    var onPress: (Bool) -> Void

    init(onPress: @escaping (Bool) -> Void) {
        self.onPress = onPress
        super.init(target: nil, action: nil)
        cancelsTouchesInView = false
        delaysTouchesBegan = false
        delaysTouchesEnded = false
    }

    override func touchesBegan(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesBegan(touches, with: event)
        onPress(true)
    }

    override func touchesEnded(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesEnded(touches, with: event)
        onPress(false)
        state = .failed
    }

    override func touchesCancelled(_ touches: Set<UITouch>, with event: UIEvent) {
        super.touchesCancelled(touches, with: event)
        onPress(false)
        state = .failed
    }

    override func reset() {
        super.reset()
        onPress(false)
    }

    override func canPrevent(_ preventedGestureRecognizer: UIGestureRecognizer) -> Bool {
        false
    }

    /// Only a pan or a long press ends the press early. By default any recognizer that wins
    /// fails this one, and SwiftUI's own touch recognizer on the row wins on touch-down.
    override func canBePrevented(by preventingGestureRecognizer: UIGestureRecognizer) -> Bool {
        preventingGestureRecognizer is UIPanGestureRecognizer
            || preventingGestureRecognizer is UILongPressGestureRecognizer
    }
}

extension View {
    /// A conversation list row's background: clear, filled while the row is pressed or opening.
    /// Put it on the row in the `List` in place of `.listRowBackground(Color.clear)`.
    func recipientRowPressHighlight(isEnabled: Bool = true) -> some View {
        modifier(RecipientRowPressHighlight(isEnabled: isEnabled))
    }
}

/// Lays out select mode's circle and the row content beside it from one `progress`: 0 outside
/// select mode, 1 in it. Takes exactly two subviews, the circle then the content.
///
/// Animating `progress` lays the whole row out again on every frame, so avatar, title, subtitle,
/// and trailing content slide right as one block. The circle stays at the leading edge and fades
/// in with the same animation. Animating a slot's width instead let each `Text` re-truncate and
/// cross-fade on its own.
private struct RecipientRowSelectReveal: Layout {

    var progress: CGFloat

    var animatableData: CGFloat {
        get { progress }
        set { progress = newValue }
    }

    private var offset: CGFloat { RecipientRowMetrics.selectSlot * progress }

    func sizeThatFits(proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) -> CGSize {
        let content = subviews[1].sizeThatFits(
            ProposedViewSize(width: proposal.width.map { max(0, $0 - offset) }, height: proposal.height)
        )
        let circle = subviews[0].sizeThatFits(.unspecified)
        return CGSize(width: offset + content.width, height: max(content.height, circle.height))
    }

    func placeSubviews(in bounds: CGRect, proposal: ProposedViewSize, subviews: Subviews, cache: inout ()) {
        subviews[0].place(
            at: CGPoint(x: bounds.minX, y: bounds.midY),
            anchor: .leading,
            proposal: .unspecified
        )
        subviews[1].place(
            at: CGPoint(x: bounds.minX + offset, y: bounds.minY),
            anchor: .topLeading,
            proposal: ProposedViewSize(width: max(0, bounds.width - offset), height: bounds.height)
        )
    }
}

/// Select mode's leading circle: the same 22pt outline and filled check as Select People.
private struct RecipientRowSelectCircle: View {

    let isSelected: Bool

    var body: some View {
        // One image whose symbol swaps, so a tap changes the circle in place. Two images in an
        // if/else would be two views, and the tap would swap one for the other instead of the symbol.
        Image(systemName: isSelected ? "checkmark.circle.fill" : "circle")
            .font(.system(size: 22))
            // A white check on the unread blue, the selection colour the design uses.
            .symbolRenderingMode(isSelected ? .palette : .monochrome)
            .foregroundStyle(
                isSelected ? Color.textMain : Color.textSecondary,
                Color.unreadIndicator
            )
            .contentTransition(.symbolEffect(.replace))
    }
}

/// The visual content of a conversation row: avatar, title/subtitle, and an
/// accessory placed per `accessoryPlacement`.
struct RecipientRowBody<Trailing: View>: View {

    let avatarID: String
    let title: String
    let subtitle: AttributedString?
    let imageData: Data?
    var blurhash: String? = nil
    var accessoryPlacement: RecipientRowAccessoryPlacement = .trailingColumn
    var mute: ConversationMuteState? = nil
    /// Whether a new subtitle cross-fades in.
    var animatesSubtitle = true
    /// How many lines the subtitle may take before it ends in an ellipsis.
    var subtitleLineLimit = 2
    @ViewBuilder let trailing: Trailing

    var body: some View {
        HStack(spacing: RecipientRowMetrics.avatarGap) {
            ContactAvatarView(
                id: avatarID,
                displayName: title,
                imageData: imageData,
                blurhash: blurhash,
                size: RecipientRowMetrics.avatarSize
            )
            VStack(alignment: .leading, spacing: 3) {
                HStack(alignment: .top, spacing: 6) {
                    // Beside the title, as in the transcript's title bar: the mute belongs to the
                    // chat, and the title names it. A long title truncates; the bell never does.
                    HStack(spacing: 0) {
                        Text(title)
                            .font(.appTextMedium)
                            .foregroundStyle(Color.textMain)
                            .lineLimit(1)
                        MuteBell(mute, leadingGap: 6)
                            .fixedSize()
                    }
                    if accessoryPlacement == .titleLine {
                        Spacer(minLength: 12)
                        trailing
                    }
                }
                if let subtitle {
                    Text(subtitle)
                        .font(.default(size: 14, weight: .regular))
                        .foregroundStyle(Color.textSecondary)
                        .tracking(0.16)
                        .lineLimit(subtitleLineLimit)
                        .contentTransition(.opacity)
                        .transition(.opacity)
                }
            }
            // Cross-fade the subtitle when it changes — notably the "Typing…" ⇄ last-message swap, but
            // also a fresh message preview replacing the previous one.
            .animation(animatesSubtitle ? .easeInOut(duration: 0.2) : nil, value: subtitle)
            if accessoryPlacement == .trailingColumn {
                Spacer(minLength: 12)
                trailing
            }
        }
        .contentShape(Rectangle())
    }
}

/// The avatar column every conversation row shares; a row above the chats lines up with it.
nonisolated enum RecipientRowMetrics {
    /// The avatar's diameter.
    static let avatarSize: CGFloat = 52
    /// The space between the avatar and the text.
    static let avatarGap: CGFloat = 12
    /// Select mode's circle plus the gap after it: the width the row's content moves right by.
    static let selectSlot: CGFloat = 22 + 12
}

private extension View {
    /// Row chrome shared by every conversation row: list insets, clear
    /// background, separator tint, and single-element button accessibility.
    func recipientRowChrome(
        accessibilityLabel: String,
        isSelecting: Bool = false,
        isSelected: Bool = false,
        press: RecipientRowPressHandler? = nil
    ) -> some View {
        self
            .buttonStyle(.plain)
            .listRowInsets(EdgeInsets(top: 14, leading: 20, bottom: 14, trailing: 20))
            // Starts where the title does, past the avatar and its gap, and past the select circle
            // while select mode has moved the content right.
            .alignmentGuide(.listRowSeparatorLeading) { _ in
                RecipientRowMetrics.avatarSize + RecipientRowMetrics.avatarGap
                    + (isSelecting ? RecipientRowMetrics.selectSlot : 0)
            }
            // A picked row in select mode takes the row fill; otherwise rows sit on the screen.
            .listRowBackground(RecipientRowBackground(isSelected: isSelected, press: press))
            .listRowSeparatorTint(.rowSeparator)
            .accessibilityElement(children: .ignore)
            .accessibilityLabel(Text(accessibilityLabel))
            .accessibilityAddTraits(.isButton)
    }
}

/// A row's trailing accessory: the last activity's time (or an "Unknown Contact" pill), followed
/// by the row's unread mark: a count pill, a dot, or nothing.
struct RecipientRowAccessory: View {

    let timestamp: Date
    let isUnknown: Bool
    let unreadMark: ChatRowUnreadMark

    var body: some View {
        HStack(spacing: spacing) {
            if isUnknown {
                Text("Unknown Contact")
                    .fixedSize(horizontal: true, vertical: false)
                    .pill()
            } else {
                Text(timestamp.formattedChatListTime())
                    .font(.default(size: 14, weight: .regular))
                    .foregroundStyle(unreadMark.isUnread ? Color.unreadIndicator : Color.textSecondary)
            }
            switch unreadMark {
            case .none:
                EmptyView()
            case .dot:
                Circle()
                    .fill(Color.unreadIndicator)
                    .frame(width: 9, height: 9)
            case .count(let count):
                UnreadCountPill(count: count)
            }
        }
    }

    /// The design sets the count pill 4 pt off the time (node 10329:8245); the dot keeps 6.
    private var spacing: CGFloat {
        switch unreadMark {
        case .count:        4
        case .none, .dot:   6
        }
    }
}

/// The unread count in a blue capsule, its digits in the page colour; "99+" above 99.
private struct UnreadCountPill: View {

    let count: Int

    /// 18 pt at the default text size, scaled as `AppFont` scales so a single digit stays round.
    @ScaledMetric(relativeTo: .body) private var side: CGFloat = 18

    var body: some View {
        Text(UnreadCountLabel.text(for: count))
            .font(.appTextHeading)
            .tracking(-0.72)
            .foregroundStyle(Color.backgroundMain)
            .lineLimit(1)
            .fixedSize()
            .padding(.horizontal, 4)
            .frame(minWidth: side, minHeight: side)
            .background(Color.unreadIndicator, in: .capsule)
    }
}
