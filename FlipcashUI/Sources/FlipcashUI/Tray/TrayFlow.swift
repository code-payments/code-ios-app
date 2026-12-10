//
//  TrayFlow.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Observation

/// The steps of one tray flow, the trays queued after it, and the direction of the last move, which
/// drive the back control and the step transition.
///
/// A queued tray takes the current one's place when the current one closes, as one person's invite
/// gives way to the next: in a `.tray(…)` sheet, the sheet slides off and comes back up with it.
@Observable @MainActor
public final class TrayFlow<Step: Hashable> {

    /// Which way the flow last moved.
    public enum Direction: Sendable {
        case forward
        case back
    }

    /// The steps from the root to the current one; never empty.
    public private(set) var path: [Step]

    /// The roots of the trays waiting to take this one's place, next first.
    public private(set) var upcoming: [Step]

    /// Which way the flow last moved: forward for a push, back for a pop.
    public private(set) var direction: Direction = .forward

    /// Counts the times a new tray took the old one's place, so each tray's root has its own
    /// identity even when two share a step.
    private(set) var generation = 0

    /// The step on screen.
    public var current: Step { path[path.count - 1] }

    /// Whether there is a step to go back to.
    public var canGoBack: Bool { path.count > 1 }

    /// Creates a flow showing `root`, with the roots of `upcoming` trays to show after it, in order.
    public init(root: Step, then upcoming: [Step] = []) {
        path = [root]
        self.upcoming = upcoming
    }

    /// Moves forward to `step`.
    public func push(_ step: Step) {
        direction = .forward
        path.append(step)
    }

    /// Returns to the previous step; does nothing on the root.
    public func back() {
        guard canGoBack else { return }
        direction = .back
        path.removeLast()
    }

    /// Queues a tray with `root` to show after the ones already waiting.
    public func enqueue(_ root: Step) {
        upcoming.append(root)
    }

    /// Replaces the whole tray with a new one at `root`; a sheet hands off to it once the outgoing
    /// tray's swipe send is neither running nor showing a failure, or once its X lets it go. A
    /// tap-button action doesn't hold the hand-off. The outgoing tray leaves with a sent check
    /// showing, and its completion, which would close the new tray, never runs.
    public func replace(with root: Step) {
        direction = .forward
        generation += 1
        path = [root]
    }

    /// Closes the whole tray: the next queued tray takes its place, or `dismiss` runs when none
    /// waits. A caller calls this once its tray is done, such as after a send's success check.
    public func finish(dismiss: () -> Void) {
        if upcoming.isEmpty {
            dismiss()
        } else {
            replace(with: upcoming.removeFirst())
        }
    }

    /// Does what the tray's X does: goes back a step, or on the root closes this tray as
    /// ``finish(dismiss:)`` does.
    public func close(dismiss: () -> Void) {
        if canGoBack {
            back()
        } else {
            finish(dismiss: dismiss)
        }
    }
}
