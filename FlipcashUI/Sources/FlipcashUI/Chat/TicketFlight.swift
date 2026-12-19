//
//  TicketFlight.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import UIKit
import FlipcashCore

/// The transcript's side of a landing: it holds pushes while the ticket is in the air, then opens
/// the landing row hidden on the delivered spring and reveals it once the flier arrives.
@MainActor
protocol TicketFlightSlot: AnyObject {
    /// The window the flier is drawn in, over the tray.
    var landingWindow: UIWindow? { get }
    /// Holds every push until ``releaseLanding()`` or ``cancelLandingHold()``.
    func holdForLanding()
    /// Applies the held pushes, opening the newest request this user sent on the delivered spring
    /// with its cell hidden. Returns that cell's card, in its final frame, or nil when there is no
    /// such row on screen to fly to (the row is then shown as it is).
    func releaseLanding() -> UIView?
    /// Shows the landed row: fading it in over `fade` (Reduce Motion), then its receipt over
    /// `receiptFade`.
    func finishLanding(fade: TimeInterval, receiptFade: TimeInterval)
    /// Applies the held pushes as ordinary updates.
    func cancelLandingHold()
}

/// Carries a sent request's ticket from the creation tray to its row in the chat.
///
/// The conversation screen owns one and hands it to both the transcript and the tray. The tray
/// arms it as the swipe commits, so the row the send inserts waits; on success it lands: the tray
/// leaves on ``TrayMotion/exit`` while the ticket stays on screen and lifts, then the ticket narrows
/// to the message's width, moves to its slot and takes the bubble's fill on ``ChatMotion/delivered``,
/// the same spring the thread makes room on. "Delivered" fades in after.
@MainActor
public final class TicketFlight {

    /// The ticket's lift as the tray leaves it.
    static let liftScale: CGFloat = 1.02
    static let liftShadowOpacity: Double = 0.14
    /// The landed row's receipt fading in.
    static let receiptFade: TimeInterval = 0.15
    /// The row fading in at its slot under Reduce Motion, in place of the flight.
    static let reducedFade: TimeInterval = 0.2
    /// How long pushes are held before the chat lets go on its own, should the tray never land or
    /// disarm (a send that hangs past its own timeout, a tray torn down mid-send).
    static let holdLimit: Duration = .seconds(30)

    weak var slot: (any TicketFlightSlot)?
    private var safety: Task<Void, Never>?
    private var flight: Task<Void, Never>?

    public init() {}

    /// Holds the chat's pushes, so the row a send is about to insert waits for its ticket.
    public func arm() {
        guard flight == nil else { return }
        slot?.holdForLanding()
        safety?.cancel()
        safety = Task { [weak self] in
            try? await Task.sleep(for: Self.holdLimit)
            guard !Task.isCancelled else { return }
            self?.disarm()
        }
    }

    /// Lets the held pushes through as ordinary updates: the send failed, or the tray went away
    /// without landing. Does nothing while a landing is under way.
    public func disarm() {
        guard flight == nil else { return }
        safety?.cancel()
        safety = nil
        slot?.cancelLandingHold()
    }

    /// Lands `ticket`, drawn at `frame` (window coordinates) on `fill`, on its row, which draws it
    /// as `landed`: the settle turns one into the other, so a line the row adds (the From line)
    /// opens on the same spring.
    ///
    /// - Parameters:
    ///   - lift: hides the tray's own ticket, now that the flier draws over it.
    ///   - exit: carries the tray and its dim off.
    ///   - dismiss: takes the tray down once it has left, without an animation of its own.
    public func land(
        ticket: PaymentRequestTicket,
        as landed: PaymentRequestTicket,
        from frame: CGRect,
        fill: Color,
        reduceMotion: Bool,
        lift: @escaping @MainActor () -> Void,
        exit: @escaping @MainActor () async -> Void,
        dismiss: @escaping @MainActor () -> Void
    ) async {
        safety?.cancel()
        safety = nil
        // Its own task: the tray's swipe owns the caller's, and dismissing the tray tears that down.
        let task = Task { [self] in
            await fly(ticket: ticket, landed: landed, from: frame, fill: fill, reduceMotion: reduceMotion, lift: lift, exit: exit, dismiss: dismiss)
        }
        flight = task
        await task.value
        flight = nil
    }

