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
/// Each text rides that spring on its own, from its place in the draft to its place in the thread.
@MainActor
@Suite("Ticket flight timeline")
struct TicketFlightTimelineTests {

    /// The draft ticket's parts at 338 pt: no From line, perforation at 96.
    private static let draftParts: [TicketElement: TicketFlightTimeline.Part] = parts([
        .label: CGRect(x: 16, y: 14, width: 52, height: 16),
        .headline: CGRect(x: 238, y: 13, width: 84, height: 20),
        .title: CGRect(x: 16, y: 39, width: 110, height: 29),
        .rule: CGRect(x: 16, y: 95.5, width: 306, height: 1),
        .status: CGRect(x: 16, y: 109, width: 110, height: 16),
        .collectedLabel: CGRect(x: 16, y: 137, width: 60, height: 17),
        .collectedTotal: CGRect(x: 283, y: 137, width: 39, height: 17),
    ])

    /// The thread's ticket's parts at 264 pt: the From line opens the perforation to 117.
    private static let landedParts: [TicketElement: TicketFlightTimeline.Part] = parts([
        .label: CGRect(x: 16, y: 14, width: 52, height: 16),
        .headline: CGRect(x: 164, y: 13, width: 84, height: 20),
        .title: CGRect(x: 16, y: 39, width: 110, height: 29),
        .from: CGRect(x: 16, y: 74, width: 170, height: 16),
        .rule: CGRect(x: 16, y: 116.5, width: 232, height: 1),
        .status: CGRect(x: 16, y: 130, width: 110, height: 16),
        .collectedLabel: CGRect(x: 16, y: 158, width: 60, height: 17),
        .collectedTotal: CGRect(x: 209, y: 158, width: 39, height: 17),
    ])

    /// Each frame with a crop a point larger all round, as a snapshot cuts them.
    private static func parts(_ frames: [TicketElement: CGRect]) -> [TicketElement: TicketFlightTimeline.Part] {
        frames.mapValues { TicketFlightTimeline.Part(frame: $0, crop: $0.insetBy(dx: -1, dy: -1)) }
    }

    private static func timeline(
        draft: [TicketElement: TicketFlightTimeline.Part] = draftParts,
        landed: [TicketElement: TicketFlightTimeline.Part] = landedParts
    ) -> TicketFlightTimeline {
        TicketFlightTimeline(
            source: CGRect(x: 32, y: 520, width: 338, height: 196),
            target: CGRect(x: 122, y: 610, width: 264, height: 214),
            sourcePerforation: 96,
            targetPerforation: 117,
            sourceParts: draft,
            targetParts: landed
        )
    }

    private let timeline = Self.timeline()
    private let fromFill = UIColor.red.cgColor
    private let toFill = UIColor.blue.cgColor

    private func animation(_ layer: TicketFlightLayer, _ keyPath: String, in set: [TicketFlightLayer: [CAAnimation]]) throws -> CABasicAnimation {
        let found = set[layer]?.compactMap { $0 as? CABasicAnimation }.first { $0.keyPath == keyPath }
        return try #require(found, "no \(keyPath) animation on \(layer)")
    }

    private func opacity(_ layer: TicketFlightLayer, in set: [TicketFlightLayer: [CAAnimation]]) -> CAPropertyAnimation? {
        set[layer]?.compactMap { $0 as? CAPropertyAnimation }.first { $0.keyPath == "opacity" }
    }

    private func scale(_ value: Any?) -> CGFloat? {
        (value as? NSValue).map { CATransform3DGetAffineTransform($0.caTransform3DValue).a }
    }

    private func point(_ value: Any?) -> CGPoint? {
        (value as? NSValue)?.cgPointValue
    }

