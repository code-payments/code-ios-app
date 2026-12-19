//
//  SwipeCommitTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
@testable import FlipcashUI

@MainActor
@Suite("SwipeCommit")
struct SwipeCommitTests {

    /// Records what a send does, in order, with a sleep that returns at once.
    @MainActor
    final class Recorder {
        var events: [String] = []
        var washedDuringHold: [Bool] = []
        var phaseDuringHold: [SwipeCommit.Phase] = []
        weak var commit: SwipeCommit?
        var sleepError: Error?

        func makeCommit() -> SwipeCommit {
            let commit = SwipeCommit { [unowned self] seconds in
                events.append("hold \(seconds)")
                washedDuringHold.append(self.commit?.isWashed ?? false)
                phaseDuringHold.append(self.commit?.phase ?? .normal)
                if let sleepError { throw sleepError }
            }
            self.commit = commit
            return commit
        }
    }

    struct OtherError: Error {}

    @Test("The check holds for a second before the completion runs, and a second after")
    func successHoldsBeforeCompletion() async {
        let recorder = Recorder()
        let commit = recorder.makeCommit()
        var phaseDuringCompletion: SwipeCommit.Phase?

        await commit.send(
            retries: false,
            action: { recorder.events.append("action") },
            completion: {
                recorder.events.append("completion")
                phaseDuringCompletion = commit.phase
            }
        )

        #expect(recorder.events == ["action", "hold 1.0", "completion", "hold 1.0"])
        #expect(phaseDuringCompletion == .success)
        #expect(commit.phase == .normal)
    }

    @Test("A hold cut short skips the completion")
    func cancelledHoldSkipsCompletion() async {
        let recorder = Recorder()
        recorder.sleepError = CancellationError()
        let commit = recorder.makeCommit()

        await commit.send(
            retries: false,
            action: {},
            completion: { recorder.events.append("completion") }
        )

        #expect(!recorder.events.contains("completion"))
        #expect(commit.phase == .normal)
    }

    @Test("The send counts as in flight while it runs and while its check shows")
    func inFlightThroughHold() async {
        let recorder = Recorder()
        let commit = recorder.makeCommit()
        var inFlightDuringAction = false

        await commit.send(
            retries: false,
            action: { inFlightDuringAction = commit.isInFlight },
            completion: nil
        )

        #expect(inFlightDuringAction)
        #expect(recorder.phaseDuringHold.allSatisfy { $0 == .success })
        #expect(!commit.isInFlight)
    }

    @Test("A send holds its tray only until its action returns, so its completion can move the tray on")
    func holdEndsBeforeCompletion() async {
        let recorder = Recorder()
        let commit = recorder.makeCommit()
        var heldDuringAction = false
        var heldDuringCompletion = true

        await commit.send(
            retries: false,
            action: { heldDuringAction = commit.holdsTray },
            completion: { heldDuringCompletion = commit.holdsTray }
        )

        #expect(heldDuringAction)
        #expect(!heldDuringCompletion)
        #expect(!commit.holdsTray)
    }

    @Test("A failed send holds its tray until a send succeeds", arguments: [true, false])
    func failureHoldsTrayUntilSuccess(retries: Bool) async {
        let recorder = Recorder()
        let commit = recorder.makeCommit()
        var heldDuringCompletion = true

        await commit.send(retries: retries, action: { throw SwipeControlFailure() }, completion: nil)
        #expect(commit.phase == .normal)
        #expect(commit.holdsTray)

        await commit.send(retries: retries, action: {}, completion: { heldDuringCompletion = commit.holdsTray })
        #expect(!heldDuringCompletion)
        #expect(!commit.holdsTray)
    }

    @Test("With a retry, a failed send returns the thumb to rest under the retry title")
    func retryReturnsToRest() async {
        let recorder = Recorder()
        let commit = recorder.makeCommit()

        await commit.send(retries: true, action: { throw SwipeControlFailure() }, completion: nil)

        #expect(commit.phase == .normal)
        #expect(commit.offersRetry)
        #expect(commit.failures == 1)
        #expect(recorder.phaseDuringHold == [.normal])
        #expect(recorder.washedDuringHold == [true])
        #expect(!commit.isWashed)
    }

    @Test("Without a retry, a failed send shows the cross for the hold, then resets")
    func failureWithoutRetryShowsCross() async {
        let recorder = Recorder()
        let commit = recorder.makeCommit()

        await commit.send(retries: false, action: { throw SwipeControlFailure() }, completion: nil)

        #expect(recorder.phaseDuringHold == [.failure])
        #expect(commit.phase == .normal)
        #expect(!commit.offersRetry)
        #expect(commit.failures == 1)
    }

    @Test("Any other error resets silently")
    func otherErrorResetsSilently() async {
        let recorder = Recorder()
        let commit = recorder.makeCommit()

        await commit.send(retries: true, action: { throw OtherError() }, completion: nil)

        #expect(recorder.events.isEmpty)
        #expect(commit.phase == .normal)
        #expect(commit.failures == 0)
        #expect(!commit.offersRetry)
    }

    @Test("A send that succeeds after a failure drops the retry title")
    func successClearsRetry() async {
        let recorder = Recorder()
        let commit = recorder.makeCommit()

        await commit.send(retries: true, action: { throw SwipeControlFailure() }, completion: nil)
        await commit.send(retries: true, action: {}, completion: nil)

        #expect(!commit.offersRetry)
        #expect(commit.failures == 1)
    }

    @Test("A control that leaves on success runs the completion at once, with no check hold")
    func leavingOnSuccessSkipsHold() async {
        let recorder = Recorder()
        let commit = recorder.makeCommit()

        await commit.send(
            retries: false,
            leavesOnSuccess: true,
            action: { recorder.events.append("action") },
            completion: { recorder.events.append("completion") }
        )

        #expect(recorder.events == ["action", "completion", "hold 1.0"])
        #expect(commit.phase == .normal)
    }

    @Test("The thumb seats on the seat spring only when it leaves on success and is parking")
    func thumbSpring() {
        #expect(SwipeMetrics.seat == ChatSpring(duration: 0.2, bounce: 0))
        #expect(SwipeMetrics.thumbSpring(parked: true, leavesOnSuccess: true) == SwipeMetrics.seat)
        #expect(SwipeMetrics.thumbSpring(parked: false, leavesOnSuccess: true) == SwipeMetrics.snapBack)
        #expect(SwipeMetrics.thumbSpring(parked: true, leavesOnSuccess: false) == SwipeMetrics.snapBack)
    }
}
