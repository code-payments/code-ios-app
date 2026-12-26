//
//  SwipeControlTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import QuartzCore
import SwiftUI
import Testing
import UIKit
@testable import FlipcashUI

@Suite("SwipeControl commit threshold")
struct SwipeControlTests {

    @Test("Past 70% of the track commits at any speed")
    func commitsPastSeventyPercent() {
        #expect(SwipeControl.shouldCommit(percent: 0.71, velocity: 0))
        #expect(SwipeControl.shouldCommit(percent: 1.0, velocity: -500))
    }

    @Test("At or below 70% a slow release snaps back")
    func slowReleaseBelowSeventyPercentSnapsBack() {
        #expect(!SwipeControl.shouldCommit(percent: 0.69, velocity: 0))
        #expect(!SwipeControl.shouldCommit(percent: 0.7, velocity: 200))
    }

    @Test("Past 50% a fling faster than 200 points commits")
    func flingPastHalfCommits() {
        #expect(SwipeControl.shouldCommit(percent: 0.51, velocity: 201))
        #expect(!SwipeControl.shouldCommit(percent: 0.51, velocity: 200))
    }

    @Test("At or below 50% even a fast fling snaps back")
    func flingBelowHalfSnapsBack() {
        #expect(!SwipeControl.shouldCommit(percent: 0.49, velocity: 1000))
        #expect(!SwipeControl.shouldCommit(percent: 0.5, velocity: 1000))
    }
}

@Suite("SwipeControl idle motion")
struct SwipeIdleMotionTests {

    @Test("With neither setting on, the effects run while the scene is active and pause otherwise")
    func followsScenePhase() {
        #expect(SwipeIdleMotion.resolve(reduceMotion: false, isLowPower: false, isSceneActive: true) == .running)
        #expect(SwipeIdleMotion.resolve(reduceMotion: false, isLowPower: false, isSceneActive: false) == .paused)
    }

    @Test(
        "Reduce Motion or Low Power Mode holds the effects still in any phase",
        arguments: [(true, false), (false, true), (true, true)],
        [true, false]
    )
    func settingsHoldStill(settings: (reduceMotion: Bool, isLowPower: Bool), isSceneActive: Bool) {
        let motion = SwipeIdleMotion.resolve(
            reduceMotion: settings.reduceMotion,
            isLowPower: settings.isLowPower,
            isSceneActive: isSceneActive
        )
        #expect(motion == .still)
    }

    @Test("The loading thumb holds still only under Reduce Motion where the control asked for it", arguments: [true, false], [true, false])
    func loadingThumb(loadsStill: Bool, reduceMotion: Bool) {
        let look = SwipeLoadingLook.resolve(loadsStill: loadsStill, reduceMotion: reduceMotion)
        #expect((look == .still) == (loadsStill && reduceMotion))
    }
}

@MainActor
@Suite("SwipeControl success check", .serialized)
struct SwipeSuccessCheckTests {

    /// What a swipe to success drew and how long it held the check.
    @MainActor
    private struct Run {
        /// When each frame was taken, in seconds.
        let times: [Double]
        /// How far each frame had gone from the loading thumb (0) to the check (1).
        let progress: [Double]
        /// When the send was released to succeed, on the frames' clock.
        let releasedAt: Double
        let hold: Duration
        let actions: Int
        let completions: Int

        enum Change {
            case fade, snap
            /// The frames were too far apart across the change to tell a fade from a snap.
            case unobserved
        }

        /// The longest a frame may take across the change. A fade crosses from just off the loading
        /// thumb to the check in at least 90 ms, which frames this close can't all miss.
        static let longestFrame = SwipeMetrics.reduceMotionFade / 5

        /// Frames strictly between the loading thumb and the check, which a snap draws none of.
        /// A run whose frames were too far apart there is `unobserved`, so the count follows the
        /// fade and not the runner's frame rate.
        var change: Change {
            // The spinner moves on its own, so the loading thumb is as far from rest as it ever got.
            let loading = zip(times, progress).filter { $0.0 < releasedAt }.map(\.1).max() ?? 0
            guard let arrival = progress.firstIndex(where: { $0 >= 0.9 }),
                  let departure = progress[..<arrival].lastIndex(where: { $0 <= loading + 0.05 })
            else { return .unobserved }
            let across = times[departure...arrival]
            guard zip(across, across.dropFirst()).allSatisfy({ $1 - $0 <= Self.longestFrame }) else {
                return .unobserved
            }
            return arrival - departure - 1 >= 2 ? .fade : .snap
        }
    }

    /// Reads the drawn glyph on every frame the display link delivers.
    @MainActor
    private final class FrameSampler: NSObject {
        private(set) var times: [Double] = []
        private(set) var frames: [[Double]] = []
        private var link: CADisplayLink?
        private let read: () -> [Double]

        init(read: @escaping () -> [Double]) {
            self.read = read
        }

