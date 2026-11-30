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

extension EnvironmentValues {
    /// Holds a ``SwipeControl``'s idle effects still as Low Power Mode does, which the simulator
    /// can't turn on, so the showcase can show that look.
    @Entry var swipeHoldsStill = false
}
