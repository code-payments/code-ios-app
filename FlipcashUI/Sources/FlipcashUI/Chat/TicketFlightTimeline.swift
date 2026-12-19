//
//  TicketFlightTimeline.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import UIKit

/// One layer of the flying ticket that the timeline animates.
enum TicketFlightLayer: Hashable {
    /// The moving, lifting frame that carries the shadow.
    case flier
    /// The ticket's colour, clipped to its rounded corners.
    case fill
    /// The mask that cuts the two perforation notches out of the fill.
    case notches
    /// A snapshot of the tray's draft ticket.
    case draft
    /// A snapshot of the ticket as the thread draws it.
    case landed
}

/// The Core Animation values that carry a request ticket from the tray to its card in the thread.
///
/// Every settle animation is the thread's own delivered spring with a zero `beginTime`, so added in
/// the transaction that reloads the thread, the ticket and the rows share one start and one curve.
struct TicketFlightTimeline {

    /// The spring the ticket lifts on while the tray leaves.
    static let lift = TrayMotion.exit
    /// How long after the lift starts the flight takes over from the tray's exit: the tray is 95%
    /// of the way off by then, and waiting out its near-still tail reads as the ticket stalling.
    static let handoff: TimeInterval = 0.2
    /// The spring the ticket and the thread settle on together.
    static let settle = ChatMotion.delivered
    /// How far the ticket grows as it lifts off the tray.
    static let liftScale: CGFloat = 1.02
    /// The shadow the lifted ticket casts.
    static let liftShadowOpacity: Float = 0.14
    /// How long the draft ticket takes to hand over to the thread's ticket: the draft fades out over
    /// the first half and the thread's fades in over the second, so the two never draw together.
    /// Their lines sit at different heights, and drawn together each title reads doubled.
    static let contentFade: TimeInterval = 0.2
    /// How long "Delivered" takes to fade in once the row has taken over.
    static let receiptFade: TimeInterval = 0.15
    /// How long the card fades in for under Reduce Motion.
    static let reducedFade: TimeInterval = 0.2
    /// The spring the thread makes room on under Reduce Motion: critically damped, so the rows
    /// glide into place with nothing overshooting while the card waits to fade in.
    static let reducedRoom = ChatMotion.reflow
    /// How far, in points, the card may sit from the target and still count as a landing.
    static let tolerance: CGFloat = 0.5
    /// The radius of each perforation notch.
    static let notchRadius: CGFloat = 10

    /// The draft ticket's frame in the overlay when the flight starts.
    let source: CGRect
    /// The thread card's frame in the overlay, where the flight ends.
    let target: CGRect
    /// The draft ticket's perforation line, from its top edge.
    let sourcePerforation: CGFloat
    /// The thread ticket's perforation line, from its top edge.
    let targetPerforation: CGFloat

    /// How far the thread ticket's perforation sits below the draft's, which each snapshot rides.
    var perforationShift: CGFloat { targetPerforation - sourcePerforation }

    /// How long the settle runs, after which the row can take over.
    var settleDuration: TimeInterval {
        Self.settle.layerAnimation(keyPath: "position").duration
    }

    /// Whether a card at `frame` is where the flier ends, so swapping to it can't be seen.
    func lands(on frame: CGRect) -> Bool {
        abs(frame.minX - target.minX) <= Self.tolerance
            && abs(frame.minY - target.minY) <= Self.tolerance
            && abs(frame.width - target.width) <= Self.tolerance
            && abs(frame.height - target.height) <= Self.tolerance
    }

    /// The lift: the ticket grows and casts its shadow on the tray's exit spring.
    static func liftAnimations() -> [TicketFlightLayer: [CAAnimation]] {
        let spring = Self.lift
        return [
            .flier: [
                spring.layerAnimation(keyPath: "transform", from: Self.scale(1), to: Self.scale(Self.liftScale)),
                spring.layerAnimation(keyPath: "shadowOpacity", from: Float(0), to: Self.liftShadowOpacity),
            ],
        ]
    }

    /// The settle: the ticket flies to the card, narrows, takes the bubble fill and drops its lift.
    func settleAnimations(fill from: CGColor, to: CGColor) -> [TicketFlightLayer: [CAAnimation]] {
        let spring = Self.settle
        let sourceSize = NSValue(cgSize: source.size)
        let targetSize = NSValue(cgSize: target.size)
        return [
            .flier: [
                spring.layerAnimation(
                    keyPath: "position",
                    from: NSValue(cgPoint: CGPoint(x: source.midX, y: source.midY)),
                    to: NSValue(cgPoint: CGPoint(x: target.midX, y: target.midY))
                ),
                spring.layerAnimation(keyPath: "bounds.size", from: sourceSize, to: targetSize),
                spring.layerAnimation(keyPath: "transform", from: Self.scale(Self.liftScale), to: Self.scale(1)),
                spring.layerAnimation(keyPath: "shadowOpacity", from: Self.liftShadowOpacity, to: Float(0)),
                spring.layerAnimation(
                    keyPath: "shadowPath",
                    from: Self.outline(size: source.size),
                    to: Self.outline(size: target.size)
                ),
            ],
            .fill: [
                spring.layerAnimation(keyPath: "bounds.size", from: sourceSize, to: targetSize),
                spring.layerAnimation(keyPath: "backgroundColor", from: from, to: to),
            ],
            .notches: [
                spring.layerAnimation(
                    keyPath: "path",
                    from: Self.notchPath(size: source.size, perforation: sourcePerforation),
                    to: Self.notchPath(size: target.size, perforation: targetPerforation)
                ),
            ],
            .draft: [
                spring.layerAnimation(keyPath: "position", from: Self.offset(0), to: Self.offset(perforationShift)),
                Self.fade([1, 0, 0]),
            ],
            .landed: [
                spring.layerAnimation(keyPath: "position", from: Self.offset(-perforationShift), to: Self.offset(0)),
                Self.fade([0, 0, 1]),
            ],
        ]
    }

    /// The fill's mask: the ticket's rectangle with a notch cut from each side at the perforation.
    ///
    /// Always one rectangle and two circles, so Core Animation can interpolate between any two.
    static func notchPath(size: CGSize, perforation: CGFloat) -> CGPath {
        let path = CGMutablePath()
        path.addRect(CGRect(origin: .zero, size: size))
        for x in [0, size.width] {
            path.addEllipse(in: CGRect(
                x: x - notchRadius,
                y: perforation - notchRadius,
                width: notchRadius * 2,
                height: notchRadius * 2
            ))
        }
        return path
    }

    /// The ticket's rounded outline, which the shadow follows.
    static func outline(size: CGSize) -> CGPath {
        UIBezierPath(roundedRect: CGRect(origin: .zero, size: size), cornerRadius: ChatStyle.cardRadius).cgPath
    }

    private static func scale(_ factor: CGFloat) -> NSValue {
        NSValue(caTransform3D: CATransform3DMakeScale(factor, factor, 1))
    }

    private static func offset(_ y: CGFloat) -> NSValue {
        NSValue(cgPoint: CGPoint(x: 0, y: y))
    }

    /// An opacity fade through `values` at the start, middle and end of ``contentFade``.
    private static func fade(_ values: [Float]) -> CAKeyframeAnimation {
        let animation = CAKeyframeAnimation(keyPath: "opacity")
        animation.values = values
        animation.keyTimes = [0, 0.5, 1]
        animation.duration = contentFade
        let ease = CAMediaTimingFunction(name: .easeInEaseOut)
        animation.timingFunctions = [ease, ease]
        return animation
    }
}
