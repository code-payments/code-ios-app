//
//  TicketFlightOverlay.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import UIKit
import FlipcashCore

/// A request ticket drawn once, cut into its parts: each text, the perforation's line and the
/// paid faces, with where its layout puts each one and where its perforation runs.
struct TicketSnapshot {

    /// The drawn ticket's size in points.
    let size: CGSize
    /// The perforation line, from the ticket's top edge.
    let perforation: CGFloat
    /// Where each part sits, from the ticket's top-left corner.
    let parts: [TicketElement: TicketFlightTimeline.Part]
    /// Each part's pixels, cut from the drawn ticket at its crop.
    let images: [TicketElement: CGImage]

    /// Draws `ticket` at `width` points as `traits` would, or nil when it can't be drawn or measured.
    @MainActor
    init?(ticket: PaymentRequestTicket, width: CGFloat, traits: UITraitCollection, scale: CGFloat) {
        let colorScheme = ColorScheme(traits.userInterfaceStyle) ?? .light
        let typeSize = DynamicTypeSize(traits.preferredContentSizeCategory) ?? .large
        let measured = TicketPartFrames()
        let renderer = ImageRenderer(content: PaymentRequestTicketView(ticket: ticket, fill: .clear)
            .frame(width: width)
            .fixedSize(horizontal: false, vertical: true)
            // Read in the same layout pass that draws the image, so every frame matches its pixels.
            .overlayPreferenceValue(TicketElementKey.self) { anchors in
                GeometryReader { proxy in
                    let _ = measured.record(anchors, in: proxy)
                    Color.clear
                }
            }
            .environment(\.colorScheme, colorScheme)
            .environment(\.dynamicTypeSize, typeSize))
        renderer.scale = scale
        guard let image = renderer.cgImage, !measured.frames.isEmpty else { return nil }
        let head = UIHostingController(rootView: PaymentRequestTicketHead(ticket: ticket, placeholderTitle: nil)
            .padding(PaymentRequestTicketView.headInsets)
            .environment(\.colorScheme, colorScheme)
            .environment(\.dynamicTypeSize, typeSize))
        let headHeight = head.sizeThatFits(in: CGSize(width: width, height: .greatestFiniteMagnitude)).height
        let size = CGSize(width: CGFloat(image.width) / scale, height: CGFloat(image.height) / scale)

        var parts: [TicketElement: TicketFlightTimeline.Part] = [:]
        var images: [TicketElement: CGImage] = [:]
        for (element, frame) in measured.frames {
            let wanted = frame
                .insetBy(dx: -element.overhang, dy: -element.overhang)
                .intersection(CGRect(origin: .zero, size: size))
            guard !wanted.isEmpty else { continue }
            // Whole device pixels, so a part's pixels draw unresampled where the ticket drew them.
            let pixels = CGRect(
                x: (wanted.minX * scale).rounded(.down),
                y: (wanted.minY * scale).rounded(.down),
                width: (wanted.maxX * scale).rounded(.up) - (wanted.minX * scale).rounded(.down),
                height: (wanted.maxY * scale).rounded(.up) - (wanted.minY * scale).rounded(.down)
            )
            guard let cut = image.cropping(to: pixels) else { continue }
            let crop = CGRect(x: pixels.minX / scale, y: pixels.minY / scale, width: pixels.width / scale, height: pixels.height / scale)
            parts[element] = TicketFlightTimeline.Part(frame: frame, crop: crop)
            images[element] = cut
        }
        self.size = size
        self.perforation = headHeight + PaymentRequestTicketView.perforationHeight / 2
        self.parts = parts
        self.images = images
    }
}

/// The tagged parts' frames, as the snapshot's render lays them out.
private final class TicketPartFrames {
    var frames: [TicketElement: CGRect] = [:]

    func record(_ anchors: [TicketElement: Anchor<CGRect>], in proxy: GeometryProxy) {
        frames = anchors.mapValues { proxy[$0] }
    }
}

/// The flying ticket: a shadowed frame holding the fill, cut by the perforation notches, and each
/// part of the ticket as a layer of its own on that fill, so every text moves from where the tray
/// drew it to where the thread draws it while only the card changes shape. Driven by
/// ``TicketFlightTimeline``.
final class TicketFlightOverlay: UIView {

    private let flier = CALayer()
    private let fill = CALayer()
    private let notches = CAShapeLayer()
    /// The draft's parts, from its own pixels, so the first frame is the tray's ticket exactly.
    private var draftParts: [TicketElement: CALayer] = [:]
    /// The thread ticket's parts that the draft can't stand in for: the From line, a rewrapped title.
    private var landedParts: [TicketElement: CALayer] = [:]
    private let scale: CGFloat

