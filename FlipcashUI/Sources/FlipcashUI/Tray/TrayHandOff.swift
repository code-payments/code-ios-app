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

/// Moves a tray in a sheet on to the next queued tray: the outgoing tray stays on screen while its
/// swipe send runs or shows a failure, until a send succeeds or its X lets it go, then the sheet slides
/// off with it and back up with the next one.
@MainActor @Observable
final class TrayHandOff<Step: Hashable> {

    /// The generation of the tray on screen; behind the flow's while a hand-off waits or runs.
    private(set) var presentedGeneration: Int
    /// Whether the presented tray's send is running or failed, which holds a hand-off back.
    var isHeldBySend = false
    /// Whether the sheet is sliding off, swapping or sliding back up.
    private(set) var isCycling = false

    @ObservationIgnored private var lastPresented: TrayFlowFrame<Step>
    /// Set when the X closes a tray its send holds, so the hand-off goes ahead regardless.
    @ObservationIgnored private var isHoldReleased = false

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

    /// Starts a hand-off to the flow's tray once no send holds the presented tray and no hand-off is
    /// under way, fading in place rather than sliding with `reduceMotion`; a call that finds either
    /// waits for the next one.
    func advance(_ flow: TrayFlow<Step>, cycle: TraySheetCycle, reduceMotion: Bool) {
        guard !isCycling, isHoldReleased || !isHeldBySend, flow.generation != presentedGeneration else { return }
        isCycling = true
        Task { [weak self, weak flow] in
            await cycle.run(reduceMotion: reduceMotion) {
                guard let self, let flow else { return }
                var transaction = Transaction()
                transaction.disablesAnimations = true
                withTransaction(transaction) {
                    self.presentedGeneration = flow.generation
                }
                self.isHoldReleased = false
            }
            guard let self else { return }
            isCycling = false
            AccessibilityNotification.ScreenChanged(nil).post()
            // The flow may have moved on again while the sheet was down.
            if let flow { advance(flow, cycle: cycle, reduceMotion: reduceMotion) }
        }
    }

    /// Does what the presented tray's X does: closes it through the flow, letting a send's hold go
    /// when that moves it on to the next tray, or, when a send holds it after the flow has moved
    /// on, lets it go to the flow's tray without closing that one. Does
    /// nothing while a hand-off runs. Outside a sheet, the flow's tray is the presented one.
    func close(_ flow: TrayFlow<Step>, cycle: TraySheetCycle?, reduceMotion: Bool, dismiss: () -> Void) {
        guard let cycle else {
            flow.close(dismiss: dismiss)
            return
        }
        guard !isCycling else { return }
        if flow.generation == presentedGeneration {
            flow.close(dismiss: dismiss)
            // The X moved a held tray on to the next queued one, so the hold lets it go.
            isHoldReleased = flow.generation != presentedGeneration
        } else {
            isHoldReleased = true
            advance(flow, cycle: cycle, reduceMotion: reduceMotion)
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
