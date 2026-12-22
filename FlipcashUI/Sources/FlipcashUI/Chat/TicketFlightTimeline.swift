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
    /// One part of the tray's draft ticket, drawn from the draft's pixels.
    case draft(TicketElement)
    /// One part of the ticket as the thread draws it, drawn from the thread ticket's pixels.
    case landed(TicketElement)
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
    /// How long a text the thread wraps differently takes to hand over: the draft's lines fade out
    /// over the first half and the thread's fade in over the second, so the two never draw together.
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

    /// Where each part of the draft ticket sits, from its top-left corner.
    let sourceParts: [TicketElement: Part]
    /// Where each part of the thread ticket sits, from its top-left corner.
    let targetParts: [TicketElement: Part]

    /// A part of a ticket: where its layout puts it, and the pixel-aligned rectangle its pixels are
    /// cut from, a little larger so nothing the part draws past its bounds is lost.
    struct Part: Equatable {
        let frame: CGRect
        let crop: CGRect
    }

    /// How a part gets from the draft ticket to the thread's.
    enum Carry: Equatable {
        /// Drawn the same in both: one copy, the draft's pixels, moves to its landed place.
        case shared
        /// The perforation's line: it moves with the notches and is cut short as the card narrows.
        case narrowing
        /// Wrapped differently at the thread's width: both copies ride one move, the draft's fading
        /// out before the thread's fades in.
        case rewrapped
        /// Only the thread's ticket has it, the From line: it fades in at its place on the settle.
        case arriving
        /// Only the draft has it: it fades out where it is.
        case leaving
    }

    init(
        source: CGRect,
        target: CGRect,
        sourcePerforation: CGFloat,
        targetPerforation: CGFloat,
        sourceParts: [TicketElement: Part] = [:],
        targetParts: [TicketElement: Part] = [:]
    ) {
        self.source = source
        self.target = target
        self.sourcePerforation = sourcePerforation
        self.targetPerforation = targetPerforation
        self.sourceParts = sourceParts
        self.targetParts = targetParts
    }

    /// How `element` gets from the draft to the thread's ticket, or nil when neither draws it.
    func carry(of element: TicketElement) -> Carry? {
        switch (sourceParts[element], targetParts[element]) {
        case let (from?, to?):
            if element == .rule { return .narrowing }
            let sameSize = abs(from.frame.width - to.frame.width) <= Self.tolerance
                && abs(from.frame.height - to.frame.height) <= Self.tolerance
            return sameSize ? .shared : .rewrapped
        case (.some, nil): return .leaving
        case (nil, .some): return .arriving
        case (nil, nil): return nil
        }
    }

    /// Where `element`'s layout frame sits in the card when the settle is `progress` of the way
    /// there, in the card's own coordinates: on the straight line from its draft frame to its
    /// landed one, so it moves in step with the card's width and the notches.
    func frame(of element: TicketElement, at progress: CGFloat) -> CGRect? {
        switch carry(of: element) {
        case .shared, .narrowing, .rewrapped:
            guard let from = sourceParts[element], let to = targetParts[element] else { return nil }
            return Self.lerp(from.frame, to.frame, progress)
        case .arriving: return targetParts[element]?.frame
        case .leaving: return sourceParts[element]?.frame
        case nil: return nil
        }
    }

    /// The rectangle `progress` of the way from `a` to `b`.
    static func lerp(_ a: CGRect, _ b: CGRect, _ progress: CGFloat) -> CGRect {
        CGRect(
            x: a.minX + (b.minX - a.minX) * progress,
            y: a.minY + (b.minY - a.minY) * progress,
            width: a.width + (b.width - a.width) * progress,
            height: a.height + (b.height - a.height) * progress
        )
    }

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

    /// The settle: the ticket flies to the card, narrows, takes the bubble fill and drops its lift,
    /// while each of its parts moves from its place in the draft to its place in the thread's ticket.
    func settleAnimations(fill from: CGColor, to: CGColor) -> [TicketFlightLayer: [CAAnimation]] {
        chromeAnimations(fill: from, to: to).merging(partAnimations()) { chrome, _ in chrome }
    }

    /// The card itself: where it flies, its width, its fill, its notches and its lift.
    private func chromeAnimations(fill from: CGColor, to: CGColor) -> [TicketFlightLayer: [CAAnimation]] {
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
        ]
    }

    /// Each part on the settle spring, in the card's coordinates. A layer's origin is its crop's,
    /// and a moving part keeps its crop's offset from its frame, so its text lands on its frame.
    private func partAnimations() -> [TicketFlightLayer: [CAAnimation]] {
        let spring = Self.settle
        var animations: [TicketFlightLayer: [CAAnimation]] = [:]
        for element in TicketElement.allCases {
            guard let carry = carry(of: element) else { continue }
            let from = sourceParts[element]
            let to = targetParts[element]
            switch carry {
            case .shared, .narrowing, .rewrapped:
                guard let from, let to else { continue }
                let shift = CGVector(dx: to.frame.minX - from.frame.minX, dy: to.frame.minY - from.frame.minY)
                let move = spring.layerAnimation(
                    keyPath: "position",
                    from: NSValue(cgPoint: from.crop.origin),
                    to: NSValue(cgPoint: from.crop.origin.offset(by: shift))
                )
                switch carry {
                case .narrowing:
                    let narrowed = CGSize(width: from.crop.width + to.frame.width - from.frame.width, height: from.crop.height)
                    animations[.draft(element)] = [
                        move,
                        spring.layerAnimation(keyPath: "bounds.size", from: NSValue(cgSize: from.crop.size), to: NSValue(cgSize: narrowed)),
                    ]
                case .rewrapped:
                    animations[.draft(element)] = [move, Self.fade([1, 0, 0])]
                    animations[.landed(element)] = [
                        spring.layerAnimation(
                            keyPath: "position",
                            from: NSValue(cgPoint: to.crop.origin.offset(by: CGVector(dx: -shift.dx, dy: -shift.dy))),
                            to: NSValue(cgPoint: to.crop.origin)
                        ),
                        Self.fade([0, 0, 1]),
                    ]
                default:
                    animations[.draft(element)] = [move]
                }
            case .arriving:
                animations[.landed(element)] = [spring.layerAnimation(keyPath: "opacity", from: Float(0), to: Float(1))]
            case .leaving:
                animations[.draft(element)] = [spring.layerAnimation(keyPath: "opacity", from: Float(1), to: Float(0))]
            }
        }
        return animations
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

private extension CGPoint {
    func offset(by vector: CGVector) -> CGPoint {
        CGPoint(x: x + vector.dx, y: y + vector.dy)
    }
}
