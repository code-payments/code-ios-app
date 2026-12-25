//
//  WithdrawV2ProcessingRowTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// The local row for a withdrawal that has not settled shows the send, the figure the feed entry carries
/// when it arrives, so the row does not change then (option B changes §6, B-1).
@MainActor
@Suite("Withdraw v2 processing row")
struct WithdrawV2ProcessingRowTests {

    @Test("From the swipe on, the row is the send and not the amount entered")
    func swipe_rowIsTheSend() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed], callTimeout: .seconds(5))
        let plan = try WithdrawFunds.plan(WithdrawFunds.mixed)
        try #require(plan.sendQuarks != plan.amountQuarks, "conversion fees make the send less than the amount entered")
        rig.transport.holdRefresh = true
        let running = Task { await rig.submit(plan) }
        try await WithdrawRig.until { rig.transport.heldRefresh != nil }

        #expect(rig.coordinator.processing?.amountQuarks == plan.sendQuarks)

        rig.transport.heldRefresh?.resume()
        await running.value
    }

    @Test("A kept send that was signed lower shows the lower send")
    func kept_rowIsTheSignedSend() throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixedDelivered], callTimeout: .seconds(5))
        var kept = try WithdrawFunds.kept(WithdrawFunds.mixedDelivered, startedAt: rig.wall.date)
        let lower = kept.authorization.amountQuarks - 20_000
        kept.authorization.keepSend(lower)
        try #require(kept.authorization.sendQuarks == lower)
        try #require(rig.store.begin(kept, replacing: nil))

        let relaunched = WithdrawRig(funds: [WithdrawFunds.mixedDelivered], sharing: rig)

        #expect(relaunched.coordinator.processing?.amountQuarks == lower)
    }
}
