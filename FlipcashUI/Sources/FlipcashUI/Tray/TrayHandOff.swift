//
//  TrayHandOff.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI

/// The part of a ``TrayFlow`` a tray draws: its tray, its steps and the way it last moved.
struct TrayFlowFrame<Step: Hashable>: Equatable {
    let generation: Int
    let path: [Step]
    let direction: TrayFlow<Step>.Direction

    init(_ flow: TrayFlow<Step>) {
        generation = flow.generation
        path = flow.path
        direction = flow.direction
    }

    var current: Step { path[path.count - 1] }
    var canGoBack: Bool { path.count > 1 }
}

/// Moves a tray in a sheet on to the next queued tray: the outgoing tray stays on screen until its
/// send action ends, then the sheet slides off with it and back up with the next one.
@MainActor @Observable
final class TrayHandOff<Step: Hashable> {

    /// The generation of the tray on screen; behind the flow's while a hand-off waits or runs.
    private(set) var presentedGeneration: Int
    /// Whether the presented tray's send action is running, which holds a hand-off back.
    var isSendActionRunning = false
    /// Whether the sheet is sliding off, swapping or sliding back up.
    private(set) var isCycling = false

    @ObservationIgnored private var lastPresented: TrayFlowFrame<Step>

    init(flow: TrayFlow<Step>) {
        presentedGeneration = flow.generation
        lastPresented = TrayFlowFrame(flow)
    }

    /// What the tray draws: the flow as it is, or the outgoing tray as it last was while the flow
    /// has moved on to a tray that isn't presented yet.
    func frame(of flow: TrayFlow<Step>) -> TrayFlowFrame<Step> {
        guard flow.generation == presentedGeneration else { return lastPresented }
        lastPresented = TrayFlowFrame(flow)
        return lastPresented
    }

    /// Starts a hand-off to the flow's tray once no send action runs and no hand-off is under way,
    /// fading in place rather than sliding with `reduceMotion`; a call that finds either waits for
    /// the next one.
    func advance(_ flow: TrayFlow<Step>, cycle: TraySheetCycle, reduceMotion: Bool) {
        guard !isCycling, !isSendActionRunning, flow.generation != presentedGeneration else { return }
        isCycling = true
        Task { [weak self, weak flow] in
            await cycle.run(reduceMotion: reduceMotion) {
                guard let self, let flow else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    self.presentedGeneration = flow.generation
                }
            }
            guard let self else { return }
            isCycling = false
            AccessibilityNotification.ScreenChanged(nil).post()
            // The flow may have moved on again while the sheet was down.
            if let flow { advance(flow, cycle: cycle, reduceMotion: reduceMotion) }
        }
    }
}

/// The enclosing tray sheet's dismiss-and-present, which a tray runs to hand off to the next
/// queued tray. Nil outside `.tray(…)`.
@MainActor @Observable
final class TraySheetCycle {

    /// Whether the sheet is cycling; the host holds off taps and dismissal while it is, until the
    /// incoming tray reads as at rest.
    private(set) var isRunning = false

    @ObservationIgnored weak var driver: TraySheetDriver?

    /// Slides the sheet off as a dismiss does, runs `swap` while it is hidden, then slides it back
    /// up as a present does; with `reduceMotion`, fades it out and back in place instead.
    func run(reduceMotion: Bool, swap: () -> Void) async {
        isRunning = true
        defer { isRunning = false }
        guard let driver else {
            swap()
            return
        }
        await driver.cycle(reduceMotion: reduceMotion, swap: swap)
    }
}

extension EnvironmentValues {
    /// The enclosing tray sheet's cycle; set by `.tray(…)`.
    @Entry var traySheetCycle: TraySheetCycle?
}
