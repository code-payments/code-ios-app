//
//  WithdrawV2RecoveryTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
import GRPCCore
@testable import Flipcash

@MainActor
@Suite("Withdraw v2 recovery")
struct WithdrawV2RecoveryTests {

    // MARK: Refused and lagging reads

    @Test("A send whose outcome stays unread keeps its ids across retries and reports one success")
    func unknownWait_retried_keepsOneSend() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.waitAnswer = .unknown
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)

        await rig.submit(reviewed)
        #expect(rig.coordinator.state == .stillProcessing)
        let ids = try #require(rig.store.attempt?.send?.ids)

        await rig.submit(reviewed)
        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.transport.sends.count == 1)
        #expect(rig.store.attempt?.send?.ids.swap == ids.swap)
        #expect(rig.transport.tracked.isEmpty)

        rig.transport.waitAnswer = nil
        rig.transport.serverStates[ids.swap!] = .finalized
        await rig.submit(reviewed)

        #expect(rig.succeeded)
        #expect(rig.transport.sends.count == 1)
        #expect(rig.transport.tracked.map(\.successful) == [true])
    }

    // MARK: Two coordinators

    @Test("Two coordinators over one account send once")
    func twoCoordinators_sameAccount_sendOnce() async throws {
        let first = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], callTimeout: .seconds(5))
        let second = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], sharing: first, callTimeout: .seconds(5))
        first.transport.holdRefresh = true
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)

        let running = Task { await first.submit(reviewed) }
        try await WithdrawRig.until { first.transport.heldRefresh != nil }
        let contending = Task { await second.submit(reviewed) }
        for _ in 0..<20 { await Task.yield() }
        #expect(second.transport.events.isEmpty)
        first.transport.heldRefresh?.resume()
        await running.value
        await contending.value

        #expect(first.succeeded)
        #expect(second.coordinator.state == .failed(.balanceChanged))
        #expect(second.transport.events.isEmpty)
        #expect(first.transport.sends.count == 1)
        #expect(first.transport.tracked.map(\.successful) == [true])
        #expect(second.transport.tracked.map(\.successful) == [false])
    }

    @Test("A status read that answers after a newer swipe began neither clears nor ends it")
    func lateStatusRead_newerSwipe_isIgnored() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], callTimeout: .seconds(5))
        rig.transport.sendError = URLError(.timedOut)
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))
        #expect(rig.coordinator.state == .stillProcessing)
        let old = try #require(rig.store.attempt)
        let oldSwap = try #require(old.send?.ids.swap)

        rig.transport.sendError = nil
        rig.transport.serverStates[oldSwap] = .finalized
        rig.transport.holdNextState = true
        let status = Task { await rig.coordinator.checkStatus() }
        try await WithdrawRig.until { rig.transport.heldState != nil }

        rig.transport.serverStates[oldSwap] = .failed
        rig.transport.holdSend = true
        let newer = Task { await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly, 5_000_000)) }
        try await WithdrawRig.until { rig.transport.heldSend != nil }
        rig.transport.heldState?.resume()
        await status.value

        #expect(rig.submitting)
        let kept = try #require(rig.store.attempt)
        #expect(kept.id != old.id)
        #expect(kept.amountMicros == 5_000_000)
        #expect(!rig.transport.tracked.contains { $0.successful })

        rig.transport.heldSend?.resume()
        try await newer.value

        #expect(rig.succeeded)
        #expect(rig.transport.tracked.filter(\.successful).map(\.amountMicros) == [5_000_000])
        #expect(rig.transport.sends.count == 2)
    }

    @Test("Writes for a replaced attempt change nothing")
    func store_replacedAttempt_refusesItsWrites() throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let old = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, startedAt: rig.wall.date)
        let new = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, 5_000_000, startedAt: rig.wall.date)
        let store = rig.store
        // A second instance reads the same account, as a second coordinator does.
        let other = WithdrawSubmissionStore(userID: rig.userID, defaults: rig.defaults)

        #expect(store.begin(old, replacing: nil))
        #expect(!other.begin(new, replacing: nil))
        #expect(other.begin(new, replacing: old.id))

        #expect(!store.save(old))
        #expect(store.remove(id: old.id) == nil)
        #expect(!store.markReported(id: old.id))
        #expect(store.attempt?.id == new.id)
        #expect(store.attempt?.reported == false)

        #expect(store.markReported(id: new.id))
        #expect(!other.markReported(id: new.id))
        #expect(other.remove(id: new.id)?.id == new.id)
        #expect(store.attempt == nil)
    }

    // MARK: Created swaps

    enum Mismatch: CaseIterable {
        case amount, fee, owner, fundingID, mint
    }

    /// A kept $10.00 send and the swap the server lists for it.
    private func keptSend(in rig: WithdrawRig, mismatch: Mismatch? = nil) throws -> (swapID: SwapId, fundingIntentID: PublicKey) {
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        let swapID = try #require(ids.swap)
        let fundingIntentID = try #require(ids.fundingIntent)
        var kept = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, startedAt: rig.wall.date)
        kept.send = .init(ids: ids, mayLandUntil: rig.wall.date + 60)
        #expect(rig.store.begin(kept, replacing: nil))
        rig.transport.pending = [PendingWithdrawSwap(
            swapID: swapID,
            state: .created,
            fundingIntentID: mismatch == .fundingID ? .generate()! : fundingIntentID,
            fromMint: .usdf,
            toMint: mismatch == .mint ? .usdf : .usdc,
            destinationOwner: mismatch == .owner ? .generate()! : WithdrawFunds.destination,
            amountQuarks: mismatch == .amount ? 9_750_001 : 9_750_000,
            feeQuarks: mismatch == .fee ? 250_001 : 250_000
        )]
        rig.transport.serverStates[swapID] = .created
        return (swapID, fundingIntentID)
    }

    @Test("A created send that matches its authorization is funded once under its kept ids")
    func createdSend_matching_isFundedOnce() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = try keptSend(in: rig)

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.funded.map(\.swapID) == [ids.swapID])
        #expect(rig.transport.funded.map(\.fundingIntentID) == [ids.fundingIntentID])
        #expect(rig.transport.moneyCalls == ["fund"])
        #expect(rig.succeeded)
        #expect(rig.transport.tracked.map(\.successful) == [true])
    }

    @Test("A created send that differs from its authorization is never funded", arguments: Mismatch.allCases)
    func createdSend_mismatched_isNeverFunded(mismatch: Mismatch) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = try keptSend(in: rig, mismatch: mismatch)
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)

        await rig.submit(reviewed)
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .stillProcessing)

        rig.wall.date += 121
        await rig.submit(reviewed)

        #expect(rig.transport.funded.isEmpty)
        #expect(rig.transport.sends.count == 1)
        #expect(rig.transport.sends.first?.swapID != ids.swapID)
        #expect(rig.succeeded)
    }

    @Test("A created send another device moved on is followed, never funded or sent again", arguments: [
        SwapState.funding, .funded, .submitting, .finalized,
    ])
    func createdSend_movedOnBeforeFunding_isFollowed(next: SwapState) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = try keptSend(in: rig)
        rig.transport.stateSequence[ids.swapID] = [.created, next]

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.succeeded)
        #expect(rig.transport.tracked.map(\.successful) == [true])
    }

    @Test("A created send that fails before funding shows 4.3c and starts nothing")
    func createdSend_failedBeforeFunding_couldNotComplete() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = try keptSend(in: rig)
        rig.transport.stateSequence[ids.swapID] = [.created, .failed]

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .failed(.couldNotComplete))
    }

    @Test("A created send the fresh balances or fee no longer cover is not funded", arguments: [
        WithdrawFunds.usd(dollars: 5_000_000),
        WithdrawFunds.usd(dollars: 20_000_000, feeMicros: 500_000),
    ])
    func createdSend_fundsMoved_isNotFunded(refreshed: WithdrawEntryFunds) async throws {
        let rig = WithdrawRig(funds: [refreshed])
        _ = try keptSend(in: rig)

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(!rig.succeeded)
    }

    @Test("A send only the pending list knows is funded, not sent again")
    func unreadSend_listedAsPending_isFunded() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = try keptSend(in: rig)
        rig.transport.stateSequence[ids.swapID] = [nil, .created]

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.moneyCalls == ["fund"])
        #expect(rig.succeeded)
    }

    @Test("A send no read by id finds holds at 4.2, unfunded and not sent again")
    func unreadSend_neverReadByID_holds() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = try keptSend(in: rig)
        rig.transport.serverStates[ids.swapID] = nil

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .stillProcessing)
    }

    // MARK: Reviewed terms

    @Test("A CAD receipt shows the USDC the send delivers, not the rounded display amounts converted back")
    func cadReceipt_isExactUSDC() async throws {
        let funds = WithdrawFunds.cad(fx: 1.35, dollars: 27_000_000, feeMicros: 340_000)
        #expect(funds.netUsdcMicros(amountMicros: 10_080_000) == 7_216_667)
        let rig = WithdrawRig(funds: [funds])
        let terms = try #require(funds.reviewedTerms(plan: try WithdrawFunds.plan(funds, 10_080_000)))

        await rig.submit(terms: terms)

        guard case .succeeded(let receipt) = rig.coordinator.state else {
            Issue.record("Expected success, got \(rig.coordinator.state)")
            return
        }
        #expect(receipt.usdcMicros == 7_216_667)
        #expect(rig.transport.sentFees == [250_000])
    }

    @Test("A CAD rate that moved under an unchanged displayed fee is not signed")
    func cadRateMoved_sameDisplayedFee_balanceChanged() async throws {
        let reviewed = WithdrawFunds.cad(fx: 1.341, dollars: 26_820_000, feeMicros: 340_000)
        let refreshed = WithdrawFunds.cad(fx: 1.359, dollars: 27_180_000, feeMicros: 340_000)
        let rig = WithdrawRig(funds: [refreshed])
        let terms = try #require(reviewed.reviewedTerms(plan: try WithdrawFunds.plan(reviewed, 10_080_000)))

        await rig.submit(terms: terms)

        #expect(rig.coordinator.state == .failed(.balanceChanged))
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    @Test("A source that cannot be priced stops the withdrawal before the first sale", arguments: [
        (WithdrawTransportError.rateUnavailable, WithdrawFailureRoute.rateUnavailable),
        (.quoteChanged, .balanceChanged),
    ])
    func unpricedSource_sellsNothing(error: WithdrawTransportError, route: WithdrawFailureRoute) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.twoSells])
        rig.transport.prepareError = error

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.twoSells))

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .failed(route))
    }

    // MARK: An older withdrawal

    @Test("An older send that finalized never finishes a new, different swipe", arguments: [SwapState.finalized, .funding])
    func olderSend_finalized_failsNewSwipe(state: SwapState) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        var kept = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, 5_000_000, startedAt: rig.wall.date)
        kept.send = .init(ids: ids, mayLandUntil: rig.wall.date + 60)
        #expect(rig.store.begin(kept, replacing: nil))
        rig.transport.serverStates[ids.swap!] = state
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)

        await rig.submit(reviewed)

        #expect(rig.coordinator.state == .failed(.balanceChanged))
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.transport.tracked.map(\.amountMicros) == [5_000_000, 10_000_000])
        #expect(rig.transport.tracked.map(\.successful) == [true, false])

        await rig.submit(reviewed)

        #expect(rig.succeeded)
        #expect(rig.transport.sends.map(\.amountMicros) == [10_000_000])
    }

    @Test("Check Status that finds the older send finalized does not show the new swipe's receipt")
    func checkStatus_olderSendFinalized_failsNewSwipe() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        var kept = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, 5_000_000, startedAt: rig.wall.date)
        kept.send = .init(ids: ids, mayLandUntil: rig.wall.date + 60)
        #expect(rig.store.begin(kept, replacing: nil))
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))
        #expect(rig.coordinator.state == .stillProcessing)

        rig.transport.serverStates[ids.swap!] = .finalized
        rig.transport.events = []
        await rig.coordinator.checkStatus()
        await rig.coordinator.checkStatus()

        #expect(rig.coordinator.state == .failed(.balanceChanged))
        #expect(rig.transport.events.allSatisfy { $0 == "state" })
        #expect(rig.transport.tracked.map(\.amountMicros) == [5_000_000, 10_000_000])
        #expect(rig.transport.tracked.map(\.successful) == [true, false])
    }

    // MARK: Client errors

    private nonisolated static let unreadErrors: [ErrorSwap] = [
        .grpcStatus(RPCError(code: .unavailable, message: "")),
        .grpcStatus(RPCError(code: .deadlineExceeded, message: "")),
        .fundingIntent(.grpcStatus(RPCError(code: .unavailable, message: ""))),
        .unknown,
    ]

    @Test("A send whose call failed in transit opens 4.2, not 4.3c", arguments: unreadErrors)
    func sendTransportError_stillProcessing(error: ErrorSwap) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.sendError = error

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.store.attempt?.send?.mayLandUntil == rig.wall.date + 120)

        rig.transport.events = []
        await rig.coordinator.checkStatus()
        #expect(rig.transport.events == ["state"])
        #expect(rig.coordinator.state == .stillProcessing)
    }

    @Test("An unknown send outranks a completed sale", arguments: unreadErrors)
    func sendTransportError_afterSale_stillProcessing(error: ErrorSwap) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        rig.transport.sendError = error

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.transport.sells.count == 1)
        #expect(rig.coordinator.state == .stillProcessing)
    }

    @Test("A sell fee refused before anything converted shows 2.10")
    func sellFeeRefused_first_feeExceedsAmount() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        rig.transport.sellErrors[WithdrawFunds.jeffy] = ErrorSwap.denied([], kinds: [.insufficientSellFee], messages: [])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.coordinator.state == .failed(.feeExceedsAmount(onlyDone: false)))
        #expect(rig.transport.sends.isEmpty)
    }

    @Test("A completed sale outranks a typed refusal")
    func sellFeeRefused_afterSale_partiallyConverted() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.twoSells])
        rig.transport.sellErrors[WithdrawFunds.jeffy] = ErrorSwap.denied([], kinds: [.insufficientSellFee], messages: [])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.twoSells))

        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.transport.sends.isEmpty)
    }

    // MARK: The 30-second clock

    @Test("A wake a moment before 30 seconds waits again and still opens 4.2")
    func earlyWake_rearms() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], callTimeout: .seconds(5)) { wall in
            wall.wakes += 1
            switch wall.wakes {
            case 1: wall.date = wall.start + 29.999
            case 2: wall.date = wall.start + 30
            default: try await Task.sleep(for: .seconds(3600))
            }
        }
        rig.transport.holdSend = true

        let run = Task { await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)) }
        try await WithdrawRig.until { rig.transport.heldSend != nil && rig.coordinator.state == .stillProcessing }

        #expect(rig.wall.wakes == 2)
        rig.transport.heldSend?.resume()
        try await run.value
        #expect(rig.succeeded)
    }
}
