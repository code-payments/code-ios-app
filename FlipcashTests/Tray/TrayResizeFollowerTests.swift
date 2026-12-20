//
//  TrayResizeFollowerTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import SwiftUI
import Testing
@testable import FlipcashUI

@Suite("Tray resize follower")
struct TrayResizeFollowerTests {

    private static let frame: TimeInterval = 1.0 / 60

    /// The furthest a critically damped spring moves in one frame of a move `distance` long.
    private static func fastestFrame(_ distance: CGFloat, on spring: ChatSpring) -> CGFloat {
        let omega = 2 * Double.pi / spring.duration
        return abs(distance) * CGFloat(omega / M_E * frame) + 0.01
    }

    /// Ticks `follower` once a frame from `start`, returning each height.
    private static func run(
        _ follower: inout TrayResizeFollower,
        from start: TimeInterval,
        frames: Int
    ) -> [CGFloat] {
        (0..<frames).map { index in
            let now = start + Double(index) * frame
            return follower.tick(at: now, presenting: now + frame)
        }
    }

    @Test("A new target leaves the height where it is until the first frame")
    func seedsFromCurrentHeight() {
        var follower = TrayResizeFollower(height: 594.33)
        follower.retarget(to: 350.33, spring: TrayMotion.resize)

        #expect(follower.height == 594.33)
        #expect(follower.target == 350.33)
        #expect(!follower.isSettled)
    }

    @Test("The first frame moves one frame's worth, however long the main thread stalled before it")
    func firstFrameAfterStallMovesOneFrame() {
        var follower = TrayResizeFollower(height: 594.33)
        follower.retarget(to: 350.33, spring: TrayMotion.resize)

        // The retarget happened at 10.0; the display link first fires 0.2 s later.
        let first = follower.tick(at: 10.2, presenting: 10.2 + Self.frame)

        let expected = 594.33 + Spring(duration: 0.35, bounce: 0).value(target: 350.33 - 594.33, time: Self.frame)
        #expect(abs(first - expected) < 0.001)
        #expect(594.33 - first < Self.fastestFrame(244, on: TrayMotion.resize))
        #expect(first < 594.33)
    }

    @Test("A shrink moves down every frame, never more than the spring's fastest frame, and lands on the target")
    func shrinkIsMonotonicWithoutSnap() {
        var follower = TrayResizeFollower(height: 594.33)
        follower.retarget(to: 350.33, spring: TrayMotion.resize)

        let heights = Self.run(&follower, from: 3, frames: 90)

        var previous: CGFloat = 594.33
        for height in heights {
            #expect(height <= previous)
            #expect(previous - height <= Self.fastestFrame(244, on: TrayMotion.resize))
            previous = height
        }
        #expect(heights.last == 350.33)
        #expect(follower.isSettled)
        // Still on its way at the spring's duration less a few frames: it did not get there early.
        #expect(heights[10] > 350.33 + 10)
    }

    @Test("A growth moves up every frame and lands on the target")
    func growthIsMonotonic() {
        var follower = TrayResizeFollower(height: 594.33)
        follower.retarget(to: 621.45, spring: TrayMotion.resize)

        let heights = Self.run(&follower, from: 7, frames: 90)

        var previous: CGFloat = 594.33
        for height in heights {
            #expect(height >= previous)
            previous = height
        }
        #expect(heights.first! < 596)
        #expect(heights.last == 621.45)
    }

    @Test("Each frame is where SwiftUI's spring of the same duration is")
    func matchesTheSwiftUISpring() {
        var follower = TrayResizeFollower(height: 621.45)
        let spring = TrayMotion.keyboard(duration: 0.3833)
        follower.retarget(to: 594.33, spring: spring)

        let heights = Self.run(&follower, from: 1, frames: 12)

        for (index, height) in heights.enumerated() {
            let time = Double(index + 1) * Self.frame
            let expected = 621.45 + Spring(duration: spring.duration, bounce: 0).value(target: 594.33 - 621.45, time: time)
            #expect(abs(height - expected) < 0.001)
        }
    }

    @Test("A dropped frame moves by the time that passed")
    func droppedFrameUsesElapsedTime() {
        var follower = TrayResizeFollower(height: 594.33)
        follower.retarget(to: 350.33, spring: TrayMotion.resize)
        _ = follower.tick(at: 5, presenting: 5 + Self.frame)

        // Three frames later, with two dropped.
        let late = follower.tick(at: 5 + 3 * Self.frame, presenting: 5 + 4 * Self.frame)

        let expected = 594.33 + Spring(duration: 0.35, bounce: 0).value(target: 350.33 - 594.33, time: 4 * Self.frame)
        #expect(abs(late - expected) < 0.001)
    }

    @Test("A new target mid-flight starts from the height and speed it had, with no jump")
    func retargetMidFlightCarriesOn() {
        var follower = TrayResizeFollower(height: 621.45)
        follower.retarget(to: 350.33, spring: TrayMotion.resize)
        let before = Self.run(&follower, from: 2, frames: 6)
        let lastStep = before[5] - before[4]
        let speedBefore = follower.velocity

        follower.retarget(to: 400, spring: TrayMotion.resize)
        #expect(follower.height == before[5])
        #expect(abs(follower.velocity - speedBefore) < 0.001)

        let after = Self.run(&follower, from: 2 + 6 * Self.frame, frames: 120)

        // Still heading down on the first frame, at about the speed it had.
        #expect(after[0] < before[5])
        #expect(abs((after[0] - before[5]) - lastStep) < abs(lastStep) * 0.5)
        var previous = before[5]
        for height in after {
            #expect(height <= previous)
            #expect(previous - height <= abs(lastStep) + 0.01)
            previous = height
        }
        #expect(after.last == 400)
    }

    @Test("A hold stops the height where it is")
    func holdStops() {
        var follower = TrayResizeFollower(height: 594.33)
        follower.retarget(to: 350.33, spring: TrayMotion.resize)
        let moving = Self.run(&follower, from: 0, frames: 5)

        follower.hold()

        #expect(follower.isSettled)
        #expect(follower.velocity == 0)
        #expect(follower.tick(at: 1, presenting: 1 + Self.frame) == moving[4])
        #expect(moving[4] < 594.33)
        #expect(moving[4] > 350.33)
    }

    @Test("A snap lands at once")
    func snapLands() {
        var follower = TrayResizeFollower(height: 350.33)
        follower.retarget(to: 621.45, spring: TrayMotion.resize)
        _ = follower.tick(at: 0, presenting: Self.frame)

        follower.snap(to: 594.33)

        #expect(follower.height == 594.33)
        #expect(follower.isSettled)
        #expect(follower.tick(at: 1, presenting: 1 + Self.frame) == 594.33)
    }

    @Test("The keyboard's spring is the one UIKit moves the keyboard on")
    func keyboardSpringMatchesUIKit() {
        // UIKit's keyboard animation, as measured: CASpringAnimation with a 0.3833 s duration,
        // mass 1, stiffness 555.0265 and damping 47.118.
        let spring = TrayMotion.keyboard(duration: 0.3833)

        #expect(abs(spring.stiffness - 555.0265) < 1)
        #expect(abs(spring.damping - 47.118) < 0.1)
        #expect(spring.bounce == 0)
    }
}
