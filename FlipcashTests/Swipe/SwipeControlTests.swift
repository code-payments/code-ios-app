//
//  SwipeControlTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import CoreGraphics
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
