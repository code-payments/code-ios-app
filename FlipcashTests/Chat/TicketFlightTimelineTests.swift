//
//  TicketFlightTimelineTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import QuartzCore
import UIKit
import Testing
@testable import FlipcashUI

/// The landing's motion as values: the tray's lift on the exit spring, then one delivered spring
/// that carries the flier from the tray's ticket to its card, starting with the thread's own batch.
@MainActor
@Suite("Ticket flight timeline")
struct TicketFlightTimelineTests {

    private let timeline = TicketFlightTimeline(
        source: CGRect(x: 32, y: 520, width: 338, height: 196),
        target: CGRect(x: 122, y: 610, width: 264, height: 214),
        sourcePerforation: 96,
        targetPerforation: 117
    )

    private let fromFill = UIColor.red.cgColor
    private let toFill = UIColor.blue.cgColor

    private func animation(_ layer: TicketFlightLayer, _ keyPath: String, in set: [TicketFlightLayer: [CAAnimation]]) throws -> CABasicAnimation {
        let found = set[layer]?.compactMap { $0 as? CABasicAnimation }.first { $0.keyPath == keyPath }
        return try #require(found, "no \(keyPath) animation on \(layer)")
    }

    private func scale(_ value: Any?) -> CGFloat? {
        (value as? NSValue).map { CATransform3DGetAffineTransform($0.caTransform3DValue).a }
    }

    @Test("Every settle spring is the thread's delivered spring, starting with its batch")
    func settleRidesDeliveredSpring() {
        let reference = ChatMotion.delivered.layerAnimation(keyPath: "position")
        let springs = timeline.settleAnimations(fill: fromFill, to: toFill).values.flatMap { $0 }.compactMap { $0 as? CASpringAnimation }
        #expect(springs.count >= 7)
        for spring in springs {
            #expect(spring.mass == reference.mass)
            #expect(spring.stiffness == reference.stiffness)
            #expect(spring.damping == reference.damping)
            #expect(spring.duration == reference.duration)
            #expect(spring.beginTime == 0)
        }
    }

    @Test("The flier travels from the tray's ticket to the card")
    func flierTravels() throws {
        let set = timeline.settleAnimations(fill: fromFill, to: toFill)
        let position = try animation(.flier, "position", in: set)
        #expect((position.fromValue as? NSValue)?.cgPointValue == CGPoint(x: 201, y: 618))
        #expect((position.toValue as? NSValue)?.cgPointValue == CGPoint(x: 254, y: 717))
        for layer in [TicketFlightLayer.flier, .fill] {
            let bounds = try animation(layer, "bounds.size", in: set)
            #expect((bounds.fromValue as? NSValue)?.cgSizeValue == CGSize(width: 338, height: 196))
            #expect((bounds.toValue as? NSValue)?.cgSizeValue == CGSize(width: 264, height: 214))
        }
        let fill = try animation(.fill, "backgroundColor", in: set)
        #expect((fill.fromValue as! CGColor) == fromFill)
        #expect((fill.toValue as! CGColor) == toFill)
    }

    @Test("Each snapshot keeps its own size and rides the perforation, so its text never stretches")
    func snapshotsRidePerforation() throws {
        let set = timeline.settleAnimations(fill: fromFill, to: toFill)
        let draft = try animation(.draft, "position", in: set)
        let landed = try animation(.landed, "position", in: set)
        #expect((draft.fromValue as? NSValue)?.cgPointValue == CGPoint(x: 0, y: 0))
        #expect((draft.toValue as? NSValue)?.cgPointValue == CGPoint(x: 0, y: 21))
        #expect((landed.fromValue as? NSValue)?.cgPointValue == CGPoint(x: 0, y: -21))
        #expect((landed.toValue as? NSValue)?.cgPointValue == CGPoint(x: 0, y: 0))
        #expect(set[.draft]?.contains { ($0 as? CABasicAnimation)?.keyPath == "transform" } == false)
        // Halfway along the spring, both snapshots' perforations sit on the notches' line.
        let notchLine = (96.0 + 117.0) / 2
        let draftLine = 96 + ((draft.toValue as! NSValue).cgPointValue.y) / 2
        let landedLine = 117 + ((landed.fromValue as! NSValue).cgPointValue.y) / 2
        #expect(abs(draftLine - notchLine) < 0.001 && abs(landedLine - notchLine) < 0.001)
    }

