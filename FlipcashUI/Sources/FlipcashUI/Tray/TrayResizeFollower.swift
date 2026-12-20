//
//  TrayResizeFollower.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI

/// A height that moves to its target along a spring, read once a frame.
///
/// The sheet's detent takes this height on every display-link tick, so the sheet's edge and the
/// card drawn to it move on one clock. A new target starts from the height and speed the last one
/// had reached. The spring's clock starts on the first tick after a target is set, not when it was
/// set: a main thread that stalls in between then costs a late start, not a first frame that has
/// already covered the stall.
nonisolated struct TrayResizeFollower: Equatable, Sendable {

    /// How close to the target, in points and points a second, counts as there.
    private static let restDistance: CGFloat = 0.1
    private static let restSpeed: CGFloat = 5

    private(set) var height: CGFloat
    private(set) var target: CGFloat
    /// Points a second, as of the last tick.
    private(set) var velocity: CGFloat = 0

    private var origin: CGFloat
    private var originVelocity: CGFloat = 0
    private var spring = TrayMotion.resize
    /// When the move began: the first tick after its target was set.
    private var start: TimeInterval?
    private var isMoving = false

    var isSettled: Bool { !isMoving }

    init(height: CGFloat) {
        self.height = height
        self.target = height
        self.origin = height
    }

    /// Heads for `target` on `spring` from the height and speed it has now.
    mutating func retarget(to target: CGFloat, spring: ChatSpring) {
        self.target = target
        self.spring = spring
        origin = height
        originVelocity = velocity
        start = nil
        isMoving = target != height || velocity != 0
    }

    /// Stops where it is.
    mutating func hold() {
        snap(to: height)
    }

    /// Lands on `height` at once.
    mutating func snap(to height: CGFloat) {
        self.height = height
        target = height
        origin = height
        velocity = 0
        originVelocity = 0
        start = nil
        isMoving = false
    }

    /// The height for the frame shown at `targetTimestamp`, on a display link that fired at
    /// `timestamp`.
    mutating func tick(at timestamp: TimeInterval, presenting targetTimestamp: TimeInterval) -> CGFloat {
        guard isMoving else { return height }
        let start = self.start ?? timestamp
        self.start = start
        let elapsed = max(0, targetTimestamp - start)
        let curve = Spring(duration: spring.duration, bounce: spring.bounce)
        let distance = target - origin
        let travelled = curve.value(target: distance, initialVelocity: originVelocity, time: elapsed)
        let speed = curve.velocity(target: distance, initialVelocity: originVelocity, time: elapsed)
        if abs(distance - travelled) < Self.restDistance, abs(speed) < Self.restSpeed {
            snap(to: target)
        } else {
            height = origin + travelled
            velocity = speed
        }
        return height
    }
}
