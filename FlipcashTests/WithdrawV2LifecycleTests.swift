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
        #expect(rig.transport.events == ["pending", "refresh"])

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
        case refresh, pending, send, sendWait, saleWait, statusRead
    }

    @Test("Signing out sends, draws and reports nothing more, whichever answer was awaited", arguments: Moment.allCases, [false, true])
    func stop_whileAwaiting_endsQuietly(at moment: Moment, answersFailed: Bool) async throws {
        // A read of mixed funds has a sale to go on to.
        let isMixed = moment == .saleWait || moment == .refresh
        let funds = isMixed ? WithdrawFunds.mixed : WithdrawFunds.dollarsOnly
        let settled = isMixed ? WithdrawFunds.mixedDelivered : funds
        // A budget `until` never waits out, so only signing out can end the read.
        let rig = WithdrawRig(funds: [funds, settled], callTimeout: .seconds(60))
        let plan = try WithdrawFunds.plan(funds)
        let transport = rig.transport

        switch moment {
        case .refresh: transport.holdRefresh = true
        case .pending:
            _ = try keep(.init(ids: .generate(), mayLand: true), in: rig)
            transport.holdPending = true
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
            case .pending: transport.heldPending != nil
            case .send: transport.heldSend != nil
            case .sendWait, .saleWait: transport.heldWait != nil
            case .statusRead: transport.heldState != nil
            }
        }
        var drawn = 0
        rig.coordinator.onStateChange = { _ in drawn += 1 }
        let events = transport.events
        let proofs = transport.proofs.count
        let state = rig.coordinator.state
        let kept = rig.store.attempt
        #expect((kept == nil) == (moment == .refresh))

        rig.coordinator.stop()
        // Only a call that moves money keeps the account held, until it answers.
        if moment == .send {
            for _ in 0..<20 { await Task.yield() }
            #expect(rig.store.isBusy)
        } else {
            try await WithdrawRig.until { !rig.store.isBusy }
        }
        if answersFailed { transport.failWaits = .all }
        switch moment {
        case .refresh: transport.heldRefresh?.resume()
        case .pending: transport.heldPending?.resume()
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

        #expect(transport.events == events, "Nothing is read or sent")
        #expect(transport.proofs.count == proofs)
        #expect(!rig.store.isBusy)
        #expect(drawn == 0)
        #expect(rig.coordinator.state == state)
        #expect(!rig.coordinator.blocksRepeat)
        #expect(transport.tracked.isEmpty)
        #expect(transport.reports.isEmpty)
        // The account's next session still finds every id a call went out under.
        #expect(rig.store.attempt?.id == kept?.id)
        #expect(rig.store.attempt?.send?.ids == kept?.send?.ids)
        #expect(rig.store.attempt?.sells.map(\.ids) == kept?.sells.map(\.ids))
        #expect(rig.store.attempt?.send?.mayLand == kept?.send?.mayLand)
        #expect(rig.store.attempt?.sells.map(\.mayLand) == kept?.sells.map(\.mayLand))
    }

    @Test("The account's next session withdraws while a read of the last one is unanswered, and its late answer changes nothing",
          arguments: [Moment.refresh, .pending])
    func stop_whileReading_releasesAccount(at moment: Moment) async throws {
        // A budget `until` never waits out, so only signing out can release the account.
        let stale = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], callTimeout: .seconds(60))
        let plan = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)
        if moment == .pending {
            let swapID = try keep(.init(ids: .generate(), mayLand: true), in: stale)
            stale.transport.serverStates[swapID] = .failed
            stale.transport.holdPending = true
        } else {
            stale.transport.holdRefresh = true
        }
        let running = Task { await stale.submit(plan) }
        try await WithdrawRig.until { (moment == .pending ? stale.transport.heldPending : stale.transport.heldRefresh) != nil }
        let events = stale.transport.events

        stale.coordinator.stop()
        try await WithdrawRig.until { !stale.store.isBusy }
        let next = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], sharing: stale, callTimeout: .seconds(5))
        next.transport.serverStates = stale.transport.serverStates
        next.transport.waitAnswer = .unknown
        await next.coordinator.reconcile()
        #expect(!next.coordinator.blocksRepeat, "The failed swap an earlier run kept is settled")
        await next.submit(plan)
        let kept = try #require(next.store.attempt)
        #expect(next.transport.moneyCalls == ["send"])
        #expect(kept.send?.mayLand == true)

        (moment == .pending ? stale.transport.heldPending : stale.transport.heldRefresh)?.resume()
        await running.value

        #expect(next.store.attempt == kept)
        #expect(next.coordinator.blocksRepeat)
        #expect(stale.transport.events == events)
        #expect(stale.transport.tracked.isEmpty)
    }

    @Test("An answer that lands just before sign-out writes and starts nothing after it", arguments: [Moment.send, .saleWait, .statusRead])
    func stop_asAnswerLands_goesNoFurther(at moment: Moment) async throws {
        // Signs out one step later each time, until the run acts on the answer before it is stopped.
        // One pass can miss the step that matters, since part of the run is off the main actor.
        for _ in 0..<50 {
            var yields = 0
            while try await !actsOnAnswer(at: moment, stoppingAfter: yields) {
                yields += 1
                try #require(yields < 1_000, "The answer was never acted on")
            }
        }
    }

    /// Stops a run `yields` steps after its answer lands, and returns whether it had recorded the
    /// sale, or begun waiting for the send, by then.
    private func actsOnAnswer(at moment: Moment, stoppingAfter yields: Int) async throws -> Bool {
        let funds = moment == .send ? [WithdrawFunds.dollarsOnly] : [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered]
        let rig = WithdrawRig(funds: funds, callTimeout: .seconds(60))
        let transport = rig.transport
        var held: CheckedContinuation<Void, Never>? {
            switch moment {
            case .send: transport.heldSend
            case .statusRead: transport.heldState
            case .saleWait, .sendWait: transport.heldWait
            case .refresh: transport.heldRefresh
            case .pending: transport.heldPending
            }
        }
        if moment == .send {
            transport.holdSend = true
        } else if moment == .statusRead {
            let sale = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: WithdrawFunds.mixed)
            let ids = WithdrawSubmissionStore.KeptIDs.generate()
            var kept = try WithdrawFunds.kept(WithdrawFunds.mixed, startedAt: rig.wall.date)
            kept.sells = [.init(source: sale.source, quarks: sale.tokenQuarks, netQuarks: sale.deliveredQuarks, ids: ids, mayLand: true)]
            kept.keepReviewedFees()
            try #require(rig.store.begin(kept, replacing: nil))
            transport.serverStates[try #require(ids.swap)] = .finalized
            transport.holdNextState = true
        } else {
            transport.holdNextWait = true
        }
        let plan = try WithdrawFunds.plan(moment == .send ? WithdrawFunds.dollarsOnly : WithdrawFunds.mixed)
        let running = Task { await rig.submit(plan) }
        try await WithdrawRig.until { held != nil }

        // The step after the answer stays unanswered, so the run can't finish before it is stopped.
        if moment == .send { transport.holdNextWait = true } else { transport.holdRefresh = true }
        held?.resume()
        for _ in 0..<yields { await Task.yield() }
        rig.coordinator.stop()
        let kept = try #require(rig.store.attempt)
        let events = transport.events
        await running.value
        (moment == .send ? transport.heldWait : transport.heldRefresh)?.resume()

        #expect(rig.store.attempt == kept, "Stopped \(yields) steps after the answer")
        #expect(transport.events == events)
        #expect(!rig.store.isBusy)
        return moment == .send ? events.contains("wait") : kept.sells.contains(where: \.completed)
    }

    @Test("A send held at sign-out keeps the account until it answers, and stays unresolved unless it never went out",
          arguments: [false, true])
    func stop_duringSend_keepsItsAnswer(neverWentOut: Bool) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], callTimeout: .seconds(5))
        let plan = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)
        rig.transport.holdSend = true
        let running = Task { await rig.submit(plan) }
        try await WithdrawRig.until { rig.transport.heldSend != nil }
        let ids = try #require(rig.store.attempt?.send?.ids)
        #expect(rig.store.attempt?.send?.mayLand == true)

        rig.coordinator.stop()
        let next = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], sharing: rig, callTimeout: .seconds(5))
        for _ in 0..<20 { await Task.yield() }
        #expect(rig.store.isBusy)
        #expect(next.coordinator.blocksRepeat)
        #expect(rig.store.attempt?.send?.mayLand == true)

        if neverWentOut { rig.transport.sendError = WithdrawTransportError.signedOut }
        rig.transport.heldSend?.resume()
        await running.value

        #expect(!rig.store.isBusy)
        #expect(rig.store.attempt?.send?.ids == ids)
        #expect(rig.store.attempt?.send?.mayLand == !neverWentOut)
        #expect(rig.transport.moneyCalls == ["send"])
        #expect(next.transport.moneyCalls.isEmpty)
        #expect(rig.transport.tracked.isEmpty)
    }

    @Test("A send refused after sign-out never brings back or changes an attempt it no longer owns", arguments: [false, true])
    func stop_duringSend_refusalLeavesOthersAttempt(isReplaced: Bool) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], callTimeout: .seconds(5))
        let plan = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)
        rig.transport.holdSend = true
        let running = Task { await rig.submit(plan) }
        try await WithdrawRig.until { rig.transport.heldSend != nil }
        let id = try #require(rig.store.attempt?.id)

        rig.coordinator.stop()
        if isReplaced {
            var other = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, startedAt: rig.wall.date)
            other.send = .init(ids: .generate(), mayLand: true)
            #expect(rig.store.begin(other, replacing: id))
        } else {
            rig.store.remove(id: id)
        }
        let kept = rig.store.attempt
        #expect((kept != nil) == isReplaced)
        #expect(kept?.id != id)
        rig.transport.sendError = WithdrawTransportError.signedOut
        rig.transport.heldSend?.resume()
        await running.value

        #expect(rig.store.attempt == kept)
        #expect(!rig.store.isBusy)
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
