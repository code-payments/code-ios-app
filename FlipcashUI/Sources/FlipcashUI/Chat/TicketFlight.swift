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
    /// Holds every push until ``releaseLanding(animated:)`` or ``cancelLandingHold()``.
    func holdForLanding()
    /// Applies the held pushes, opening the newest request this user sent with its cell hidden: on
    /// the delivered spring when `animated`, in place otherwise. Returns that cell's card, in its
    /// final frame, or nil when there is no such row on screen to fly to (the row is then shown as
    /// it is). Later pushes wait for ``finishLanding(fade:receiptFade:)``.
    func releaseLanding(animated: Bool) -> UIView?
    /// Shows the landed row: fading it in over `fade` (Reduce Motion), then its receipt over
    /// `receiptFade`. Applies the pushes held since the release.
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
/// the same spring the thread makes room on, as Core Animation layers added in the thread's commit.
/// "Delivered" fades in after.
@MainActor
public final class TicketFlight {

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
            // The thread makes room in place and the row fades in at its slot, so nothing slides.
            if slot.releaseLanding(animated: false) != nil {
                slot.finishLanding(fade: TicketFlightTimeline.reducedFade, receiptFade: TicketFlightTimeline.receiptFade)
            }
            return
        }
        let scale = slot.landingWindow?.screen.scale ?? 2
        guard let window = slot.landingWindow, frame.width > 0, frame.height > 0,
              let draft = TicketSnapshot(ticket: ticket, width: frame.width, traits: window.traitCollection, scale: scale)
        else {
            await exit()
            dismiss()
            slot.cancelLandingHold()
            return
        }
        let traits = window.traitCollection
        let liftColor = UIColor(Self.liftFill(over: fill)).resolvedColor(with: traits).cgColor
        let landedColor = ChatStyle.receivedFill.resolvedColor(with: traits).cgColor
        let overlay = TicketFlightOverlay(frame: window.bounds, snapshot: draft, at: frame, color: liftColor, scale: scale)
        window.addSubview(overlay)
        defer { overlay.removeFromSuperview() }
        lift()

        // Lift: the tray and its dim leave first, and the ticket stays and rises off the page.
        let liftStart = CACurrentMediaTime()
        let handoff = ContinuousClock.now + .seconds(TicketFlightTimeline.handoff)
        overlay.lift()
        async let exited: Void = exit()
        var landing = TicketSnapshot(ticket: landed, width: ChatStyle.ticketWidth, traits: traits, scale: scale)
        try? await Task.sleep(until: handoff)

        // Settle: added in the turn that reloads the thread, so the flier and the rows share a commit.
        guard let card = slot.releaseLanding(animated: true) else {
            await exited
            dismiss()
            await overlay.fadeOut(on: TrayMotion.contentOut)
            return
        }
        let target = card.convert(card.bounds, to: overlay)
        if landing?.size.width != target.width {
            landing = TicketSnapshot(ticket: landed, width: target.width, traits: traits, scale: scale)
        }
        guard let landing else {
            await exited
            dismiss()
            slot.finishLanding(fade: TicketFlightTimeline.reducedFade, receiptFade: TicketFlightTimeline.receiptFade)
            return
        }
        let timeline = TicketFlightTimeline(
            source: frame,
            target: target,
            sourcePerforation: draft.perforation,
            targetPerforation: landing.perforation
        )
        overlay.settle(timeline, to: landing, fill: liftColor, to: landedColor)
        let settleEnd = ContinuousClock.now + .seconds(timeline.settleDuration)
        Self.log("release target=\(target) snapshot=\(landing.size) settleAt=+\(CACurrentMediaTime() - liftStart)")
        // The tray finishes leaving under the flier, and goes without an animation of its own.
        await exited
        dismiss()
        Self.log("dismissed at=+\(CACurrentMediaTime() - liftStart)")

        try? await Task.sleep(until: settleEnd)
        let settled = card.convert(card.bounds, to: overlay)
        Self.log("settle card=\(settled) lands=\(timeline.lands(on: settled))")
        Self.swap(overlay, to: slot)
    }

    /// Hands a landed ticket over from the flier to its row in one frame, then fades the row's
    /// receipt in and applies the pushes held through the flight.
    static func swap(_ overlay: UIView, to slot: any TicketFlightSlot) {
        // Both changes commit together in this turn; a disabled-actions transaction would snap the held reflow into place.
        overlay.removeFromSuperview()
        slot.finishLanding(fade: 0, receiptFade: TicketFlightTimeline.receiptFade)
    }

    private static func log(_ message: String) {
        #if DEBUG
        print("FLIGHTDBG \(message)")
        #endif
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
