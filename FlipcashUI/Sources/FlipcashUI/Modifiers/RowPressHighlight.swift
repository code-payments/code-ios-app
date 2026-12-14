//
//  RowPressHighlight.swift
//  FlipcashUI
//

import SwiftUI
import UIKit

/// A tappable row's press: whether a finger is on it, and whether a tap is holding its fill into
/// the push or sheet it started.
///
/// A reference, so a press redraws only the fill that reads it and leaves the row's value alone:
/// after a scroll, a changed row makes the `List` swap the row's cell, which cancels the touch and
/// drops the tap.
@MainActor @Observable
public final class RowPress {

    /// Whether a finger is on the row.
    public var isPressed = false {
        didSet { if isPressed { fades = true } }
    }
    /// Whether a tap is holding the fill after the finger lifted.
    ///
    /// `isPressed` drops on release, so the tap sets this to hold the fill into the push.
    public private(set) var isOpening = false
    /// Whether the fill fades when it lets go.
    ///
    /// ``clear()`` turns it off, so a row leaving the screen or turning disabled drops its fill at
    /// once; the next touch or tap turns it back on.
    public private(set) var fades = true

    /// How long a tap holds the fill before it fades, counted from the tap.
    ///
    /// The hold and the fade together end within a push, so the fill is gone before the user can
    /// come back. The hold ends on this timer, so it doesn't rely on the row's `onAppear` or
    /// `onDisappear` to clear it.
    public static let openingHold: Duration = .milliseconds(60)

    /// Starts a timer on the hold's clock: the returned sleep ends the given time after this call,
    /// however late it starts.
    @ObservationIgnored private let startTimer: @Sendable (Duration) -> @Sendable () async throws -> Void
    /// The pending end of the current hold, so a test can wait for it.
    @ObservationIgnored private(set) var openingExpiry: Task<Void, Never>?

    /// Creates a press whose hold is timed on `clock`.
    public init<C: Clock<Duration>>(clock: C = ContinuousClock()) {
        startTimer = { duration in
            let deadline = clock.now.advanced(by: duration)
            return { try await clock.sleep(until: deadline, tolerance: nil) }
        }
    }

    /// Holds the fill for ``openingHold`` from now, restarting the hold if one is already running.
    public func open() {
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
    public func clear() {
        openingExpiry?.cancel()
        openingExpiry = nil
        fades = false
        isPressed = false
        isOpening = false
    }
}

/// Tells the highlighted row around a button that its tap landed and the button's action ran.
public struct RowPressHandler {
    /// The row's press.
    public let press: RowPress
    /// Whether the row draws a fill at all: off for a disabled row, or in a mode where a tap
    /// picks the row instead of opening it.
    public let isEnabled: Bool

    /// Creates a handler for `press`.
    public init(press: RowPress, isEnabled: Bool) {
        self.press = press
        self.isEnabled = isEnabled
    }

    /// Holds the row's fill into whatever the tap opens.
    public func callAsFunction() {
        press.open()
    }
}

extension EnvironmentValues {
    /// The press of the highlighted row around this view; nil outside one, so a row's button
    /// behaves as a plain button.
    @Entry public var rowPressHandler: RowPressHandler? = nil
}

/// Where a row's press fill draws.
public enum RowPressSurface {
    /// In a `List` row's background, over `resting`, the colour the row shows when it isn't pressed.
    case listRow(resting: Color = .clear)
    /// Behind the row in a stack, widened by `bleed` on each side to reach the container's edges.
    case inline(bleed: CGFloat = 0)
}

/// Which touches light a row.
public enum RowPressSource {
    /// A touch anywhere on the row.
    case row
    /// Only a touch on the view marked ``SwiftUI/View/rowPressSource()``, for a row whose other
    /// controls must not light it.
    case manual
}

/// The press fill's colour, timing, and rules, shared by every highlighted row.
public enum RowPressHighlight {

    /// A darker grey than ``SwiftUI/Color/fillSubtle`` in light mode, where `fillSubtle` reads as white.
    public static let fill = Color(light: .fillSelected, dark: .fillSubtle)

