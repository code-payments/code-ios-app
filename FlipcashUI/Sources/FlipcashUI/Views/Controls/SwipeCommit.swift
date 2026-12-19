//
//  SwipeCommit.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Observation

/// Runs a ``SwipeControl``'s send once the thumb commits, and holds what the control shows while it
/// runs: progress, the check for ``SwipeMetrics/successHold`` before the completion, and a failure.
@MainActor @Observable
final class SwipeCommit {

    /// What the thumb shows.
    enum Phase: Equatable {
        case normal
        case loading
        case success
        case failure
    }

    /// What the thumb shows; the thumb sits at the end of the track whenever this isn't `.normal`.
    private(set) var phase: Phase = .normal
    /// Whether the label reads the retry title, from a failed send until the next one succeeds.
    private(set) var offersRetry = false
    /// Whether the track shows the red failure wash.
    private(set) var isWashed = false
    /// Bumped by each failed send, which plays the shake, the error haptic and the announcement.
    private(set) var failures = 0
    /// Whether the last send that ran to an outcome failed.
    private(set) var lastSendFailed = false

    /// Whether a send is under way, from the commit until the check clears.
    var isInFlight: Bool {
        switch phase {
        case .loading, .success: true
        case .normal, .failure: false
        }
    }

    /// Whether the send holds its tray in place: while its action runs, and from a failure until a
    /// send succeeds; false once a send succeeds, so its completion can move the tray on.
    var holdsTray: Bool {
        switch phase {
        case .loading, .failure: true
        case .success: false
        case .normal: lastSendFailed
        }
    }

    @ObservationIgnored private let sleep: (TimeInterval) async throws -> Void
    @ObservationIgnored private var run: Task<Void, Never>?

    /// Creates an idle commit; tests pass a `sleep` that doesn't wait.
    init(sleep: @escaping (TimeInterval) async throws -> Void = { try await Task.sleep(for: .seconds($0)) }) {
        self.sleep = sleep
    }

    /// Starts a send from rest: parks the thumb and runs `action`. With `retries`, a
    /// ``SwipeControlFailure`` returns the thumb to rest under the retry title instead of showing
    /// the cross. With `leavesOnSuccess`, a success runs `completion` at once rather than after the
    /// check's hold, for a caller whose completion carries the control away.
    func start(retries: Bool, leavesOnSuccess: Bool = false, action: @escaping ThrowingAction, completion: ThrowingAction?) {
        guard phase == .normal else { return }
        // Ends the last failure's wash early: a retry clears it at once.
        run?.cancel()
        isWashed = false
        phase = .loading
        run = Task { await send(retries: retries, leavesOnSuccess: leavesOnSuccess, action: action, completion: completion) }
    }

    /// Stops the hold and skips the completion, as when the control leaves the screen. A send
    /// already out still runs to its end.
    func cancel() {
        run?.cancel()
        run = nil
    }

    /// The send itself, from progress to reset; ``start(retries:leavesOnSuccess:action:completion:)`` runs it.
    func send(retries: Bool, leavesOnSuccess: Bool = false, action: @escaping ThrowingAction, completion: ThrowingAction?) async {
        phase = .loading
        // Its own task, so cancelling the hold never cancels a payment that is already out.
        let outcome = await Task { try await action() }.result
        guard !Task.isCancelled else {
            reset()
            return
        }

        switch outcome {
        case .success:
            lastSendFailed = false
            phase = .success
            do {
                if !leavesOnSuccess {
                    try await sleep(SwipeMetrics.successHold)
                }
                try await completion?()
                try await sleep(SwipeMetrics.successRest)
            } catch {}
            offersRetry = false
            reset()

        case .failure(let error):
            guard error is SwipeControlFailure else {
                reset()
                return
            }
            failures += 1
            lastSendFailed = true
            isWashed = true
            if retries {
                phase = .normal
                offersRetry = true
                // Only the wash waits; the thumb is back at rest and can be swiped again.
                try? await sleep(SwipeMetrics.failureHold)
                if !Task.isCancelled { isWashed = false }
            } else {
                phase = .failure
                try? await sleep(SwipeMetrics.failureHold)
                reset()
            }
        }
    }

    private func reset() {
        phase = .normal
        isWashed = false
    }
}
