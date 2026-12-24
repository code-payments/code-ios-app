//
//  SwipeIdleMotion.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI

/// What a ``SwipeControl``'s idle effects, the label's shimmer and the thumb's nudge, do.
nonisolated enum SwipeIdleMotion: Equatable {

    /// The band sweeps the label and the thumb nudges.
    case running

    /// A fixed ramp stands in for the band and the thumb rests.
    case still

    /// The band and the nudge stop while the scene isn't active.
    case paused

    /// The motion for Reduce Motion, Low Power Mode and the scene's phase. Either setting wins over
    /// the phase, since the still look draws nothing new while it's up.
    static func resolve(reduceMotion: Bool, isLowPower: Bool, isSceneActive: Bool) -> SwipeIdleMotion {
        if reduceMotion || isLowPower {
            return .still
        }
        return isSceneActive ? .running : .paused
    }
}

/// What a ``SwipeControl``'s thumb shows while its action runs.
nonisolated enum SwipeLoadingLook: Equatable {

    /// The spinner turns.
    case spinner

    /// A glyph that doesn't move.
    case still

    /// The look for Reduce Motion, which only a control inside
    /// ``SwiftUICore/View/swipeLoadsStill()`` follows.
    static func resolve(loadsStill: Bool, reduceMotion: Bool) -> SwipeLoadingLook {
        loadsStill && reduceMotion ? .still : .spinner
    }

    /// How the thumb changes to the success check: the still glyph fades to it, the spinner snaps.
    @MainActor var checkFade: Animation? {
        switch self {
        case .spinner: nil
        case .still: .easeInOut(duration: SwipeMetrics.reduceMotionFade)
        }
    }
}

extension EnvironmentValues {
    /// Holds a ``SwipeControl``'s idle effects still as Low Power Mode does, which the simulator
    /// can't turn on, so the showcase can show that look.
    @Entry var swipeHoldsStill = false

    /// Whether a ``SwipeControl`` below hands off on success: its thumb seats on
    /// ``SwipeMetrics/seat`` and its completion runs with no check hold. Set by
    /// ``SwiftUICore/View/swipeLeavesOnSuccess()``.
    @Entry var swipeLeavesOnSuccess = false

    /// The color of a ``SwipeControl``'s success check. Set by
    /// ``SwiftUICore/View/swipeSuccessTint(_:)``.
    @Entry var swipeSuccessTint = Color.textMain

    /// Whether a ``SwipeControl``'s thumb stops spinning under Reduce Motion while its action runs.
    /// Set by ``SwiftUICore/View/swipeLoadsStill()``.
    @Entry var swipeLoadsStill = false
}

extension View {
    /// Draws the success check of every ``SwipeControl`` below in `color`.
    public func swipeSuccessTint(_ color: Color) -> some View {
        environment(\.swipeSuccessTint, color)
    }

    /// Makes every ``SwipeControl`` below show a glyph that doesn't move in place of the spinner
    /// while its action runs, when Reduce Motion is on.
    public func swipeLoadsStill() -> some View {
        environment(\.swipeLoadsStill, true)
    }

    /// Makes every ``SwipeControl`` below leave on success: the thumb seats at the end in 0.2 s and
    /// the completion runs as soon as the action succeeds, for a completion that carries the control
    /// off screen on its own motion.
    public func swipeLeavesOnSuccess() -> some View {
        environment(\.swipeLeavesOnSuccess, true)
    }
}