    /// How long the fill takes to fade once it lets go.
    public static let fadeOut: Duration = .milliseconds(180)

    /// Whether the fill draws.
    public static func showsFill(isPressed: Bool, isOpening: Bool, isEnabled: Bool) -> Bool {
        isEnabled && (isPressed || isOpening)
    }

    /// How the fill moves to `showsFill`: at once when it comes on, so a touch lands even mid-fade,
    /// and with an ease-out when it goes, unless `fades` is off. An opacity change, so it stays
    /// under Reduce Motion.
    public static func fillAnimation(showsFill: Bool, fades: Bool) -> Animation? {
        showsFill || !fades ? nil : .easeOut(duration: fadeOut / .seconds(1))
    }

    /// Whether the highlight watches touches on the whole row, rather than leaving it to a
    /// ``SwiftUI/View/rowPressSource()`` inside it.
    public static func installsRowRecognizer(_ source: RowPressSource) -> Bool {
        switch source {
        case .row:    true
        case .manual: false
        }
    }
}

/// Fills a row while it's pressed, and keeps the fill into the push its tap starts.
private struct RowPressHighlightModifier: ViewModifier {

    let surface: RowPressSurface
    let source: RowPressSource
    let isEnabled: Bool

    /// Picks up a `.disabled` set around the row; one set inside it has to come in as `isEnabled`.
    @Environment(\.isEnabled) private var environmentIsEnabled
    @State private var press = RowPress()

    // Reads no press state, so a press doesn't redraw the row.
    func body(content: Content) -> some View {
        let isEnabled = isEnabled && environmentIsEnabled
        let handler = RowPressHandler(press: press, isEnabled: isEnabled)
        content
            .environment(\.rowPressHandler, handler)
            .modifier(RowTouchDownGesture(press: press, isInstalled: RowPressHighlight.installsRowRecognizer(source)))
            .modifier(RowPressSurfaceModifier(surface: surface, handler: handler))
            .onAppear { press.clear() }
            .onDisappear { press.clear() }
            .onChange(of: isEnabled) { press.clear() }
    }
}

/// Mounts the press fill where `surface` says.
private struct RowPressSurfaceModifier: ViewModifier {
    let surface: RowPressSurface
    let handler: RowPressHandler

    func body(content: Content) -> some View {
        switch surface {
        case .listRow(let resting):
            content.listRowBackground(RowPressBackground(resting: resting, press: handler))
        case .inline(let bleed):
            // A background changes no layout; the negative padding only widens what it draws.
            content.background {
                RowPressBackground(press: handler)
                    .padding(.horizontal, -bleed)
            }
        }
    }
}

/// A row's resting colour with its press fill over it.
///
/// The fill stays mounted and only its opacity changes, so it can fade out and a new touch can
/// bring it back at once mid-fade. The animation sits on the fill alone, so a change of resting
/// colour, like a row picked in select mode, swaps without one.
public struct RowPressBackground: View {
    private let resting: Color
    private let press: RowPressHandler?

    /// Creates the background; with no `press` it draws only `resting`.
    public init(resting: Color = .clear, press: RowPressHandler?) {
        self.resting = resting
        self.press = press
    }

    public var body: some View {
        if let press {
            let showsFill = RowPressHighlight.showsFill(
                isPressed: press.press.isPressed,
                isOpening: press.press.isOpening,
                isEnabled: press.isEnabled
            )
            ZStack {
                resting
                // The view's opacity, not `Color.opacity`: animations add up, so a touch mid-fade
                // would stack what's left of the fade on the fill's alpha and draw it darker than
                // the fill. A view's opacity stops at 1.
                Rectangle()
                    .fill(RowPressHighlight.fill)
                    .opacity(showsFill ? 1 : 0)
                    .animation(
                        RowPressHighlight.fillAnimation(showsFill: showsFill, fades: press.press.fades),
                        value: showsFill
                    )
            }
        } else {
            resting
        }
    }
}

/// A button that holds its highlighted row's fill into what its tap opens. Use it for a row's
/// button written in a screen's own body, which can't read the row's handler itself.
public struct RowPressButton<Label: View>: View {
    private let action: () -> Void
    private let label: Label