    @Test("Every settle spring is the thread's delivered spring, starting with its batch")
    func settleRidesDeliveredSpring() {
        let reference = ChatMotion.delivered.layerAnimation(keyPath: "position")
        let springs = timeline.settleAnimations(fill: fromFill, to: toFill).values.flatMap { $0 }.compactMap { $0 as? CASpringAnimation }
        #expect(springs.count >= 15)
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

    @Test("The flier drops its lift as it lands")
    func flierDropsLift() throws {
        let set = timeline.settleAnimations(fill: fromFill, to: toFill)
        let shadow = try animation(.flier, "shadowOpacity", in: set)
        #expect(shadow.fromValue as? Float == 0.14 && shadow.toValue as? Float == 0)
        let lift = try animation(.flier, "transform", in: set)
        #expect(scale(lift.fromValue) == 1.02 && scale(lift.toValue) == 1)
    }

    @Test(
        "Each text the two tickets share is one layer that travels from its draft place to its landed place",
        arguments: [TicketElement.label, .headline, .title, .status, .collectedLabel, .collectedTotal]
    )
    func sharedTextTravels(_ element: TicketElement) throws {
        let set = timeline.settleAnimations(fill: fromFill, to: toFill)
        let from = try #require(Self.draftParts[element])
        let to = try #require(Self.landedParts[element])
        #expect(timeline.carry(of: element) == .shared)
        // One copy: the draft's own pixels, so the first frame is the tray's ticket exactly.
        #expect(set[.landed(element)] == nil)
        let position = try animation(.draft(element), "position", in: set)
        #expect(point(position.fromValue) == from.crop.origin)
        let shift = CGPoint(x: to.frame.minX - from.frame.minX, y: to.frame.minY - from.frame.minY)
        #expect(point(position.toValue) == CGPoint(x: from.crop.minX + shift.x, y: from.crop.minY + shift.y))
        #expect(opacity(.draft(element), in: set) == nil)
        #expect(set[.draft(element)]?.count == 1)
    }

    @Test("The trailing amount and total slide in with the narrowing card, the leading text stays put")
    func trailingTextFollowsEdge() throws {
        let set = timeline.settleAnimations(fill: fromFill, to: toFill)
        for element in [TicketElement.headline, .collectedTotal] {
            let position = try animation(.draft(element), "position", in: set)
            #expect(try #require(point(position.toValue)).x - (try #require(point(position.fromValue))).x == -74)
        }
        let label = try animation(.draft(.label), "position", in: set)
        #expect(point(label.toValue) == point(label.fromValue))
    }

    @Test("Each text's frame moves monotonically from its draft frame to its landed frame")
    func textFramesInterpolate() throws {
        for element in [TicketElement.label, .headline, .title, .status, .collectedLabel, .collectedTotal] {
            let from = try #require(Self.draftParts[element]).frame
            let to = try #require(Self.landedParts[element]).frame
            #expect(timeline.frame(of: element, at: 0) == from)
            #expect(timeline.frame(of: element, at: 1) == to)
            var previous = from
            for step in 1...20 {
                let frame = try #require(timeline.frame(of: element, at: CGFloat(step) / 20))
                #expect((frame.minX - previous.minX) * (to.minX - from.minX) >= 0, "\(element) x turned back at \(step)")
                #expect((frame.minY - previous.minY) * (to.minY - from.minY) >= 0, "\(element) y turned back at \(step)")
                #expect(frame.size == from.size)
                previous = frame
            }
        }
        let halfway = try #require(timeline.frame(of: .headline, at: 0.5))
        #expect(abs(halfway.maxX - (322 + 248) / 2) < 1e-9, "headline maxX \(halfway.maxX)")
    }

    @Test("The perforation's line narrows with the card and rides the notches")
    func ruleNarrows() throws {
        let set = timeline.settleAnimations(fill: fromFill, to: toFill)
        #expect(timeline.carry(of: .rule) == .narrowing)
        let position = try animation(.draft(.rule), "position", in: set)
        #expect(point(position.fromValue) == CGPoint(x: 15, y: 94.5))
        #expect(point(position.toValue) == CGPoint(x: 15, y: 115.5))
        let bounds = try animation(.draft(.rule), "bounds.size", in: set)
        #expect((bounds.fromValue as? NSValue)?.cgSizeValue == CGSize(width: 308, height: 3))
        #expect((bounds.toValue as? NSValue)?.cgSizeValue == CGSize(width: 234, height: 3))
        #expect(set[.landed(.rule)] == nil)
    }

    @Test("The From line, which only the sent ticket has, fades in at its landed place on the settle")
    func fromLineArrives() throws {
        let set = timeline.settleAnimations(fill: fromFill, to: toFill)
        #expect(timeline.carry(of: .from) == .arriving)
        #expect(set[.draft(.from)] == nil)
        let fade = try #require(opacity(.landed(.from), in: set) as? CASpringAnimation)
        #expect(fade.fromValue as? Float == 0 && fade.toValue as? Float == 1)
        #expect(set[.landed(.from)]?.contains { ($0 as? CAPropertyAnimation)?.keyPath == "position" } == false)
        #expect(timeline.frame(of: .from, at: 0) == Self.landedParts[.from]?.frame)
    }

    @Test("A part only the draft has fades out where it is")
    func draftOnlyPartLeaves() throws {
        var landed = Self.landedParts
        landed[.status] = nil
        let leaving = Self.timeline(landed: landed)
        let set = leaving.settleAnimations(fill: fromFill, to: toFill)
        #expect(leaving.carry(of: .status) == .leaving)
        let fade = try #require(opacity(.draft(.status), in: set) as? CASpringAnimation)
        #expect(fade.fromValue as? Float == 1 && fade.toValue as? Float == 0)
        #expect(set[.landed(.status)] == nil)
    }

    @Test("A title the thread wraps differently hands over on the move, never drawing two copies")
    func rewrappedTitleHandsOver() throws {
        var landed = Self.landedParts
        landed[.title] = TicketFlightTimeline.Part(
            frame: CGRect(x: 16, y: 39, width: 232, height: 58),
            crop: CGRect(x: 15, y: 38, width: 234, height: 60)
        )
        let rewrapped = Self.timeline(landed: landed)
        let set = rewrapped.settleAnimations(fill: fromFill, to: toFill)
        #expect(rewrapped.carry(of: .title) == .rewrapped)
        let out = try #require(opacity(.draft(.title), in: set) as? CAKeyframeAnimation)
        let into = try #require(opacity(.landed(.title), in: set) as? CAKeyframeAnimation)
        let outValues = try #require(out.values as? [Float])
        let intoValues = try #require(into.values as? [Float])
        #expect(outValues.first == 1 && outValues.last == 0)
        #expect(intoValues.first == 0 && intoValues.last == 1)
        #expect(out.keyTimes == into.keyTimes && out.duration == into.duration)
        for i in 0..<(outValues.count - 1) {
            let draftDrawn = max(outValues[i], outValues[i + 1]) > 0
            let landedDrawn = max(intoValues[i], intoValues[i + 1]) > 0
            #expect(!(draftDrawn && landedDrawn), "both titles drawn in segment \(i)")
        }
        // Both copies ride one move, so whichever shows sits on the same line.
        let draftFrom = try #require(point(try animation(.draft(.title), "position", in: set).fromValue))
        let draftTo = try #require(point(try animation(.draft(.title), "position", in: set).toValue))
        let landedFrom = try #require(point(try animation(.landed(.title), "position", in: set).fromValue))
        let landedTo = try #require(point(try animation(.landed(.title), "position", in: set).toValue))
        #expect(landedTo == CGPoint(x: 15, y: 38))
        #expect(landedTo.x - landedFrom.x == draftTo.x - draftFrom.x)
        #expect(landedTo.y - landedFrom.y == draftTo.y - draftFrom.y)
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
