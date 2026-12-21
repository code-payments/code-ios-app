//
//  ReceiptSettleGateTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import Foundation
@testable import Flipcash

@MainActor
@Suite("ReceiptSettleGate")
struct ReceiptSettleGateTests {

    @Test("Holding sets the settling id")
    func holdSetsID() {
        let gate = ReceiptSettleGate(delay: .seconds(60))
        gate.hold("a")
        #expect(gate.settlingID == "a")
    }

    @Test("A newer hold replaces the current one")
    func newerHoldReplaces() {
        let gate = ReceiptSettleGate(delay: .seconds(60))
        gate.hold("a")
        gate.hold("b")
        #expect(gate.settlingID == "b")
    }

    @Test("Cancel clears the held id immediately")
    func cancelClears() {
        let gate = ReceiptSettleGate(delay: .seconds(60))
        gate.hold("a")
        gate.cancel()
        #expect(gate.settlingID == nil)
    }

    @Test("The default settle floor is the spec's 0.70s")
    func defaultDelayIsSettleFloor() {
        #expect(ReceiptSettleGate.defaultDelay == .milliseconds(700))
    }

    @Test("whenReleased runs at once for an id that is not held")
    func whenReleasedNotHeld() {
        let gate = ReceiptSettleGate(delay: .seconds(60))
        gate.hold("a")
        var ran = 0
        gate.whenReleased("b") { ran += 1 }
        #expect(ran == 1)
    }

    @Test("whenReleased waits while the id is held, and runs once a newer send replaces it")
    func whenReleasedOnReplacement() {
        let gate = ReceiptSettleGate(delay: .seconds(60))
        gate.hold("a")
        var ran = 0
        gate.whenReleased("a") { ran += 1 }
        #expect(ran == 0)

        gate.hold("b")
        #expect(ran == 1)
    }

    @Test("whenReleased runs when the settle delay ends")
    func whenReleasedOnExpiry() async throws {
        let gate = ReceiptSettleGate(delay: .milliseconds(20))
        gate.hold("a")
        var ran = 0
        gate.whenReleased("a") { ran += 1 }
        #expect(ran == 0)

        try await waitUntil { ran == 1 }
        #expect(gate.settlingID == nil)
    }

    @Test("Cancel drops a waiter without running it")
    func cancelDropsWaiters() async {
        let gate = ReceiptSettleGate(delay: .seconds(60))
        gate.hold("a")
        var ran = 0
        gate.whenReleased("a") { ran += 1 }

        gate.cancel()
        for _ in 0..<10 { await Task.yield() }

        #expect(ran == 0)
    }
}
