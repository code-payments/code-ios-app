//
//  TicketFlightOverlay.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import UIKit
import FlipcashCore

/// A request ticket drawn once as an image, with where its perforation runs.
struct TicketSnapshot {

    /// The ticket's content without its fill, which the flier draws as a layer of its own.
    let image: CGImage
    /// The image's size in points.
    let size: CGSize
    /// The perforation line, from the ticket's top edge.
    let perforation: CGFloat

    /// Draws `ticket` at `width` points as `traits` would, or nil when it can't be drawn.
    @MainActor
    init?(ticket: PaymentRequestTicket, width: CGFloat, traits: UITraitCollection, scale: CGFloat) {
        let colorScheme = ColorScheme(traits.userInterfaceStyle) ?? .light
        let typeSize = DynamicTypeSize(traits.preferredContentSizeCategory) ?? .large
        let renderer = ImageRenderer(content: PaymentRequestTicketView(ticket: ticket, fill: .clear)
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
            .environment(\.colorScheme, colorScheme)
            .environment(\.dynamicTypeSize, typeSize))
        renderer.scale = scale
        guard let image = renderer.cgImage else { return nil }
        let head = UIHostingController(rootView: PaymentRequestTicketHead(ticket: ticket, placeholderTitle: nil)
            .padding(PaymentRequestTicketView.headInsets)
            .environment(\.colorScheme, colorScheme)
            .environment(\.dynamicTypeSize, typeSize))
        let headHeight = head.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
        self.image = image
        self.size = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)
        self.perforation = headHeight + PaymentRequestTicketView.perforationHeight / 2
    }
}

/// The flying ticket: a shadowed frame holding the fill, cut by the perforation notches, and the
/// draft and landed snapshots that cross-fade inside it. Driven by ``TicketFlightTimeline``.
final class TicketFlightOverlay: UIView {

    private let flier = CALayer()
    private let fill = CALayer()
    private let notches = CAShapeLayer()
    private let draft = CALayer()
    private let landed = CALayer()

    /// Draws `snapshot` at `frame` (this view's coordinates) on `color`, ready to lift.
    init(frame: CGRect, snapshot: TicketSnapshot, at ticketFrame: CGRect, color: CGColor, scale: CGFloat) {
        super.init(frame: frame)
        isUserInteractionEnabled = false
        accessibilityElementsHidden = true

        flier.bounds = CGRect(origin: .zero, size: ticketFrame.size)
        flier.position = CGPoint(x: ticketFrame.midX, y: ticketFrame.midY)
        flier.shadowColor = UIColor.black.cgColor
        flier.shadowOffset = CGSize(width: 0, height: 8)
        flier.shadowRadius = 12
        flier.shadowOpacity = 0
        flier.shadowPath = TicketFlightTimeline.outline(size: ticketFrame.size)

        for layer in [fill, notches, draft, landed] {
            layer.anchorPoint = .zero
            layer.position = .zero
        }
        fill.bounds = flier.bounds
        fill.backgroundColor = color
        fill.cornerRadius = ChatStyle.cardRadius
        fill.cornerCurve = .continuous
        fill.masksToBounds = true
        notches.fillRule = .evenOdd
        notches.path = TicketFlightTimeline.notchPath(size: ticketFrame.size, perforation: snapshot.perforation)
        fill.mask = notches

        draft.contents = snapshot.image
        draft.contentsScale = scale
        draft.bounds = CGRect(origin: .zero, size: snapshot.size)
        landed.contentsScale = scale
        landed.opacity = 0

        fill.addSublayer(draft)
        fill.addSublayer(landed)
        flier.addSublayer(fill)
        layer.addSublayer(flier)
    }

    @available(*, unavailable)
    required init?(coder: NSCoder) {
        fatalError("init(coder:) has not been implemented")
    }

    /// Starts the lift.
    func lift() {
        run(TicketFlightTimeline.liftAnimations()) {
            flier.transform = CATransform3DMakeScale(TicketFlightTimeline.liftScale, TicketFlightTimeline.liftScale, 1)
            flier.shadowOpacity = TicketFlightTimeline.liftShadowOpacity
        }
    }

    /// Starts the settle onto `timeline`'s target, cross-fading to `snapshot`.
    ///
    /// Call it in the same main-thread turn as the thread's reload, so both share one commit.
    func settle(_ timeline: TicketFlightTimeline, to snapshot: TicketSnapshot, fill from: CGColor, to: CGColor) {
        landed.contents = snapshot.image
        landed.bounds = CGRect(origin: .zero, size: snapshot.size)
        run(timeline.settleAnimations(fill: from, to: to)) {
            let size = timeline.target.size
            flier.bounds = CGRect(origin: .zero, size: size)
            flier.position = CGPoint(x: timeline.target.midX, y: timeline.target.midY)
            flier.transform = CATransform3DIdentity
            flier.shadowOpacity = 0
            flier.shadowPath = TicketFlightTimeline.outline(size: size)
            fill.bounds = flier.bounds
            fill.backgroundColor = to
            notches.path = TicketFlightTimeline.notchPath(size: size, perforation: timeline.targetPerforation)
            draft.position = CGPoint(x: 0, y: timeline.perforationShift)
            draft.opacity = 0
            landed.position = .zero
            landed.opacity = 1
        }
    }

    /// Fades the flier out on `spring`, for a landing with no row on screen to land on.
    func fadeOut(on spring: ChatSpring) async {
        await withCheckedContinuation { continuation in
            spring.animate({ self.alpha = 0 }, completion: { _ in continuation.resume() })
        }
    }

    /// Adds `animations` under their key paths and sets the model to its end values without implicit
    /// actions, so each layer rests where its animation ends.
    private func run(_ animations: [TicketFlightLayer: [CAAnimation]], model: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        model()
        for (target, list) in animations {
            let layer = layer(for: target)
            for animation in list {
                let key = (animation as? CAPropertyAnimation)?.keyPath ?? UUID().uuidString
                layer.add(animation, forKey: key)
            }
        }
        CATransaction.commit()
    }

    private func layer(for target: TicketFlightLayer) -> CALayer {
        switch target {
        case .flier: flier
        case .fill: fill
        case .notches: notches
        case .draft: draft
        case .landed: landed
        }
    }
}