    /// The settle under way, once it has started.
    private(set) var timeline: TicketFlightTimeline?

    /// Draws `snapshot` at `frame` (this view's coordinates) on `color`, ready to lift.
    init(frame: CGRect, snapshot: TicketSnapshot, at ticketFrame: CGRect, color: CGColor, scale: CGFloat) {
        self.scale = scale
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

        for layer in [fill, notches] {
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

        for (element, part) in snapshot.parts {
            guard let image = snapshot.images[element] else { continue }
            let layer = partLayer(element, image: image, crop: part.crop)
            draftParts[element] = layer
            fill.addSublayer(layer)
        }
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

    /// Starts the settle onto `timeline`'s target: the card narrows to it while each part moves to
    /// its place in `snapshot`, the thread's ticket.
    ///
    /// Call it in the same main-thread turn as the thread's reload, so both share one commit.
    func settle(_ timeline: TicketFlightTimeline, to snapshot: TicketSnapshot, fill from: CGColor, to: CGColor) {
        self.timeline = timeline
        let animations = timeline.settleAnimations(fill: from, to: to)
        run(animations) {
            let size = timeline.target.size
            flier.bounds = CGRect(origin: .zero, size: size)
            flier.position = CGPoint(x: timeline.target.midX, y: timeline.target.midY)
            flier.transform = CATransform3DIdentity
            flier.shadowOpacity = 0
            flier.shadowPath = TicketFlightTimeline.outline(size: size)
            fill.bounds = flier.bounds
            fill.backgroundColor = to
            notches.path = TicketFlightTimeline.notchPath(size: size, perforation: timeline.targetPerforation)
            for (element, part) in timeline.targetParts where animations[.landed(element)] != nil {
                guard let image = snapshot.images[element] else { continue }
                let layer = partLayer(element, image: image, crop: part.crop)
                landedParts[element] = layer
                fill.addSublayer(layer)
            }
            // Each part rests where its animation ends.
            for (target, list) in animations {
                switch target {
                case .draft, .landed: restAtEnd(target, list)
                case .flier, .fill, .notches: break
                }
            }
        }
    }

    /// Fades the flier out on `spring`, for a landing with no row on screen to land on.
    func fadeOut(on spring: ChatSpring) async {
        await withCheckedContinuation { continuation in
            spring.animate({ self.alpha = 0 }, completion: { _ in continuation.resume() })
        }
    }

    /// The layer that draws `target`, or nil when the flight has none.
    func layer(for target: TicketFlightLayer) -> CALayer? {
        switch target {
        case .flier: flier
        case .fill: fill
        case .notches: notches
        case .draft(let element): draftParts[element]
        case .landed(let element): landedParts[element]
        }
    }

    /// A part's layer, its pixels at `crop` in the card. The perforation's line is drawn in a frame
    /// that clips it, so narrowing the frame cuts the line short without stretching its dashes.
    private func partLayer(_ element: TicketElement, image: CGImage, crop: CGRect) -> CALayer {
        let layer = CALayer()
        layer.anchorPoint = .zero
        layer.position = crop.origin
        layer.bounds = CGRect(origin: .zero, size: crop.size)
        if element == .rule {
            let line = CALayer()
            line.anchorPoint = .zero
            line.position = .zero
            line.bounds = layer.bounds
            line.contents = image
            line.contentsScale = scale
            layer.addSublayer(line)
            layer.masksToBounds = true
        } else {
            layer.contents = image
            layer.contentsScale = scale
        }
        return layer
    }

    /// Sets `target`'s model to where each of `animations` ends.
    private func restAtEnd(_ target: TicketFlightLayer, _ animations: [CAAnimation]) {
        guard let layer = layer(for: target) else { return }
        for animation in animations {
            switch animation {
            case let basic as CABasicAnimation:
                if let keyPath = basic.keyPath, let end = basic.toValue { layer.setValue(end, forKeyPath: keyPath) }
            case let keyframes as CAKeyframeAnimation:
                if let keyPath = keyframes.keyPath, let end = keyframes.values?.last { layer.setValue(end, forKeyPath: keyPath) }
            default:
                break
            }
        }
    }

    /// Adds `animations` under their key paths and sets the model to its end values without implicit
    /// actions, so each layer rests where its animation ends.
    private func run(_ animations: [TicketFlightLayer: [CAAnimation]], model: () -> Void) {
        CATransaction.begin()
        CATransaction.setDisableActions(true)
        model()
        for (target, list) in animations {
            guard let layer = layer(for: target) else { continue }
            for animation in list {
                let key = (animation as? CAPropertyAnimation)?.keyPath ?? UUID().uuidString
                layer.add(animation, forKey: key)
            }
        }
        CATransaction.commit()
    }
}
