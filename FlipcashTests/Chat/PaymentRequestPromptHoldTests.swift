//
//  PaymentRequestPromptHoldTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import Foundation
import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("PaymentRequestPromptHold")
struct PaymentRequestPromptHoldTests {

    private let id = PaymentRequestID(data: Data([1, 2, 3]))

    private func make(gate: ReceiptSettleGate = ReceiptSettleGate(delay: .seconds(60))) -> (PaymentRequestPromptHold, Counter) {
        let counter = Counter()
        return (PaymentRequestPromptHold(receiptSettle: gate) { counter.count += 1 }, counter)
    }

    @MainActor final class Counter { var count = 0 }

    @Test("acceptance alone does not release the ask")
    func acceptanceAloneHolds() {
        let (hold, counter) = make()
        hold.begin(id, receiptID: "row")
        hold.accepted(id)
        #expect(counter.count == 0)
    }

    @Test("landing alone does not release the ask")
    func landingAloneHolds() {
        let (hold, counter) = make()
        hold.begin(id, receiptID: "row")
        hold.landed(id)
        #expect(counter.count == 0)
    }

    @Test("accepted then landed releases once")
    func acceptedThenLanded() {
        let (hold, counter) = make()
        hold.begin(id, receiptID: "row")
        hold.accepted(id)
        hold.landed(id)
        #expect(counter.count == 1)
    }

    @Test("landed then accepted releases once")
    func landedThenAccepted() {
        let (hold, counter) = make()
        hold.begin(id, receiptID: "row")
        hold.landed(id)
        hold.accepted(id)
        #expect(counter.count == 1)
    }

    @Test("a duplicate landing does not release twice")
    func duplicateLanding() {
        let (hold, counter) = make()
        hold.begin(id, receiptID: "row")
        hold.accepted(id)
        hold.landed(id)
        hold.landed(id)
        #expect(counter.count == 1)
    }

    @Test("a request with no entry releases on acceptance")
    func noEntryReleasesOnAcceptance() {
        let (hold, counter) = make()
        hold.accepted(id)
        #expect(counter.count == 1)
    }

    @Test("a landing for a request with no entry is ignored")
    func landingWithoutEntryIgnored() {
        let (hold, counter) = make()
        hold.landed(id)
        #expect(counter.count == 0)
    }

    @Test("an abandoned request never releases, whichever signal arrives after")
    func abandonNeverReleases() {
        let (hold, counter) = make()
        hold.begin(id, receiptID: "row")
        hold.accepted(id)
        hold.abandon(id)
        hold.landed(id)
        #expect(counter.count == 0)
    }

    @Test("an abandoned request leaves no entry, so a late acceptance releases like an unheld send")
    func abandonThenAcceptedReleasesOnce() {
        let (hold, counter) = make()
        hold.begin(id, receiptID: "row")
        hold.abandon(id)
        hold.accepted(id)
        #expect(counter.count == 1)
    }

    @Test("cancelAll drops holds without releasing")
    func cancelAllDrops() {
        let (hold, counter) = make()
        hold.begin(id, receiptID: "row")
        hold.accepted(id)
        hold.cancelAll()
        hold.landed(id)
        #expect(counter.count == 0)
    }

    @Test("a still-held receipt delays the release until it frees")
    func receiptHeldDelaysRelease() {
        let gate = ReceiptSettleGate(delay: .seconds(60))
        let (hold, counter) = make(gate: gate)
        gate.hold("row")
        hold.begin(id, receiptID: "row")
        hold.accepted(id)
        hold.landed(id)
        #expect(counter.count == 0)

        gate.hold("other")
        #expect(counter.count == 1)
    }

    @Test("a receipt gate cancel does not release a pending ask")
    func receiptCancelDoesNotRelease() {
        let gate = ReceiptSettleGate(delay: .seconds(60))
        let (hold, counter) = make(gate: gate)
        gate.hold("row")
        hold.begin(id, receiptID: "row")
        hold.accepted(id)
        hold.landed(id)

        gate.cancel()
        hold.cancelAll()

        #expect(counter.count == 0)
    }
}
