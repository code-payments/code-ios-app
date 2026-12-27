//
//  WithdrawV2FailClosedTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// A kept record whose tag and figures disagree is looked up by its ids like any other: it moves no money,
/// blocks while the server hasn't answered, and is gone once it has (B9, B10).
@MainActor
@Suite("Withdraw v2 fail closed")
struct WithdrawV2FailClosedTests {

    enum Damage: CaseIterable {
        case unknownTag, noApprovedConversion, noSoldFigure, untaggedWithFigures, sendUnderFee

        func apply(to attempt: inout WithdrawSubmissionStore.Attempt) throws {
            switch self {
            case .unknownTag: attempt.authorization.terms = "v3"
            case .noApprovedConversion: attempt.approvedConversionQuarks = nil
            case .noSoldFigure: for index in attempt.sells.indices { attempt.sells[index].soldQuarks = nil }
            case .untaggedWithFigures:
                attempt.authorization.terms = nil
                attempt.authorization.enteredQuarks = nil
            case .sendUnderFee:
                // `amountQuarks` is stored, so a corrupt record is made as the defaults would hold it.
                var corrupt = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(attempt)) as? [String: Any])
                var authorization = try #require(corrupt["authorization"] as? [String: Any])
                authorization["amountQuarks"] = attempt.authorization.feeQuarks - 1
                corrupt["authorization"] = authorization
                attempt = try JSONDecoder().decode(WithdrawSubmissionStore.Attempt.self, from: JSONSerialization.data(withJSONObject: corrupt))
            }
        }
    }

    @Test("A record whose figures disagree blocks until its sale is answered, and is then closed without moving money", arguments: Damage.allCases)
    func damagedRecord_isOnlyLookedUp(damage: Damage) async throws {
        let first = WithdrawRig(funds: [WithdrawFunds.mixed])
        first.transport.waitAnswer = .unknown
        await first.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))
        var attempt = try #require(first.store.attempt)
        try damage.apply(to: &attempt)
        try #require(first.store.save(attempt))

        let next = WithdrawRig(funds: [WithdrawFunds.mixedDelivered], sharing: first)
        next.transport.serverStates = first.transport.serverStates
        next.transport.waitAnswer = .unknown
        let plan = try WithdrawFunds.plan(WithdrawFunds.mixedDelivered, WithdrawFunds.mixedDeliveredAmount)
        await next.submit(plan)
        #expect(next.coordinator.state == .stillProcessing)
        #expect(next.store.attempt?.sells.map(\.ids) == attempt.sells.map(\.ids))

        next.transport.waitAnswer = nil
        await next.submit(plan)
        #expect(next.coordinator.state == .failed(.balanceChanged))
        #expect(next.transport.moneyCalls.isEmpty, "events: \(next.transport.events)")
        #expect(next.store.attempt == nil)

        await next.submit(plan)
        #expect(next.succeeded)
        #expect(next.transport.moneyCalls == ["send"])
    }

    @Test("A kept send created on the server is not funded when its record reads as no terms")
    func createdSend_unknownTag_isNotFunded() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        var kept = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, startedAt: rig.wall.date)
        kept.send = .init(ids: ids, mayLand: true)
        kept.authorization.terms = "v3"
        #expect(rig.store.begin(kept, replacing: nil))
        let swapID = try #require(ids.swap)
        rig.transport.serverStates[swapID] = .created
        rig.transport.pending = [PendingWithdrawSwap(
            swapID: swapID,
            state: .created,
            fundingIntentID: ids.fundingIntent,
            fromMint: .usdf,
            toMint: .usdc,
            destinationOwner: WithdrawFunds.destination,
            amountQuarks: 9_750_000,
            feeQuarks: 250_000
        )]

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.moneyCalls.isEmpty, "events: \(rig.transport.events)")
        #expect(rig.coordinator.state == .stillProcessing)
    }
}
