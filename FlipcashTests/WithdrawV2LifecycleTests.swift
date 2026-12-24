//
//  WithdrawV2LifecycleTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// What an approved withdrawal does once its screens are gone: it alone may finish, it blocks a
/// repeat until the server settles it, and signing out ends everything it could still do here.
@MainActor
@Suite("Withdraw v2 lifecycle")
struct WithdrawV2LifecycleTests {

    // MARK: Before any id

    @Test("A swipe blocks a repeat before it has an id, and nothing starts a second run")
    func preID_blocksRepeat_andSendsOnce() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], callTimeout: .seconds(5))
        let plan = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)
        rig.transport.holdRefresh = true
        let running = Task { await rig.submit(plan) }
        try await WithdrawRig.until { rig.transport.heldRefresh != nil }

        #expect(rig.store.attempt == nil)
        #expect(rig.coordinator.blocksRepeat)
        #expect(rig.coordinator.processing == .init(startedAt: rig.wall.date, amountQuarks: 10_000_000))

        // Leaving, Money's own read and a status check find nothing to read and release nothing.
        rig.coordinator.startVisit()
        await rig.coordinator.reconcile()
        await rig.coordinator.checkStatus()
        let repeated = Task { await rig.submit(plan) }
        for _ in 0..<20 { await Task.yield() }
        #expect(rig.coordinator.blocksRepeat)
        #expect(rig.transport.events == ["refresh"])

        rig.transport.heldRefresh?.resume()
        await running.value
        await repeated.value

        #expect(rig.transport.moneyCalls == ["send"])
        #expect(rig.coordinator.state == .superseded, "The visit that swiped has closed, so no receipt is due")
        #expect(!rig.coordinator.blocksRepeat)
        #expect(rig.transport.tracked.map(\.successful) == [true])
    }

    // MARK: Late replies

    enum Reply: CaseIterable {
        case statusFirst, runFirst
    }

    @Test("A status check and the run it races settle one withdrawal once, whichever answers first", arguments: Reply.allCases)
    func lateReply_settlesOnce(first: Reply) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], callTimeout: .seconds(5))
        var receipts = 0
        rig.coordinator.onStateChange = { if case .succeeded = $0 { receipts += 1 } }
        rig.transport.holdNextWait = true
        let running = Task { await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)) }
        try await WithdrawRig.until { rig.transport.heldWait != nil }
        rig.wall.date += 30
        rig.coordinator.refreshClock()
        #expect(rig.coordinator.state == .stillProcessing)
        let swapID = try #require(rig.store.attempt?.send?.ids.swap)
        rig.transport.serverStates[swapID] = .finalized

        switch first {
        case .statusFirst:
            await rig.coordinator.checkStatus()
            #expect(rig.succeeded)
            #expect(!rig.coordinator.blocksRepeat)
            rig.transport.heldWait?.resume()
            try await running.value
        case .runFirst:
            rig.transport.holdNextState = true
            let status = Task { await rig.coordinator.checkStatus() }
            try await WithdrawRig.until { rig.transport.heldState != nil }
            rig.transport.heldWait?.resume()
            try await running.value
            #expect(rig.succeeded)
            rig.transport.heldState?.resume()
            await status.value
        }

        #expect(rig.succeeded)
        #expect(receipts == 1)
        #expect(rig.transport.moneyCalls == ["send"])
        #expect(rig.transport.tracked.map(\.successful) == [true])
        #expect(!rig.coordinator.blocksRepeat)
    }

    // MARK: Signing out

    enum Moment: CaseIterable {
        case refresh, send, sendWait, saleWait, statusRead
    }

    @Test("Signing out sends, draws and reports nothing more, whichever answer was awaited", arguments: Moment.allCases, [false, true])
    func stop_whileAwaiting_endsQuietly(at moment: Moment, answersFailed: Bool) async throws {
        let funds = moment == .saleWait ? WithdrawFunds.mixed : WithdrawFunds.dollarsOnly
        let settled = moment == .saleWait ? WithdrawFunds.mixedDelivered : funds
        let rig = WithdrawRig(funds: [funds, settled], callTimeout: .seconds(5))
        let plan = try WithdrawFunds.plan(funds)
        let transport = rig.transport

        switch moment {
        case .refresh: transport.holdRefresh = true
        case .send: transport.holdSend = true
        case .sendWait, .saleWait: transport.holdNextWait = true
        case .statusRead:
            transport.waitAnswer = .unknown
            await rig.submit(plan)
            #expect(rig.coordinator.state == .stillProcessing)
            let swapID = try #require(rig.store.attempt?.send?.ids.swap)
            transport.serverStates[swapID] = answersFailed ? .failed : .finalized
            transport.holdNextState = true
        }
        let awaiting = Task {
            if moment == .statusRead { await rig.coordinator.checkStatus() } else { await rig.submit(plan) }
        }
        try await WithdrawRig.until {
            switch moment {
            case .refresh: transport.heldRefresh != nil
            case .send: transport.heldSend != nil
            case .sendWait, .saleWait: transport.heldWait != nil
            case .statusRead: transport.heldState != nil
            }
        }
        var drawn = 0
        rig.coordinator.onStateChange = { _ in drawn += 1 }
        let moneyCalls = transport.moneyCalls
        let state = rig.coordinator.state
        let kept = rig.store.attempt
        #expect((kept == nil) == (moment == .refresh))

        rig.coordinator.stop()
        if answersFailed { transport.failWaits = .all }
        switch moment {
        case .refresh: transport.heldRefresh?.resume()
        case .send: transport.heldSend?.resume()
        case .sendWait, .saleWait: transport.heldWait?.resume()
        case .statusRead: transport.heldState?.resume()
        }
        await awaiting.value
        // What a screen still closing could ask for.
        await rig.submit(plan)
        await rig.coordinator.checkStatus()
        await rig.coordinator.resume()
        await rig.coordinator.reconcile()

        #expect(transport.moneyCalls == moneyCalls)
        #expect(drawn == 0)
        #expect(rig.coordinator.state == state)
        #expect(!rig.coordinator.blocksRepeat)
        #expect(transport.tracked.isEmpty)
        #expect(transport.reports.isEmpty)
        // The account's next session still finds every id a call went out under.
        #expect(rig.store.attempt?.id == kept?.id)
        #expect(rig.store.attempt?.send?.ids == kept?.send?.ids)
        #expect(rig.store.attempt?.sells.map(\.ids) == kept?.sells.map(\.ids))
    }

    @Test("Another account neither sees nor waits for a withdrawal the first one left unsettled")
    func otherAccount_isNotBlocked() async throws {
        let first = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        first.transport.waitAnswer = .unknown
        await first.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))
        #expect(first.coordinator.blocksRepeat)
        first.coordinator.stop()

        let other = WithdrawSubmissionStore(userID: UserID(), defaults: first.defaults)
        let coordinator = WithdrawSubmissionCoordinator(transport: FakeWithdrawTransport(funds: [WithdrawFunds.dollarsOnly]), store: other)
        #expect(other.attempt == nil)
        #expect(!coordinator.blocksRepeat)

        // Signing back in to the first account blocks again, from what it kept.
        #expect(WithdrawRig(funds: [WithdrawFunds.dollarsOnly], sharing: first).coordinator.blocksRepeat)
    }

    // MARK: Relaunch

    private func keep(_ send: WithdrawSubmissionStore.KeptSend, in rig: WithdrawRig) throws -> SwapId {
        var kept = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, startedAt: rig.wall.date)
        kept.send = send
        #expect(rig.store.begin(kept, replacing: nil))
        return try #require(send.ids.swap)
    }

    @Test("A send the server has no record of stays blocked however old it gets, until the server settles it")
    func relaunch_unrecordedSend_staysBlockedUntilSettled() async throws {
        let before = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let swapID = try keep(.init(ids: .generate(), mayLand: true), in: before)
        before.wall.date += 30 * 24 * 60 * 60

        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], sharing: before)
        #expect(rig.coordinator.blocksRepeat)
        await rig.coordinator.reconcile()

        #expect(rig.transport.stateReads == [swapID])
        #expect(rig.coordinator.blocksRepeat)
        #expect(rig.store.attempt?.send?.ids.swap == swapID)
        #expect(rig.transport.tracked.isEmpty)

        rig.transport.serverStates[swapID] = .finalized
        await rig.coordinator.reconcile()
        await rig.coordinator.reconcile()

        #expect(!rig.coordinator.blocksRepeat)
        #expect(rig.store.attempt == nil)
        #expect(rig.transport.tracked.map(\.successful) == [true])
        #expect(rig.coordinator.state == .idle, "Nothing on screen describes it")
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    @Test("A created send left by an earlier launch is read, never funded, by Money or a status check")
    func relaunch_createdSend_isNotFunded() async throws {
        let before = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let swapID = try keep(.init(ids: .generate(), mayLand: true), in: before)
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], sharing: before)
        rig.transport.serverStates[swapID] = .created

        await rig.coordinator.reconcile()
        await rig.coordinator.checkStatus()
        await rig.coordinator.resume()

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.blocksRepeat)
        #expect(rig.store.attempt?.send?.ids.swap == swapID)
    }

    @Test("A send whose call never went out releases Money without a send, and fails once")
    func relaunch_neverCalledSend_isReleased() async throws {
        let before = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        _ = try keep(.init(ids: .generate(), mayLand: false), in: before)
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], sharing: before)
        #expect(rig.coordinator.blocksRepeat)

        await rig.coordinator.reconcile()
        await rig.coordinator.reconcile()

        #expect(!rig.coordinator.blocksRepeat)
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.transport.tracked.map(\.successful) == [false])
    }

    // MARK: A deliberate repeat

    @Test("Two identical withdrawals are two sends with their own ids and receipts, the second only after the first settled")
    func identicalRepeat_afterSettlement_isItsOwnWithdrawal() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], callTimeout: .seconds(5))
        let plan = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)
        var receipts: [WithdrawReceipt] = []
        rig.coordinator.onStateChange = { if case .succeeded(let receipt) = $0 { receipts.append(receipt) } }

        // A, held on a read the server hasn't settled.
        rig.transport.waitAnswer = .unknown
        await rig.submit(plan)
        let first = try #require(rig.store.attempt)
        await rig.coordinator.reconcile()
        #expect(rig.coordinator.blocksRepeat)
        #expect(rig.transport.sends.count == 1)
        #expect(rig.store.attempt?.send?.ids == first.send?.ids)
        #expect(receipts.isEmpty)

        rig.transport.waitAnswer = nil
        rig.transport.serverStates[try #require(first.send?.ids.swap)] = .finalized
        await rig.coordinator.checkStatus()
        #expect(receipts.count == 1)
        #expect(!rig.coordinator.blocksRepeat)

        // A new visit shows nothing of A and sends nothing by itself.
        rig.coordinator.startVisit()
        await rig.coordinator.checkStatus()
        #expect(rig.coordinator.state == .idle)
        #expect(rig.transport.sends.count == 1)

        // B, the same terms on a new swipe.
        rig.transport.holdNextWait = true
        let running = Task { await rig.submit(plan) }
        try await WithdrawRig.until { rig.transport.heldWait != nil }
        let second = try #require(rig.store.attempt)
        #expect(second.id != first.id)
        #expect(second.send?.ids.swap != first.send?.ids.swap)
        #expect(second.send?.ids.fundingIntent != first.send?.ids.fundingIntent)

        // A settled long ago. Only B's own settlement ends B.
        await rig.coordinator.checkStatus()
        #expect(rig.transport.stateReads.last == second.send?.ids.swap)
        #expect(receipts.count == 1)
        #expect(rig.coordinator.blocksRepeat)
        rig.transport.heldWait?.resume()
        await running.value

        #expect(receipts.count == 2)
        #expect(rig.transport.moneyCalls == ["send", "send"])
        #expect(rig.transport.sends.map(\.swapID) == [first.send?.ids.swap, second.send?.ids.swap])
        #expect(rig.transport.sends.map(\.fundingIntentID) == [first.send?.ids.fundingIntent, second.send?.ids.fundingIntent])
        #expect(rig.transport.tracked.map(\.successful) == [true, true])
        #expect(!rig.coordinator.blocksRepeat)
    }
}