    private func fade(_ layer: TicketFlightLayer, in set: [TicketFlightLayer: [CAAnimation]]) throws -> CAKeyframeAnimation {
        let found = set[layer]?.compactMap { $0 as? CAKeyframeAnimation }.first { $0.keyPath == "opacity" }
        return try #require(found, "no opacity fade on \(layer)")
    }

    @Test("The draft fades out before the thread's ticket fades in, so the two titles never draw together")
    func contentCrossFades() throws {
        let set = timeline.settleAnimations(fill: fromFill, to: toFill)
        let out = try fade(.draft, in: set)
        let into = try fade(.landed, in: set)
        let outValues = try #require(out.values as? [Float])
        let intoValues = try #require(into.values as? [Float])
        #expect(outValues.first == 1 && outValues.last == 0)
        #expect(intoValues.first == 0 && intoValues.last == 1)
        #expect(out.keyTimes == into.keyTimes)
        // Between any two key times at most one of the two snapshots is drawn.
        for i in 0..<(outValues.count - 1) {
            let draftDrawn = max(outValues[i], outValues[i + 1]) > 0
            let landedDrawn = max(intoValues[i], intoValues[i + 1]) > 0
            #expect(!(draftDrawn && landedDrawn), "both drawn in segment \(i)")
        }
        #expect(out.duration == TicketFlightTimeline.contentFade && into.duration == TicketFlightTimeline.contentFade)
        let shadow = try animation(.flier, "shadowOpacity", in: set)
        #expect(shadow.fromValue as? Float == 0.14 && shadow.toValue as? Float == 0)
        let lift = try animation(.flier, "transform", in: set)
        #expect(scale(lift.fromValue) == 1.02 && scale(lift.toValue) == 1)
    }

    @Test("The tray's exit lifts the ticket on the exit spring")
    func liftRidesExitSpring() throws {
        let set = TicketFlightTimeline.liftAnimations()
        let lift = try #require(animation(.flier, "transform", in: set) as? CASpringAnimation)
        let shadow = try animation(.flier, "shadowOpacity", in: set)
        let reference = TrayMotion.exit.layerAnimation(keyPath: "transform")
        #expect(scale(lift.fromValue) == 1 && scale(lift.toValue) == 1.02)
        #expect(shadow.fromValue as? Float == 0 && shadow.toValue as? Float == 0.14)
        #expect(lift.stiffness == reference.stiffness && lift.damping == reference.damping)
    }

    @Test("The flight takes over once the tray is all but gone, before the exit's spring runs out")
    func handoffOverlapsExitTail() {
        let exit = TicketFlightTimeline.lift
        let omega = 2 * Double.pi / exit.duration
        let t = TicketFlightTimeline.handoff
        // A bounce-free spring is critically damped, so its progress has this closed form.
        let progress = 1 - (1 + omega * t) * exp(-omega * t)
        #expect(t < exit.duration)
        #expect(progress >= 0.95)
    }

    @Test("The notches move with the perforation, on a path Core Animation can interpolate")
    func notchPathInterpolates() throws {
        let set = timeline.settleAnimations(fill: fromFill, to: toFill)
        let notches = try animation(.notches, "path", in: set)
        let from = notches.fromValue as! CGPath
        let to = notches.toValue as! CGPath
        #expect(elementCount(from) == elementCount(to))
        #expect(from.contains(CGPoint(x: 5, y: 50)))
        #expect(!from.contains(CGPoint(x: 5, y: 96), using: .evenOdd))
        #expect(!to.contains(CGPoint(x: 259, y: 117), using: .evenOdd))
    }

    @Test("A card within half a point of the target is a landing")
    func landingTolerance() {
        #expect(timeline.lands(on: timeline.target.offsetBy(dx: 0, dy: 0.4)))
        #expect(!timeline.lands(on: timeline.target.offsetBy(dx: 0, dy: 0.6)))
        #expect(!timeline.lands(on: CGRect(origin: timeline.target.origin, size: CGSize(width: 240, height: 214))))
    }

    @Test("The row takes over once the longest settle animation is done")
    func swapWaitsForSettle() {
        #expect(timeline.settleDuration == ChatMotion.delivered.layerAnimation(keyPath: "position").settlingDuration)
    }

    private func elementCount(_ path: CGPath) -> Int {
        var count = 0
        path.applyWithBlock { _ in count += 1 }
        return count
    }
}
