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
        #expect(second.coordinator.state == .stillProcessing)
        await second.coordinator.checkStatus()
        #expect(second.coordinator.state == .superseded)
        #expect(second.transport.events.isEmpty)
        #expect(first.transport.sends.count == 1)
        #expect(first.transport.tracked.map(\.successful) == [true])
        #expect(second.transport.tracked.map(\.successful) == [])
    }

    @Test("A swipe that waited on a running withdrawal asks for a new Review when that one fails, and never shows its failure")
    func twoCoordinators_originalFails_secondIsSuperseded() async throws {
        let first = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], callTimeout: .seconds(5))
        let second = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], sharing: first, callTimeout: .seconds(5))
        first.transport.holdRefresh = true
        first.transport.sendError = URLError(.timedOut)
        first.transport.signsLostSends = true
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)

        let running = Task { await first.submit(reviewed) }
        try await WithdrawRig.until { first.transport.heldRefresh != nil }
        await second.submit(reviewed)
        #expect(second.coordinator.state == .stillProcessing)
        #expect(second.transport.events.isEmpty)
        first.transport.heldRefresh?.resume()
        await running.value
        let original = try #require(first.store.attempt?.send?.ids.swap)

        first.transport.serverStates[original] = .failed
        second.transport.serverStates[original] = .failed
        await second.coordinator.checkStatus()

        #expect(second.coordinator.state == .superseded)
        #expect(second.transport.events == ["pending", "state"])
        await first.coordinator.checkStatus()
        #expect(first.coordinator.state == .failed(.couldNotComplete))
        #expect((first.transport.tracked + second.transport.tracked).map(\.successful) == [false])
        #expect(first.transport.sends.count + second.transport.sends.count == 1)
    }

    @Test("A status read that answers after a newer swipe began neither clears nor ends it")
    func lateStatusRead_newerSwipe_isIgnored() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], callTimeout: .seconds(5))
        rig.transport.sendError = URLError(.timedOut)
        rig.transport.signsLostSends = true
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
    private func keptSend(
        in rig: WithdrawRig,
        funds: WithdrawEntryFunds = WithdrawFunds.dollarsOnly,
        mismatch: Mismatch? = nil
    ) throws -> (swapID: SwapId, fundingIntentID: PublicKey) {
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        let swapID = try #require(ids.swap)
        let fundingIntentID = try #require(ids.fundingIntent)
        var kept = try WithdrawFunds.kept(funds, startedAt: rig.wall.date)
        kept.send = .init(ids: ids, mayLand: true)
        #expect(rig.store.begin(kept, replacing: nil))
        rig.transport.pending = [PendingWithdrawSwap(
            swapID: swapID,
            state: .created,
            fundingIntentID: mismatch == .fundingID ? .generate()! : fundingIntentID,
            fromMint: .usdf,
            toMint: mismatch == .mint ? .usdf : .usdc,
            destinationOwner: mismatch == .owner ? .generate()! : WithdrawFunds.destination,
            amountQuarks: kept.authorization.netQuarks + (mismatch == .amount ? 1 : 0),
            feeQuarks: mismatch == .fee ? 250_001 : 250_000
        )]
        rig.transport.serverStates[swapID] = .created
        return (swapID, fundingIntentID)
    }

    /// What a new swipe approves differently from the kept send.
    enum OtherApproval: CaseIterable, Sendable {
        case amount, destination, fee
    }

    @Test("A created send is not funded by a swipe that approved another amount, wallet or fee", arguments: OtherApproval.allCases)
    func createdSend_otherApproval_isNotFunded(other: OtherApproval) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = try keptSend(in: rig)
        // The balances and the fee read back still cover the kept send, so only what was approved differs.
        let reviewed = other == .fee ? WithdrawFunds.usd(dollars: 20_000_000, feeMicros: 300_000) : WithdrawFunds.dollarsOnly
        let plan = try WithdrawFunds.plan(reviewed, other == .amount ? 9_000_000 : 10_000_000)
        let address = other == .destination ? try #require(PublicKey.generate()) : WithdrawFunds.destination

        await rig.coordinator.submit(terms: try #require(reviewed.reviewedTerms(plan: plan)), address: address)

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.transport.signed.isEmpty)
        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.store.attempt?.send?.ids.swap == ids.swapID)
    }

    /// A new swipe is what funds here. Only a new swipe or the one that started the swap does; a relaunch
    /// and Check Status never do.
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

    @Test("A created send signed below the approved send is funded once, and one at the approved send is not")
    func createdSend_signedBelowTheApprovedSend_isFundedOnce() async throws {
        // The review approved a $10.00 send, the Dollars held came to $9.95 once the sales finished, and
        // the send was kept at that amount before its call: it lands as 9,950,000 less the 250,000 fee.
        for (landed, funded) in [(UInt64(9_700_000), true), (UInt64(9_750_000), false)] {
            let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
            let ids = WithdrawSubmissionStore.KeptIDs.generate()
            let swapID = try #require(ids.swap)
            var kept = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, startedAt: rig.wall.date)
            kept.authorization.keepSend(9_950_000)
            kept.send = .init(ids: ids, mayLand: true)
            #expect(rig.store.begin(kept, replacing: nil))
            rig.transport.pending = [PendingWithdrawSwap(
                swapID: swapID,
                state: .created,
                fundingIntentID: try #require(ids.fundingIntent),
                fromMint: .usdf,
                toMint: .usdc,
                destinationOwner: WithdrawFunds.destination,
                amountQuarks: landed,
                feeQuarks: 250_000
            )]
            rig.transport.serverStates[swapID] = .created

            await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

            #expect(rig.transport.funded.map(\.swapID) == (funded ? [swapID] : []), "landed \(landed)")
        }
    }

    @Test("A created send that differs from its authorization is never funded", arguments: Mismatch.allCases)
    func createdSend_mismatched_isNeverFunded(mismatch: Mismatch) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = try keptSend(in: rig, mismatch: mismatch)
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)

        await rig.submit(reviewed)
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .stillProcessing)

        rig.wall.date += 601
        await rig.submit(reviewed)
        await rig.coordinator.checkStatus()
        await rig.coordinator.resume()
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .stillProcessing)

        let next = relaunched(rig, funds: [WithdrawFunds.dollarsOnly])
        await next.submit(reviewed)
        #expect(next.transport.moneyCalls.isEmpty)
        #expect(next.coordinator.state == .stillProcessing)
        #expect(next.store.attempt?.send?.ids.swap == ids.swapID)
        #expect(next.store.attempt?.send?.ids.fundingIntent == ids.fundingIntentID)
        #expect((rig.transport.tracked + next.transport.tracked).isEmpty)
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
        #expect(rig.coordinator.state == .superseded)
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

    private static let approvedTen = WithdrawSubmissionStore.Converted.Approved(
        currency: CurrencyCode.usd.rawValue, amountMicros: 10_000_000, amountQuarks: 10_000_000
    )

    /// The sale of `source` that `mixed` or `twoSells` plans, finished on the server by an attempt since replaced.
    private func finishedSale(of source: String, in funds: WithdrawEntryFunds, on rig: WithdrawRig) throws -> WithdrawSubmissionStore.Converted {
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        let sale = try WithdrawFunds.sale(source, in: funds)
        rig.transport.serverStates[try #require(ids.swap)] = .finalized
        // The Dollars the account held before the sale, so the credit-lag hold can prove it once they show.
        let before = funds.holdings[WithdrawEntryFunds.dollarsID] ?? 0
        return .init(approved: Self.approvedTen, sells: [
            .init(source: sale.source, quarks: sale.tokenQuarks, netQuarks: sale.deliveredQuarks, ids: ids, mayLand: true, dollarsBefore: before),
        ])
    }

    // MARK: Uncertain calls never expire

    /// The same account after a restart, over the same server.
    private func relaunched(_ rig: WithdrawRig, funds: [WithdrawEntryFunds]) -> WithdrawRig {
        let next = WithdrawRig(funds: funds, sharing: rig)
        next.transport.serverStates = rig.transport.serverStates
        next.transport.pending = rig.transport.pending
        return next
    }

    /// Keeps `mixed`'s $10.00 withdrawal with its Jeffy sell created and listed on the server.
    private func keptCreatedSell(in rig: WithdrawRig, mayLand: Bool, earlier: WithdrawSubmissionStore.Converted? = nil) throws -> SwapId {
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        let swapID = try #require(ids.swap)
        var kept = try WithdrawFunds.kept(WithdrawFunds.mixed, startedAt: rig.wall.date)
        let sale = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: WithdrawFunds.mixed)
        kept.sells = [.init(source: sale.source, quarks: sale.tokenQuarks, netQuarks: sale.deliveredQuarks, ids: ids, mayLand: mayLand)]
        if mayLand { kept.authorization.keepSignedFees([sale.source: sale.soldQuarks - sale.deliveredQuarks]) }
        kept.earlier = earlier
        #expect(rig.store.begin(kept, replacing: nil))
        rig.transport.pending = [PendingWithdrawSwap(
            swapID: swapID,
            state: .created,
            fundingIntentID: try #require(ids.fundingIntent),
            fromMint: try PublicKey(base58: WithdrawFunds.jeffy),
            toMint: .usdf,
            destinationOwner: nil,
            amountQuarks: sale.tokenQuarks,
            feeQuarks: 0
        )]
        rig.transport.serverStates[swapID] = .created
        return swapID
    }

    @Test("A created send missing from the first pending list is listed again, then funded under its kept ids")
    func createdSend_listedLate_isFundedOnce() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = try keptSend(in: rig)
        rig.transport.pendingSequence = [[]]

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.moneyCalls == ["fund"])
        #expect(rig.transport.funded.map(\.fundingIntentID) == [ids.fundingIntentID])
        #expect(rig.succeeded)
    }

    @Test("A created send the pending list never shows holds at 4.2 until the server finalizes it")
    func createdSend_neverListed_holdsUntilFinalized() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = try keptSend(in: rig)
        rig.transport.pending = []
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)

        await rig.submit(reviewed)
        rig.wall.date += 601
        await rig.submit(reviewed)
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .stillProcessing)

        rig.transport.serverStates[ids.swapID] = .finalized
        await rig.submit(reviewed)

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .superseded)
        #expect(rig.transport.tracked.map(\.successful) == [true])
    }

    @Test("A send call that never answered holds at 4.2 past 120 seconds, a restart and Check Status")
    func lostSend_neverExpires() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.sendLands = false
        rig.transport.unanswered = [.send]
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)

        await rig.submit(reviewed)
        #expect(rig.coordinator.state == .stillProcessing)
        let swapID = try #require(rig.store.attempt?.send?.ids.swap)

        rig.wall.date += 121
        await rig.submit(reviewed)
        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.transport.sends.count == 1)

        let next = relaunched(rig, funds: [WithdrawFunds.dollarsOnly])
        await next.submit(reviewed)
        await next.coordinator.resume()
        #expect(next.coordinator.state == .stillProcessing)
        #expect(next.store.attempt?.send?.ids.swap == swapID)

        next.transport.serverStates[swapID] = .finalized
        await next.coordinator.checkStatus()

        #expect(next.coordinator.state == .superseded)
        #expect(next.transport.moneyCalls.isEmpty)
        #expect((rig.transport.tracked + next.transport.tracked).map(\.successful) == [true])
    }

    @Test("A sell call that never answered is never sold again, and counts once it lands after a restart")
    func lostSell_neverExpires() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        rig.transport.sellLands = false
        rig.transport.unanswered = [.sell]
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.mixed)

        await rig.submit(reviewed)
        rig.wall.date += 601
        await rig.submit(reviewed)
        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.transport.moneyCalls == ["sell jeffy"])
        let swapID = try #require(rig.transport.sells.first?.swapID)

        let next = relaunched(rig, funds: [WithdrawFunds.mixed])
        await next.submit(reviewed)
        await next.coordinator.checkStatus()
        #expect(next.coordinator.state == .stillProcessing)
        #expect(next.transport.moneyCalls.isEmpty)

        next.transport.serverStates[swapID] = .finalized
        next.transport.funds = [WithdrawFunds.mixedDelivered]
        await next.submit(try WithdrawFunds.plan(WithdrawFunds.mixedDelivered, WithdrawFunds.mixedDeliveredAmount))

        #expect(next.transport.moneyCalls == ["send"])
        #expect(next.succeeded)
    }

    @Test("A funding call that never answered is only ever repeated under the same ids")
    func lostFunding_keepsItsIDs() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = try keptSend(in: rig)
        rig.transport.fundError = URLError(.timedOut)
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)

        await rig.submit(reviewed)
        #expect(rig.coordinator.state == .stillProcessing)
        rig.wall.date += 121
        await rig.submit(reviewed)
        #expect(rig.coordinator.state == .stillProcessing)

        let next = relaunched(rig, funds: [WithdrawFunds.dollarsOnly])
        await next.submit(reviewed)

        #expect(next.succeeded)
        #expect((rig.transport.funded + next.transport.funded).allSatisfy {
            $0.swapID == ids.swapID && $0.fundingIntentID == ids.fundingIntentID
        })
        #expect(rig.transport.sends.isEmpty)
        #expect(next.transport.sends.isEmpty)
    }

    @Test("A funding call whose answer arrives after a restart is followed, not repeated")
    func lateFunding_isFollowed() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = try keptSend(in: rig)
        rig.transport.fundError = URLError(.timedOut)
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)
        await rig.submit(reviewed)

        let next = relaunched(rig, funds: [WithdrawFunds.dollarsOnly])
        next.transport.serverStates[ids.swapID] = .funding
        next.transport.waitAnswer = .unknown
        await next.submit(reviewed)
        #expect(next.coordinator.state == .stillProcessing)

        next.transport.serverStates[ids.swapID] = .finalized
        await next.coordinator.checkStatus()

        #expect(next.coordinator.state == .superseded)
        #expect(next.transport.moneyCalls.isEmpty)
    }

    @Test("An attempt that can't be read back holds at 4.2 and is never overwritten")
    func unreadableAttempt_holds() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let key = "withdrawV2.attempt.\(rig.userID.uuidString)"
        let unreadable = Data("x".utf8)
        rig.defaults.set(unreadable, forKey: key)

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))
        await rig.coordinator.checkStatus()
        await rig.coordinator.resume()

        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.defaults.data(forKey: key) == unreadable)
    }

    // MARK: An unseen send comes before new sales

    @Test("A send the server shows only after the first read ends the swipe before any sale")
    func unseenSend_thenFinalized_sellsNothing() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        let ids = try keptSend(in: rig)
        rig.transport.pending = []
        rig.transport.serverStates[ids.swapID] = .finalized
        rig.transport.stateSequence[ids.swapID] = [nil]

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .superseded)
        #expect(rig.transport.tracked.map(\.successful) == [true])
    }

    @Test("A send the server never showed blocks new sales for the same amount and wallet")
    func unseenSend_blocksSales() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        let ids = try keptSend(in: rig)
        rig.transport.pending = []
        rig.transport.serverStates[ids.swapID] = nil

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .stillProcessing)

        rig.transport.serverStates[ids.swapID] = .finalized
        await rig.coordinator.checkStatus()

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .superseded)
        #expect(rig.transport.tracked.map(\.successful) == [true])
    }

    // MARK: A status read belongs to one attempt and leg

    @Test("A sale read that answers late ends its own swipe and leaves another coordinator's send alone")
    func lateSaleRead_otherCoordinatorsSend_isKept() async throws {
        let first = WithdrawRig(funds: [WithdrawFunds.mixed], callTimeout: .seconds(5))
        first.transport.waitAnswer = .unknown
        await first.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))
        #expect(first.coordinator.state == .stillProcessing)
        let sale = try #require(first.transport.sells.first?.swapID)

        first.transport.serverStates[sale] = .finalized
        first.transport.holdNextState = true
        let status = Task { await first.coordinator.checkStatus() }
        try await WithdrawRig.until { first.transport.heldState != nil }

        let second = WithdrawRig(funds: [WithdrawFunds.mixedDelivered], sharing: first, callTimeout: .seconds(5))
        second.transport.serverStates[sale] = .finalized
        second.transport.sendError = URLError(.timedOut)
        second.transport.signsLostSends = true
        await second.submit(try WithdrawFunds.plan(WithdrawFunds.mixedDelivered, WithdrawFunds.mixedDeliveredAmount))
        #expect(second.coordinator.state == .stillProcessing)
        let kept = try #require(second.store.attempt)
        #expect(kept.send != nil)

        first.transport.heldState?.resume()
        await status.value

        #expect(first.coordinator.state == .failed(.partiallyConverted))
        #expect(Set(first.transport.stateReads) == [sale])
        #expect(first.store.attempt == kept)
        #expect(first.transport.moneyCalls == ["sell jeffy"])
        #expect(first.transport.tracked.map(\.successful) == [false])
    }

    enum NewerRun: CaseIterable, Sendable {
        /// The newer withdrawal waits at 4.2 with its ids kept.
        case unknown
        /// The newer withdrawal's send call has not answered yet.
        case running
    }

    @Test("Check Status draws the withdrawal its swipe captured, never the newer one another coordinator kept",
          arguments: NewerRun.allCases, [false, true])
    func checkStatus_newerAttemptKept_readsOnlyCaptured(newer: NewerRun, isAwaited: Bool) async throws {
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)
        let first = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        first.transport.sendError = URLError(.timedOut)
        first.transport.signsLostSends = true
        await first.submit(reviewed)
        let older = try #require(first.store.attempt?.send?.ids.swap)

        // The screen that asks is either the one that sent it or one that waits on it after a relaunch.
        let reader = isAwaited ? relaunched(first, funds: [WithdrawFunds.dollarsOnly]) : first
        if isAwaited { await reader.submit(reviewed) }
        #expect(reader.coordinator.state == .stillProcessing)
        reader.transport.serverStates[older] = .finalized
        reader.transport.events = []
        reader.transport.stateReads = []
        reader.transport.holdNextState = true
        let overlapping = Task { await reader.coordinator.checkStatus() }
        try await WithdrawRig.until { reader.transport.heldState != nil }

        // Another coordinator finishes the older one and starts its own.
        let other = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], sharing: first, callTimeout: .seconds(5))
        other.transport.serverStates[older] = .finalized
        await other.submit(reviewed)
        #expect(other.coordinator.state == .superseded)
        let run: Task<Void, Never>
        switch newer {
        case .unknown:
            other.transport.sendError = URLError(.timedOut)
            other.transport.signsLostSends = true
            run = Task { await other.submit(reviewed) }
            await run.value
            #expect(other.coordinator.state == .stillProcessing)
        case .running:
            other.transport.holdSend = true
            run = Task { await other.submit(reviewed) }
            try await WithdrawRig.until { other.transport.heldSend != nil }
        }
        let kept = try #require(other.store.attempt)
        #expect(kept.send?.ids.swap != older)
        let otherEvents = other.transport.events

        reader.transport.heldState?.resume()
        await overlapping.value
        #expect(isAwaited ? reader.coordinator.state == .superseded : reader.succeeded)
        await reader.coordinator.checkStatus()

        #expect(isAwaited ? reader.coordinator.state == .superseded : reader.succeeded)
        #expect(Set(reader.transport.stateReads) == [older])
        #expect(reader.transport.events == ["pending", "state", "pending", "state"])
        #expect(reader.transport.tracked.isEmpty)
        #expect(other.transport.events == otherEvents)
        #expect(other.transport.tracked.map(\.successful) == [true])
        #expect(reader.store.attempt == kept)

        other.transport.heldSend?.resume()
        await run.value
    }

    @Test("A send that failed or was cancelled after a relaunch shows 4.3c, or 4.3d after a sale, and one retry sends once",
          arguments: [SwapState.failed, .cancelled], [false, true])
    func awaitedSend_failed_thenRetried(state: SwapState, afterSale: Bool) async throws {
        let funds = afterSale ? WithdrawFunds.mixedDelivered : WithdrawFunds.dollarsOnly
        let rig = WithdrawRig(funds: afterSale ? [WithdrawFunds.mixed, funds] : [funds])
        rig.transport.sendError = URLError(.timedOut)
        rig.transport.signsLostSends = true
        await rig.submit(try WithdrawFunds.plan(afterSale ? WithdrawFunds.mixed : funds))
        let lost = try #require(rig.store.attempt?.send?.ids.swap)
        #expect(rig.store.attempt?.completedSells.count == (afterSale ? 1 : 0))

        let next = relaunched(rig, funds: [funds])
        let reviewed = try WithdrawFunds.plan(funds, afterSale ? WithdrawFunds.mixedDeliveredAmount : 10_000_000)
        await next.submit(reviewed)
        #expect(next.coordinator.state == .stillProcessing)

        next.transport.serverStates[lost] = state
        next.transport.events = []
        await next.coordinator.checkStatus()
        await next.coordinator.checkStatus()

        #expect(next.coordinator.state == .failed(afterSale ? .partiallyConverted : .couldNotComplete))
        #expect(!next.transport.events.isEmpty)
        #expect(next.transport.events == ["pending", "state"])
        #expect(next.transport.tracked.map(\.successful) == [false])

        await next.submit(reviewed)

        #expect(next.transport.moneyCalls == ["send"])
        #expect(next.transport.sends.first?.swapID != lost)
        #expect(next.succeeded)
        #expect(next.transport.tracked.map(\.successful) == [false, true])
    }

    enum SaleReading: CaseIterable, Sendable {
        case unseen, completed, failed
    }

    @Test("With an awaited send failed, an unknown sale shows 4.2, a completed one 4.3d and a failed one 4.3c",
          arguments: SaleReading.allCases)
    func awaitedSend_failed_precedence(sale: SaleReading) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        let send = WithdrawSubmissionStore.KeptIDs.generate()
        let sell = WithdrawSubmissionStore.KeptIDs.generate()
        var kept = try WithdrawFunds.kept(WithdrawFunds.mixed, startedAt: rig.wall.date)
        let leg = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: WithdrawFunds.mixed)
        kept.sells = [.init(
            source: leg.source, quarks: leg.tokenQuarks, netQuarks: leg.deliveredQuarks, ids: sell, mayLand: true,
            finalizedAt: sale == .completed ? rig.wall.date : nil
        )]
        kept.keepReviewedFees()
        kept.send = .init(ids: send, mayLand: true)
        #expect(rig.store.begin(kept, replacing: nil))
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))
        #expect(rig.coordinator.state == .stillProcessing)

        rig.transport.serverStates[send.swap!] = .failed
        if sale == .failed { rig.transport.serverStates[sell.swap!] = .failed }
        await rig.coordinator.checkStatus()

        switch sale {
        case .unseen: #expect(rig.coordinator.state == .stillProcessing)
        case .completed: #expect(rig.coordinator.state == .failed(.partiallyConverted))
        case .failed: #expect(rig.coordinator.state == .failed(.couldNotComplete))
        }
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    @Test("Ids kept for a send that never went out hide no lost sale and are never used again")
    func unusedSendIDs_lostSale_holdsUntilSaleSettles() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.sendError = WithdrawTransportError.quoteChanged
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))
        #expect(rig.coordinator.state == .failed(.balanceChanged))
        let unused = try #require(rig.store.attempt?.send?.ids.swap)

        // The Dollars moved, so the retry sells first, and that sale's call never answers.
        rig.transport.sendError = nil
        rig.transport.funds = [WithdrawFunds.mixed]
        rig.transport.sellLands = false
        rig.transport.unanswered = [.sell]
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.mixed)
        await rig.submit(reviewed)
        #expect(rig.coordinator.state == .stillProcessing)
        let kept = try #require(rig.store.attempt)
        #expect(kept.send?.ids.swap != unused)
        #expect(kept.send?.mayLand != true)
        let sale = try #require(kept.sells.first?.ids.swap)

        rig.wall.date += 601
        rig.transport.events = []
        await rig.coordinator.checkStatus()
        await rig.coordinator.resume()
        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.transport.events == ["pending", "state", "pending", "state"])
        #expect(rig.transport.tracked.count == 1)

        let next = relaunched(rig, funds: [WithdrawFunds.mixed])
        await next.submit(reviewed)
        await next.coordinator.checkStatus()
        await next.coordinator.resume()
        #expect(next.coordinator.state == .stillProcessing)
        #expect(next.transport.moneyCalls.isEmpty)
        #expect(next.transport.tracked.isEmpty)
        #expect(next.store.attempt == kept)

        next.transport.serverStates[sale] = .finalized
        next.transport.events = []
        await next.coordinator.checkStatus()
        #expect(next.coordinator.state == .failed(.partiallyConverted))
        #expect(next.transport.events == ["pending", "state"])

        next.transport.funds = [WithdrawFunds.mixedDelivered]
        await next.submit(try WithdrawFunds.plan(WithdrawFunds.mixedDelivered, WithdrawFunds.mixedDeliveredAmount))
        #expect(next.transport.moneyCalls == ["send"])
        #expect(next.transport.sends.count == 1)
        #expect(next.transport.sends.first?.swapID != unused)
        #expect(next.transport.proofs.last?.sales.map(\.swapID) == [sale])
        #expect(next.succeeded)
    }

    @Test("A sale read that answers after the run moved on to its send ends nothing")
    func lateSaleRead_ownSend_isKept() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered], callTimeout: .seconds(5))
        rig.transport.holdNextWait = true
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.mixed)
        let run = Task { await rig.submit(reviewed) }
        try await WithdrawRig.until { rig.transport.heldWait != nil }

        rig.transport.serverStates[try #require(rig.transport.sells.first?.swapID)] = .finalized
        rig.transport.holdNextState = true
        let status = Task { await rig.coordinator.checkStatus() }
        try await WithdrawRig.until { rig.transport.heldState != nil }

        rig.transport.sendError = URLError(.timedOut)
        rig.transport.signsLostSends = true
        rig.transport.heldWait?.resume()
        await run.value
        #expect(rig.coordinator.state == .stillProcessing)
        let kept = try #require(rig.store.attempt)
        #expect(kept.send != nil)

        rig.transport.heldState?.resume()
        await status.value

        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.store.attempt == kept)
        #expect(rig.transport.tracked.isEmpty)
    }

    // MARK: Recovered swaps are authorized like new ones

    @Test("A created CAD send is not funded once the rate moved under an unchanged displayed fee")
    func createdSend_rateMoved_isNotFunded() async throws {
        let reviewed = WithdrawFunds.cad(fx: 1.341, feeMicros: 340_000)
        let refreshed = WithdrawFunds.cad(fx: 1.359, feeMicros: 340_000)
        let terms = try #require(reviewed.reviewedTerms(plan: try WithdrawFunds.plan(reviewed, 10_080_000)))

        for (funds, isFunded) in [(reviewed, true), (refreshed, false)] {
            let rig = WithdrawRig(funds: [funds])
            let ids = WithdrawSubmissionStore.KeptIDs.generate()
            let swapID = try #require(ids.swap)
            var kept = try WithdrawFunds.kept(reviewed, 10_080_000, startedAt: rig.wall.date)
            kept.send = .init(ids: ids, mayLand: true)
            #expect(rig.store.begin(kept, replacing: nil))
            rig.transport.pending = [PendingWithdrawSwap(
                swapID: swapID,
                state: .created,
                fundingIntentID: try #require(ids.fundingIntent),
                fromMint: .usdf,
                toMint: .usdc,
                destinationOwner: WithdrawFunds.destination,
                amountQuarks: kept.authorization.netQuarks,
                feeQuarks: kept.authorization.feeQuarks
            )]
            rig.transport.serverStates[swapID] = .created

            await rig.submit(terms: terms)

            #expect(rig.transport.moneyCalls == (isFunded ? ["fund"] : []))
            #expect(rig.succeeded == isFunded)
            #expect((rig.coordinator.state == .stillProcessing) != isFunded)
        }
    }

    // MARK: Precedence over every kept leg

    @Test("A created send that fails after a completed sale shows 4.3d, and an unseen one shows 4.2", arguments: [
        ([SwapState?.some(.created), .failed], WithdrawSubmissionState.failed(.partiallyConverted)),
        ([nil], .stillProcessing),
    ])
    func keptSend_afterSale_precedence(reads: [SwapState?], expected: WithdrawSubmissionState) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixedDelivered])
        // A $10.00 withdrawal over `mixed`: its send is $9.94, the $4.00 Dollars and the Jeffy sale's $5.94.
        let ids = try keptSend(in: rig, funds: WithdrawFunds.mixed)
        var kept = try #require(rig.store.attempt)
        kept.earlier = try finishedSale(of: WithdrawFunds.jeffy, in: WithdrawFunds.mixed, on: rig)
        // The $10.00 withdrawal's first approval covered the $6.00 Jeffy sale that finished.
        kept.keepApprovedFigures(of: try WithdrawFunds.plan(WithdrawFunds.mixed))
        #expect(rig.store.save(kept))
        rig.transport.stateSequence[ids.swapID] = reads
        if reads == [nil] {
            rig.transport.pending = []
            rig.transport.serverStates[ids.swapID] = nil
        }

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.coordinator.state == expected)
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    // MARK: A send the server ended is not one that may still land

    /// A kept $10.00 send over `mixed` after its Jeffy sale finished, which the server holds in `state`. Only a
    /// created swap is still listed as waiting on a client.
    private func endedSend(on rig: WithdrawRig, state: SwapState) throws -> SwapId {
        let ids = try keptSend(in: rig, funds: WithdrawFunds.mixed)
        var kept = try #require(rig.store.attempt)
        kept.earlier = try finishedSale(of: WithdrawFunds.jeffy, in: WithdrawFunds.mixed, on: rig)
        kept.keepApprovedFigures(of: try WithdrawFunds.plan(WithdrawFunds.mixed))
        #expect(rig.store.save(kept))
        rig.transport.serverStates[ids.swapID] = state
        if state != .created { rig.transport.pending = [] }
        return ids.swapID
    }

    @Test("A created send under other terms stops the swipe as unknown, and makes no second send")
    func createdSend_otherTerms_stopsUnknown() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixedDelivered])
        _ = try endedSend(on: rig, state: .created)

        // A review of another amount than the one the send was made for.
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixedDelivered, 9_000_000))

        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.transport.moneyCalls.isEmpty, "events: \(rig.transport.events)")
    }

    @Test("A send the server ended no longer holds the swipe: it goes on, sells nothing sold, and sends once under new ids", arguments: [
        SwapState.cancelled, .failed,
    ])
    func endedSend_swipeGoesOn(ended: SwapState) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixedDelivered])
        let old = try endedSend(on: rig, state: ended)

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.transport.sells.isEmpty)
        #expect(rig.transport.sends.count == 1, "events: \(rig.transport.events)")
        #expect(rig.transport.sends.first?.swapID != old)
        #expect(rig.succeeded)
    }

    @Test("A swipe to another wallet over a finished approval keeps the send under that wallet, so a recovery sends it there")
    func endedSend_otherWallet_keepsNewDestination() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixedDelivered])
        _ = try endedSend(on: rig, state: .cancelled)
        let other = try #require(PublicKey.generate())
        let terms = try #require(WithdrawFunds.mixed.reviewedTerms(plan: try WithdrawFunds.plan(WithdrawFunds.mixed)))
        // The send goes out and its answer is lost, so the kept record stays for a recovery to read.
        rig.transport.sendError = URLError(.notConnectedToInternet)
        rig.transport.signsLostSends = true

        await rig.coordinator.submit(terms: terms, address: other)

        let kept = try #require(rig.store.attempt, "events: \(rig.transport.events)")
        #expect(kept.send != nil)
        #expect(rig.transport.sends.last?.destination.base58 == other.base58)
        #expect(kept.destination == other.base58, "The kept send goes to the wallet the swipe named")
    }

    @Test("A send that went out lower and ended is signed at the approved send once the Dollars cover it")
    func endedLowerSend_dollarsCover_signsApproved() async throws {
        let covered = WithdrawFunds.usd(dollars: 10_500_000)
        let rig = WithdrawRig(funds: [covered])
        _ = try endedSend(on: rig, state: .cancelled)
        var kept = try #require(rig.store.attempt)
        let approved = kept.authorization.amountQuarks
        kept.authorization.keepSend(approved - 20_000)
        #expect(kept.authorization.sendQuarks == approved - 20_000)
        #expect(rig.store.save(kept))

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.transport.sends.count == 1, "events: \(rig.transport.events)")
        #expect(rig.transport.sentQuarks == [approved], "The stale lower send is not signed again")
        #expect(rig.transport.keptSendAtCall == [nil])
    }

    @Test("A fund the server refuses because it just cancelled the swap is a definite failure, not an unknown")
    func fundRefused_swapCancelled_failsDefinitely() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = try keptSend(in: rig)
        // Created when read, then cancelled by the time the refusal is looked into.
        rig.transport.stateSequence[ids.swapID] = [.created, .created, .cancelled]
        rig.transport.fundError = ErrorSwap.denied([], kinds: [], messages: ["swap state is cancelled"])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.coordinator.state != .stillProcessing, "events: \(rig.transport.events)")
        #expect(rig.transport.sends.isEmpty)
    }

    @Test("A completed sale whose kept ids can't be read leaves the created send unfunded, with its ids kept")
    func malformedSale_createdSend_holds() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixedDelivered])
        let ids = try keptSend(in: rig)
        var kept = try #require(rig.store.attempt)
        let sale = try #require(try finishedSale(of: WithdrawFunds.jeffy, in: WithdrawFunds.mixed, on: rig).sells.first)
        kept.earlier = .init(approved: Self.approvedTen, sells: [
            .init(source: sale.source, quarks: sale.quarks, netQuarks: sale.netQuarks, ids: .init(swapID: Data(), fundingIntentID: Data()), mayLand: true),
        ])
        #expect(rig.store.save(kept))

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixedDelivered, WithdrawFunds.mixedDeliveredAmount))
        await rig.coordinator.checkStatus()

        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.store.attempt?.send?.ids.swap == ids.swapID)
    }

    /// The fee kept for a finished sale.
    enum SaleFee: CaseIterable, Sendable {
        case reviewed, missing, impossible
    }

    /// What the server says about the send of a withdrawal whose sale finished.
    enum KeptSendReading: CaseIterable, Sendable {
        case notMade, created, finalized, failed
    }

    /// Keeps `mixed`'s withdrawal with its only sale finished, then its send as `reading` says.
    private func keptFinishedSale(
        in rig: WithdrawRig,
        fee: SaleFee,
        recorded: Bool,
        send reading: KeptSendReading
    ) throws -> WithdrawSubmissionStore.Attempt {
        let sale = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: WithdrawFunds.mixed)
        let sell = WithdrawSubmissionStore.KeptIDs.generate()
        var kept = try WithdrawFunds.kept(WithdrawFunds.mixed, startedAt: rig.wall.date)
        kept.sells = [.init(
            source: sale.source, quarks: sale.tokenQuarks, netQuarks: sale.deliveredQuarks, ids: sell, mayLand: true,
            finalizedAt: recorded ? rig.wall.date : nil, dollarsBefore: WithdrawFunds.mixed.holdings[WithdrawEntryFunds.dollarsID] ?? 0
        )]
        switch fee {
        case .reviewed: kept.keepReviewedFees()
        case .missing: break
        case .impossible: kept.authorization.keepSignedFees([sale.source: sale.soldQuarks + 1])
        }
        rig.transport.serverStates[try #require(sell.swap)] = .finalized
        kept.keepApprovedFigures(of: try WithdrawFunds.plan(WithdrawFunds.mixed))
        if reading != .notMade {
            let ids = WithdrawSubmissionStore.KeptIDs.generate()
            let swapID = try #require(ids.swap)
            let state: SwapState = switch reading {
            case .notMade, .created: .created
            case .finalized: .finalized
            case .failed: .failed
            }
            kept.send = .init(ids: ids, mayLand: true)
            rig.transport.serverStates[swapID] = state
            rig.transport.pending = [PendingWithdrawSwap(
                swapID: swapID,
                state: state,
                fundingIntentID: ids.fundingIntent,
                fromMint: .usdf,
                toMint: .usdc,
                destinationOwner: WithdrawFunds.destination,
                amountQuarks: kept.authorization.netQuarks,
                feeQuarks: kept.authorization.feeQuarks
            )]
        }
        #expect(rig.store.begin(kept, replacing: nil))
        return kept
    }

    @Test("The last sale paying in doesn't let a send go out unless the fee it was signed at is kept",
          arguments: SaleFee.allCases, [KeptSendReading.notMade, .created])
    func finishedSale_sendNeedsSignedFee(fee: SaleFee, send: KeptSendReading) async throws {
        // A send is only ever made once its sale is recorded as finished.
        for recorded in send == .created ? [true] : [true, false] {
            let rig = WithdrawRig(funds: [WithdrawFunds.mixedDelivered])
            let kept = try keptFinishedSale(in: rig, fee: fee, recorded: recorded, send: send)

            // The review the sale was approved on, so its finished sale is finished, not sold again.
            await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

            if fee == .reviewed {
                #expect(rig.transport.moneyCalls == [send == .created ? "fund" : "send"])
                #expect(rig.succeeded)
                continue
            }
            await rig.coordinator.checkStatus()
            #expect(rig.coordinator.state == .stillProcessing)
            #expect(rig.transport.moneyCalls.isEmpty)
            #expect(rig.store.attempt?.id == kept.id)
            #expect(rig.store.attempt?.sells.map(\.ids) == kept.sells.map(\.ids))
            #expect(rig.store.attempt?.send == kept.send)
        }
    }

    @Test("The server's final answer about the send stands when the sale's signed fee isn't kept",
          arguments: [SaleFee.missing, .impossible], [KeptSendReading.finalized, .failed])
    func finishedSend_ignoresSignedFee(fee: SaleFee, send: KeptSendReading) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixedDelivered])
        let kept = try keptFinishedSale(in: rig, fee: fee, recorded: true, send: send)

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixedDelivered, WithdrawFunds.mixedDeliveredAmount))

        #expect(rig.transport.moneyCalls.isEmpty)
        if send == .finalized {
            #expect(rig.coordinator.state == .superseded)
        } else {
            #expect(rig.coordinator.state == .failed(.partiallyConverted))
            #expect(rig.store.attempt?.id == kept.id)
        }
    }

    @Test("A sale made without its signed fee kept stops before the send, and Check Status keeps 4.2")
    func finishedSale_feeNeverKept_sendsNothing() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        rig.transport.reportsSignedFees = false

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))
        await rig.coordinator.checkStatus()

        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.transport.moneyCalls == ["sell jeffy"])
        let kept = try #require(rig.store.attempt)
        #expect(kept.sells.first?.completed == true)
        #expect(kept.sells.first?.ids.swap == rig.transport.sells.first?.swapID)
        #expect(kept.send == nil)
    }

    @Test("Check Status on a send that failed after a sale only reads, and shows 4.3d")
    func checkStatus_failedSendAfterSale_partiallyConverted() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        rig.transport.sendError = URLError(.timedOut)
        rig.transport.signsLostSends = true
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))
        #expect(rig.coordinator.state == .stillProcessing)

        rig.transport.serverStates[try #require(rig.store.attempt?.send?.ids.swap)] = .failed
        rig.transport.events = []
        await rig.coordinator.checkStatus()

        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(!rig.transport.events.isEmpty)
        #expect(rig.transport.events == ["pending", "state"])
    }

    @Test("A refused funding shows its own route, unless an earlier sale was converted", arguments: [false, true])
    func createdSell_refused_precedence(hasEarlierSale: Bool) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        _ = try keptCreatedSell(in: rig, mayLand: false, earlier: hasEarlierSale
            ? try finishedSale(of: WithdrawFunds.speck, in: WithdrawFunds.twoSells, on: rig)
            : nil)
        rig.transport.fundError = ErrorSwap.denied([], kinds: [.insufficientSellFee], messages: [])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.coordinator.state == .failed(hasEarlierSale ? .partiallyConverted : .feeExceedsAmount(onlyDone: false)))
        #expect(rig.transport.moneyCalls == ["fund"])
    }

    @Test("A created sell whose earlier funding may still land stays at 4.2 when a new one is refused")
    func createdSell_refusedAfterLostFunding_holds() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        let swapID = try keptCreatedSell(in: rig, mayLand: true)
        rig.transport.fundError = ErrorSwap.denied([], kinds: [.insufficientSellFee], messages: [])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.store.attempt?.sells.first?.ids.swap == swapID)
        #expect(rig.store.attempt?.sells.first?.mayLand == true)
        #expect(rig.transport.sells.isEmpty)
    }

    // MARK: Reviewed terms

    @Test("A CAD receipt shows the USDC the send delivers, not the rounded display amounts converted back")
    func cadReceipt_isExactUSDC() async throws {
        let funds = WithdrawFunds.cad(fx: 1.35, feeMicros: 340_000)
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
        let reviewed = WithdrawFunds.cad(fx: 1.341, feeMicros: 340_000)
        let refreshed = WithdrawFunds.cad(fx: 1.359, feeMicros: 340_000)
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
    func olderSend_finalized_supersedesNewSwipe(state: SwapState) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        var kept = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, 5_000_000, startedAt: rig.wall.date)
        kept.send = .init(ids: ids, mayLand: true)
        #expect(rig.store.begin(kept, replacing: nil))
        rig.transport.serverStates[ids.swap!] = state
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)

        await rig.submit(reviewed)

        #expect(rig.coordinator.state == .superseded)
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.transport.tracked.map(\.amountMicros) == [5_000_000])
        #expect(rig.transport.tracked.map(\.successful) == [true])

        await rig.submit(reviewed)

        #expect(rig.succeeded)
        #expect(rig.transport.sends.map(\.amountMicros) == [10_000_000])
    }

    @Test("Check Status that finds the older send finalized does not show the new swipe's receipt")
    func checkStatus_olderSendFinalized_supersedesNewSwipe() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        var kept = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, 5_000_000, startedAt: rig.wall.date)
        kept.send = .init(ids: ids, mayLand: true)
        #expect(rig.store.begin(kept, replacing: nil))
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))
        #expect(rig.coordinator.state == .stillProcessing)

        rig.transport.serverStates[ids.swap!] = .finalized
        rig.transport.events = []
        await rig.coordinator.checkStatus()
        await rig.coordinator.checkStatus()

        #expect(rig.coordinator.state == .superseded)
        #expect(rig.transport.events == ["pending", "state"])
        #expect(rig.transport.tracked.map(\.amountMicros) == [5_000_000])
        #expect(rig.transport.tracked.map(\.successful) == [true])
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
        rig.transport.signsLostSends = true

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.store.attempt?.send?.mayLand == true)

        rig.transport.events = []
        await rig.coordinator.checkStatus()
        #expect(rig.transport.events == ["pending", "state"])
        #expect(rig.coordinator.state == .stillProcessing)
    }

    @Test("An unknown send outranks a completed sale", arguments: unreadErrors)
    func sendTransportError_afterSale_stillProcessing(error: ErrorSwap) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        rig.transport.sendError = error
        rig.transport.signsLostSends = true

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
