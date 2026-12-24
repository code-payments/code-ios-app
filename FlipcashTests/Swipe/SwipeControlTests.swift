//
//  SwipeControlTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import Testing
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
    private struct Run {
        /// How far each frame had gone from the loading thumb (0) to the check (1).
        let progress: [Double]
        let hold: Duration
        let actions: Int
        let completions: Int

        var blendedFrames: Int { progress.count { (0.1...0.9).contains($0) } }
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

        send.succeed()
        try await waitUntil { send.succeededAt != nil }
        var frames: [[Double]] = []
        let start = ContinuousClock.now
        while ContinuousClock.now - start < .milliseconds(600) {
            frames.append(host.pixels(in: glyph))
            try await Task.sleep(for: .milliseconds(8))
        }
        let check = try #require(frames.last)
        try await waitUntil { send.completedAt != nil }

        let change = zip(loading, check).map { $1 - $0 }
        let length = change.reduce(0) { $0 + $1 * $1 }
        try #require(length > 0, "The check never replaced the loading thumb")
        let progress = frames.map { frame in
            zip(zip(frame, loading), change).reduce(0) { $0 + ($1.0.0 - $1.0.1) * $1.1 } / length
        }
        let hold = try #require(send.completedAt) - #require(send.succeededAt)
        return Run(progress: progress, hold: hold, actions: send.actions, completions: send.completions)
    }

    @Test("D2.10: under Reduce Motion the still thumb cross-fades to the check, which holds for a second", .timingSensitive)
    func stillThumbFadesToCheck() async throws {
        let run = try await run(loadsStill: true, reduceMotion: true)
        #expect(run.blendedFrames >= 2, "\(run.progress)")
        #expect(run.hold >= .seconds(SwipeMetrics.successHold))
        #expect(run.actions == 1)
        #expect(run.completions == 1)
    }

    @Test("Every other thumb still snaps to the check", .timingSensitive, arguments: [(true, false), (false, true), (false, false)])
    func otherThumbsSnap(loadsStill: Bool, reduceMotion: Bool) async throws {
        let look = SwipeLoadingLook.resolve(loadsStill: loadsStill, reduceMotion: reduceMotion)
        #expect(look.checkFade == nil)
        let run = try await run(loadsStill: loadsStill, reduceMotion: reduceMotion)
        #expect(run.blendedFrames < 2, "\(run.progress)")
        #expect(run.hold >= .seconds(SwipeMetrics.successHold))
        #expect(run.actions == 1)
        #expect(run.completions == 1)
    }
}