    private func fly(
        ticket: PaymentRequestTicket,
        landed: PaymentRequestTicket,
        from frame: CGRect,
        fill: Color,
        reduceMotion: Bool,
        lift: @MainActor () -> Void,
        exit: @MainActor () async -> Void,
        dismiss: @MainActor () -> Void
    ) async {
        guard let slot else {
            await exit()
            dismiss()
            return
        }
        if reduceMotion {
            await exit()
            dismiss()
            if slot.releaseLanding() != nil {
                // The row fades in once the thread has made room, so it never crosses the rows
                // moving up past it.
                try? await Task.sleep(for: .seconds(ChatMotion.delivered.duration))
                slot.finishLanding(fade: Self.reducedFade, receiptFade: Self.receiptFade)
            }
            return
        }
        guard let window = slot.landingWindow, frame.width > 0, frame.height > 0 else {
            await exit()
            dismiss()
            slot.cancelLandingHold()
            return
        }

        let model = LandingFlight(ticket: ticket, frame: frame, fill: Self.liftFill(over: fill))
        let host = UIHostingController(rootView: LandingFlightView(flight: model))
        host.view.backgroundColor = .clear
        host.view.isUserInteractionEnabled = false
        host.safeAreaRegions = []
        host.view.frame = window.bounds
        window.addSubview(host.view)
        defer { host.view.removeFromSuperview() }
        lift()

        // Lift: the tray and its dim leave first, and the ticket stays and rises off the page.
        withAnimation(TrayMotion.exit.animation) {
            model.scale = Self.liftScale
            model.shadowOpacity = Self.liftShadowOpacity
        }
        await exit()
        dismiss()

        guard let card = slot.releaseLanding() else {
            await Self.animate(TrayMotion.contentOut) { model.opacity = 0 }
            return
        }
        // Settle: one spring narrows and moves the ticket, swaps its fill, adds the row's From line
        // and opens the thread.
        let target = card.convert(card.bounds, to: window)
        await Self.animate(ChatMotion.delivered) {
            model.ticket = landed
            model.frame = target
            model.scale = 1
            model.shadowOpacity = 0
            model.fill = PaymentRequestTicketView.transcriptFill
        }
        // Landed: the row takes over from the flier, and its receipt fades in.
        slot.finishLanding(fade: 0, receiptFade: Self.receiptFade)
    }

    private static func animate(_ spring: ChatSpring, _ changes: () -> Void) async {
        await withCheckedContinuation { continuation in
            withAnimation(spring.animation, completionCriteria: .logicallyComplete, changes) {
                continuation.resume()
            }
        }
    }

    // MARK: - Fill -

    /// The tray's ticket fill, flattened over the tray's surface and the screen's ground, so the
    /// flier draws the colour the ticket showed in the tray once the tray is gone from under it.
    static func liftFill(over rowFill: Color) -> Color {
        let top = UIColor(rowFill)
        let surface = UIColor(TrayMetrics.surface)
        let ground = UIColor(Color.backgroundMain)
        return Color(uiColor: UIColor { @Sendable traits in
            let base = RGBA(surface.resolvedColor(with: traits)).composited(over: RGBA(ground.resolvedColor(with: traits)))
            return RGBA(top.resolvedColor(with: traits)).composited(over: base).uiColor
        })
    }

    /// A colour's straight (non-premultiplied) components.
    nonisolated struct RGBA: Equatable {
        var red: CGFloat
        var green: CGFloat
        var blue: CGFloat
        var alpha: CGFloat

        init(red: CGFloat, green: CGFloat, blue: CGFloat, alpha: CGFloat) {
            self.red = red
            self.green = green
            self.blue = blue
            self.alpha = alpha
        }

        init(_ color: UIColor) {
            var red: CGFloat = 0, green: CGFloat = 0, blue: CGFloat = 0, alpha: CGFloat = 0
            color.getRed(&red, green: &green, blue: &blue, alpha: &alpha)
            self.init(red: red, green: green, blue: blue, alpha: alpha)
        }

        var uiColor: UIColor { UIColor(red: red, green: green, blue: blue, alpha: alpha) }

        /// This colour drawn over `ground` with source-over.
        func composited(over ground: RGBA) -> RGBA {
            let alpha = self.alpha + ground.alpha * (1 - self.alpha)
            guard alpha > 0 else { return RGBA(red: 0, green: 0, blue: 0, alpha: 0) }
            func blend(_ top: CGFloat, _ bottom: CGFloat) -> CGFloat {
                (top * self.alpha + bottom * ground.alpha * (1 - self.alpha)) / alpha
            }
            return RGBA(red: blend(red, ground.red), green: blend(green, ground.green), blue: blend(blue, ground.blue), alpha: alpha)
        }
    }
}

extension EnvironmentValues {
    /// The open conversation's landing, for a tray whose send lands in its chat.
    @Entry public var ticketFlight: TicketFlight? = nil
}

// MARK: - Flier -

/// Where the flying ticket is and how it's drawn; animated by ``TicketFlight``.
@MainActor
@Observable
final class LandingFlight {
    var ticket: PaymentRequestTicket
    var frame: CGRect
    var scale: CGFloat = 1
    var shadowOpacity: Double = 0
    var fill: Color
    var opacity: Double = 1

    init(ticket: PaymentRequestTicket, frame: CGRect, fill: Color) {
        self.ticket = ticket
        self.frame = frame
        self.fill = fill
    }
}

/// The ticket in flight, over the whole window. Its width animates, so the ticket lays itself out
/// at every width on the way rather than scaling a snapshot.
struct LandingFlightView: View {
    let flight: LandingFlight

    var body: some View {
        PaymentRequestTicketView(ticket: flight.ticket, fill: flight.fill)
            .frame(width: flight.frame.width, alignment: .topLeading)
            .fixedSize(horizontal: false, vertical: true)
            .scaleEffect(flight.scale)
            .shadow(color: .black.opacity(flight.shadowOpacity), radius: 24, y: 8)
            .opacity(flight.opacity)
            .offset(x: flight.frame.minX, y: flight.frame.minY)
            .frame(maxWidth: .infinity, maxHeight: .infinity, alignment: .topLeading)
            .ignoresSafeArea()
            .accessibilityHidden(true)
    }
}