        func start() {
            let link = CADisplayLink(target: self, selector: #selector(tick))
            link.add(to: .main, forMode: .common)
            self.link = link
        }

        func stop() {
            link?.invalidate()
            link = nil
        }

        @objc private func tick() {
            times.append(CACurrentMediaTime())
            frames.append(read())
        }
    }

    @MainActor
    private final class Send {
        private(set) var actions = 0
        private(set) var completions = 0
        private(set) var succeededAt: ContinuousClock.Instant?
        private(set) var completedAt: ContinuousClock.Instant?
        private var pending: CheckedContinuation<Void, Never>?

        var isPending: Bool { pending != nil }

        func action() async {
            actions += 1
            await withCheckedContinuation { pending = $0 }
            succeededAt = .now
        }

        func succeed() {
            pending?.resume()
            pending = nil
        }

        func complete() {
            completions += 1
            completedAt = .now
        }
    }

    private struct Unobserved: Error, CustomStringConvertible {
        let attempts: Int
        let frameGap: Duration
        var description: String {
            "The change to the check was never drawn on frames \(frameGap) apart in \(attempts) swipes"
        }
    }

    /// The first swipe whose change the frames could see, since a loaded runner can draw too few of
    /// them across a 200 ms fade to tell it from a snap.
    private func observedRun(loadsStill: Bool, reduceMotion: Bool) async throws -> Run {
        let attempts = 5
        for _ in 1...attempts {
            let run = try await run(loadsStill: loadsStill, reduceMotion: reduceMotion)
            if run.change != .unobserved { return run }
        }
        throw Unobserved(attempts: attempts, frameGap: .seconds(Run.longestFrame))
    }

    private func run(loadsStill: Bool, reduceMotion: Bool) async throws -> Run {
        let send = Send()
        let control = SwipeControl(text: "Swipe to Withdraw") {
            await send.action()
        } completion: {
            await send.complete()
        }
        let host = HostedWindow(
            ZStack {
                Color.black.ignoresSafeArea()
                control
                    .swipeSuccessTint(.textSuccess)
                    .environment(\.swipeLoadsStill, loadsStill)
                    .environment(\._accessibilityReduceMotion, reduceMotion)
                    .padding(20)
            }
        )
        defer { host.close() }

        try await waitUntil { host.element("Swipe to Withdraw") != nil }
        let button = try #require(host.element("Swipe to Withdraw"))
        let track = button.accessibilityFrame
        // Only the glyph at the parked thumb's center, clear of the glass's edge.
        let glyph = CGRect(
            x: track.maxX - SwipeMetrics.thumbInset - SwipeMetrics.thumbWidth / 2 - 14,
            y: track.midY - 14,
            width: 28,
            height: 28
        )
        #expect(button.accessibilityActivate())
        try await waitUntil { send.isPending }
        // Past the thumb's own park.
        try await Task.sleep(for: .seconds(1))
        let loading = host.pixels(in: glyph)

        let sampler = FrameSampler { host.pixels(in: glyph) }
        sampler.start()
        // Frames of the loading thumb to tell the change from.
        try await Task.sleep(for: .milliseconds(100))
        let releasedAt = CACurrentMediaTime()
        send.succeed()
        try await waitUntil { send.succeededAt != nil }
        try await Task.sleep(for: .milliseconds(600))
        sampler.stop()
        let check = try #require(sampler.frames.last)
        try await waitUntil { send.completedAt != nil }

        let change = zip(loading, check).map { $1 - $0 }
        let length = change.reduce(0) { $0 + $1 * $1 }
        try #require(length > 0, "The check never replaced the loading thumb")
        let progress = sampler.frames.map { frame in
            zip(zip(frame, loading), change).reduce(0) { $0 + ($1.0.0 - $1.0.1) * $1.1 } / length
        }
        let hold = try #require(send.completedAt) - #require(send.succeededAt)
        return Run(
            times: sampler.times,
            progress: progress,
            releasedAt: releasedAt,
            hold: hold,
            actions: send.actions,
            completions: send.completions
        )
    }

    @Test("D2.10: under Reduce Motion the still thumb cross-fades to the check, which holds for a second", .timingSensitive)
    func stillThumbFadesToCheck() async throws {
        let run = try await observedRun(loadsStill: true, reduceMotion: true)
        #expect(run.change == .fade, "\(run.progress)")
        #expect(run.hold >= .seconds(SwipeMetrics.successHold))
        #expect(run.actions == 1)
        #expect(run.completions == 1)
    }

    @Test("Every other thumb still snaps to the check", .timingSensitive, arguments: [(true, false), (false, true), (false, false)])
    func otherThumbsSnap(loadsStill: Bool, reduceMotion: Bool) async throws {
        let look = SwipeLoadingLook.resolve(loadsStill: loadsStill, reduceMotion: reduceMotion)
        #expect(look.checkFade == nil)
        let run = try await observedRun(loadsStill: loadsStill, reduceMotion: reduceMotion)
        #expect(run.change == .snap, "\(run.progress)")
        #expect(run.hold >= .seconds(SwipeMetrics.successHold))
        #expect(run.actions == 1)
        #expect(run.completions == 1)
    }
}
