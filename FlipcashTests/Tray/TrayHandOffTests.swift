//
//  TrayHandOffTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
@testable import FlipcashUI

@MainActor
@Suite("TrayHandOff")
struct TrayHandOffTests {

    @Test("A tray its send holds stays up when the queue moves on")
    func heldTrayStaysWhenQueueMovesOn() async {
        let flow = TrayFlow(root: "bob")
        let handOff = TrayHandOff(flow: flow)
        let cycle = TraySheetCycle()

        handOff.isHeldBySend = true
        flow.replace(with: "carol")
        handOff.advance(flow, cycle: cycle, reduceMotion: false)
        await Self.yield()

        #expect(handOff.frame(of: flow).current == "bob")
        #expect(!handOff.isCycling)
    }

    @Test("The X on a held tray lets it go to the queued tray, and closes nothing past it")
    func closingHeldTrayHandsOff() async throws {
        let flow = TrayFlow(root: "bob", then: ["dave"])
        let handOff = TrayHandOff(flow: flow)
        let cycle = TraySheetCycle()
        var dismissals = 0

        handOff.isHeldBySend = true
        flow.replace(with: "carol")
        handOff.close(flow, cycle: cycle, reduceMotion: false) { dismissals += 1 }
        try await Self.waitUntil { !handOff.isCycling }

        #expect(handOff.frame(of: flow).current == "carol")
        #expect(flow.path == ["carol"])
        #expect(flow.upcoming == ["dave"])
        #expect(dismissals == 0)
    }

    @Test("The X on the presented tray closes it to the next queued tray")
    func closingPresentedTrayFinishesIt() async throws {
        let flow = TrayFlow(root: "bob", then: ["carol"])
        let handOff = TrayHandOff(flow: flow)
        let cycle = TraySheetCycle()
        var dismissals = 0

        handOff.close(flow, cycle: cycle, reduceMotion: false) { dismissals += 1 }
        handOff.advance(flow, cycle: cycle, reduceMotion: false)
        try await Self.waitUntil { !handOff.isCycling }

        #expect(handOff.frame(of: flow).current == "carol")
        #expect(dismissals == 0)
    }

    @Test("One X on a tray its failed send holds closes it to the next queued tray")
    func closingFailedPresentedTrayHandsOffInOneTap() async throws {
        let flow = TrayFlow(root: "bob", then: ["carol", "dave"])
        let handOff = TrayHandOff(flow: flow)
        let cycle = TraySheetCycle()
        var dismissals = 0

        handOff.isHeldBySend = true
        handOff.close(flow, cycle: cycle, reduceMotion: false) { dismissals += 1 }
        // TrayStack advances when the flow's generation changes.
        handOff.advance(flow, cycle: cycle, reduceMotion: false)
        try await Self.waitUntil { !handOff.isCycling }

        #expect(handOff.frame(of: flow).current == "carol")
        #expect(flow.upcoming == ["dave"])
        #expect(dismissals == 0)
    }

    // In the app, the back step also drops the failed step's swipe and with it the hold; this pins
    // only that the X itself releases a hold just when it moves the sheet to another tray.
    @Test("The X going back a step doesn't release a hold by itself")
    func backStepDoesNotReleaseHold() async {
        let flow = TrayFlow(root: "bob", then: ["carol"])
        let handOff = TrayHandOff(flow: flow)
        let cycle = TraySheetCycle()

        flow.push("bob-confirm")
        handOff.isHeldBySend = true
        handOff.close(flow, cycle: cycle, reduceMotion: false) {}
        flow.replace(with: "dave")
        handOff.advance(flow, cycle: cycle, reduceMotion: false)
        await Self.yield()

        #expect(handOff.frame(of: flow).current == "bob")
        #expect(!handOff.isCycling)
    }

    @Test("Outside a sheet, the X closes the tray in place")
    func closingWithoutSheetUsesFlow() {
        let flow = TrayFlow(root: "bob")
        let handOff = TrayHandOff(flow: flow)
        var dismissals = 0

        handOff.close(flow, cycle: nil, reduceMotion: false) { dismissals += 1 }

        #expect(dismissals == 1)
    }

    @Test("The X does nothing while a hand-off runs")
    func closingDuringCycleIsIgnored() async throws {
        let flow = TrayFlow(root: "bob", then: ["carol", "dave"])
        let handOff = TrayHandOff(flow: flow)
        let cycle = TraySheetCycle()

        flow.finish {}
        handOff.advance(flow, cycle: cycle, reduceMotion: false)
        #expect(handOff.isCycling)
        handOff.close(flow, cycle: cycle, reduceMotion: false) {}
        try await Self.waitUntil { !handOff.isCycling }

        #expect(flow.path == ["carol"])
        #expect(flow.upcoming == ["dave"])
    }

    private static func yield() async {
        for _ in 0..<10 { await Task.yield() }
    }

    private static func waitUntil(_ condition: () -> Bool) async throws {
        for _ in 0..<200 where !condition() {
            await Task.yield()
        }
        try #require(condition(), "Timed out waiting")
    }
}