    @Environment(\.rowPressHandler) private var pressHandler

    /// Creates the button; `action` runs after the row's hold starts.
    public init(action: @escaping () -> Void, @ViewBuilder label: () -> Label) {
        self.action = action
        self.label = label()
    }

    public var body: some View {
        Button {
            pressHandler?()
            action()
        } label: {
            label
        }
    }
}

/// Installs the touch-down recognizer that drives `press`, when `isInstalled`.
private struct RowTouchDownGesture: ViewModifier {
    let press: RowPress
    let isInstalled: Bool

    func body(content: Content) -> some View {
        if isInstalled {
            content.gesture(RowTouchDown { [press] isPressed in
                // Lift and reset both report a release.
                if press.isPressed != isPressed { press.isPressed = isPressed }
            })
        } else {
            content
        }
    }
}

/// Lights the highlighted row around this view from touches on this view alone.
private struct RowPressSourceModifier: ViewModifier {
    @Environment(\.rowPressHandler) private var pressHandler

    func body(content: Content) -> some View {
        if let pressHandler {
            content.modifier(RowTouchDownGesture(press: pressHandler.press, isInstalled: true))
        } else {
            content
        }
    }
}

/// Reports a finger landing on a row and leaving it as soon as UIKit sees the touch. A `List`'s
/// scroll view holds touches about 150ms before its buttons see them, so a quick tap lifts before
/// `ButtonStyle.Configuration.isPressed` turns on and the fill would never show.
private struct RowTouchDown: UIGestureRecognizerRepresentable {

    let onPress: (Bool) -> Void

    func makeUIGestureRecognizer(context: Context) -> RowTouchDownRecognizer {
        RowTouchDownRecognizer(onPress: onPress)
    }

    func updateUIGestureRecognizer(_ recognizer: RowTouchDownRecognizer, context: Context) {
        recognizer.onPress = onPress
    }
}

/// Watches touches without ever recognizing, so the row's tap, its swipe actions and context menu,
/// and the list's scroll all still get them. The press ends when the finger lifts, or when a pan
/// (scroll, swipe actions) or a long press (context menu) takes the touch over.
final class RowTouchDownRecognizer: UIGestureRecognizer {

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

public extension View {
    /// Fills this row edge to edge while it's pressed, and holds the fill into the push its tap
    /// starts. Put it on the row itself; a `.listRow` surface replaces the row's `listRowBackground`.
    func rowPressHighlight(
        _ surface: RowPressSurface = .listRow(),
        source: RowPressSource = .row,
        isEnabled: Bool = true
    ) -> some View {
        modifier(RowPressHighlightModifier(surface: surface, source: source, isEnabled: isEnabled))
    }

    /// Marks the view whose touches light the row around it, for a row highlighted with
    /// `source: .manual`. Put it on the row's primary button.
    func rowPressSource() -> some View {
        modifier(RowPressSourceModifier())
    }
}

// MARK: - Previews -

#Preview("Row press highlight") {
    @Previewable @State var taps = 0
    List {
        Section {
            ForEach(["Settings row", "Currency row"], id: \.self) { title in
                RowPressButton { taps += 1 } label: {
                    Text(title).frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .rowPressHighlight()
            }
            RowPressButton { taps += 1 } label: {
                Text("Disabled row").frame(maxWidth: .infinity, alignment: .leading)
            }
            .buttonStyle(.plain)
            .disabled(true)
            .rowPressHighlight(isEnabled: false)
        }
        Section {
            VStack(spacing: 0) {
                RowPressButton { taps += 1 } label: {
                    Text("Card row").padding(16).frame(maxWidth: .infinity, alignment: .leading)
                }
                .buttonStyle(.plain)
                .rowPressHighlight(.inline())
            }
            .background(Color.backgroundRow, in: .rect(cornerRadius: 12))
            .clipShape(.rect(cornerRadius: 12))
            .listRowBackground(Color.clear)
        }
    }
}
