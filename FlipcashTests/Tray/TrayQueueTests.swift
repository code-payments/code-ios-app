//
//  TrayQueueTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
@testable import FlipcashUI

@MainActor
@Suite("TrayFlow queue")
struct TrayQueueTests {

    @Test("The X on the root swaps in the next queued tray instead of dismissing")
    func closeSwapsInNext() {
        let flow = TrayFlow(root: "bob", then: ["carol"])
        var dismissed = false

        flow.close { dismissed = true }

        #expect(!dismissed)
        #expect(flow.path == ["carol"])
        #expect(flow.upcoming.isEmpty)
        #expect(flow.generation == 1)
    }

    @Test("The X on the last tray dismisses the sheet")
    func closeDismissesWhenQueueEmpty() {
        let flow = TrayFlow(root: "bob", then: ["carol"])
        var dismissals = 0

        flow.close { dismissals += 1 }
        flow.close { dismissals += 1 }

        #expect(dismissals == 1)
        #expect(flow.current == "carol")
    }

    @Test("The X still goes back a step before closing the tray")
    func closeGoesBackFirst() {
        let flow = TrayFlow(root: "bob", then: ["carol"])
        flow.push("bob-fee")

        flow.close {}

        #expect(flow.path == ["bob"])
        #expect(flow.generation == 0)
    }

    @Test("Finishing from a later step replaces the whole path with the next tray's root")
    func finishReplacesWholePath() {
        let flow = TrayFlow(root: "bob", then: ["carol"])
        flow.push("bob-fee")

        flow.finish {}

        #expect(flow.path == ["carol"])
        #expect(!flow.canGoBack)
        #expect(flow.direction == .forward)
    }

    @Test("A tray queued later shows after the ones already waiting")
    func enqueueAppends() {
        let flow = TrayFlow(root: "bob", then: ["carol"])
        flow.enqueue("dave")

        flow.finish {}
        flow.finish {}

        #expect(flow.current == "dave")
    }

    @Test("The same step in a later tray has a new identity")
    func sameStepNewIdentity() {
        let flow = TrayFlow(root: "bob", then: ["bob"])
        let before = TrayStepIdentity(generation: flow.generation, step: flow.current)

        flow.finish {}

        #expect(TrayStepIdentity(generation: flow.generation, step: flow.current) != before)
    }
}

@MainActor
@Suite("TrayAction swipe")
struct TrayActionSwipeTests {

    @Test("A swipe takes the primary's place")
    func swipeTakesPrimarySlot() {
        let swipe = TrayAction(swipe: "Swipe to Invite", action: {})
        let primary = TrayAction("Send") {}

        #expect(swipe.role == .swipe)
        #expect(swipe.slot == primary.slot)
    }

    @Test("A tap can't ask for the swipe role")
    func tapNeverSwipes() {
        let action = TrayAction("Send", role: .swipe) {}

        #expect(action.role == .primary)
    }

    @Test("Each failure is new, so the same copy shakes again")
    func failuresAreDistinct() {
        let first = TrayAction.Failure(title: "Try Again", announcement: "Couldn't send invite. Try again.")
        let second = TrayAction.Failure(title: "Try Again", announcement: "Couldn't send invite. Try again.")

        #expect(first != second)
    }
}
