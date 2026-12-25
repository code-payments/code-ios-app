//
//  WithdrawV2CrossDeviceTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// What a withdrawal another device left waiting does to a swipe here: it blocks one to the same
/// wallet until the server stops listing it, and is never adopted, funded or taken for this one.
@MainActor
@Suite("Withdraw v2 across devices")
struct WithdrawV2CrossDeviceTests {

    private struct ListUnavailable: Error {}

    /// A send this device has no record of.
    private func foreign(
        to destination: PublicKey? = WithdrawFunds.destination,
        amountQuarks: UInt64 = 9_750_000,
        state: SwapState = .created
    ) -> PendingWithdrawSwap {
        PendingWithdrawSwap(
            swapID: .generate(),
            state: state,
            fundingIntentID: .generate()!,
            fromMint: .usdf,
            toMint: .usdc,
            destinationOwner: destination,
            amountQuarks: amountQuarks,
            feeQuarks: 250_000
        )
    }

    /// Keeps a $10.00 send this device started, listed by the server in `state`.
    private func keepSend(in rig: WithdrawRig, mayLand: Bool, state: SwapState = .created) throws -> PendingWithdrawSwap {
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        var kept = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, startedAt: rig.wall.date)
        kept.send = .init(ids: ids, mayLand: mayLand)
        #expect(rig.store.begin(kept, replacing: nil))
        return PendingWithdrawSwap(
            swapID: try #require(ids.swap),
            state: state,
            fundingIntentID: ids.fundingIntent,
            fromMint: .usdf,
            toMint: .usdc,
            destinationOwner: WithdrawFunds.destination,
            amountQuarks: 9_750_000,
            feeQuarks: 250_000
        )
    }

    /// Keeps `mixed`'s $10.00 withdrawal with its Jeffy sell created on the server.
    private func keepCreatedSell(in rig: WithdrawRig, mayLand: Bool) throws -> PendingWithdrawSwap {
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        let sale = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: WithdrawFunds.mixed)
        var kept = try WithdrawFunds.kept(WithdrawFunds.mixed, startedAt: rig.wall.date)
        kept.sells = [.init(source: sale.source, quarks: sale.tokenQuarks, netQuarks: sale.deliveredQuarks, ids: ids, mayLand: mayLand)]
        kept.keepReviewedFees()
        #expect(rig.store.begin(kept, replacing: nil))
        let swapID = try #require(ids.swap)
        rig.transport.serverStates[swapID] = .created
        return PendingWithdrawSwap(
            swapID: swapID,
            state: .created,
            fundingIntentID: ids.fundingIntent,
            fromMint: try PublicKey(base58: WithdrawFunds.jeffy),
            toMint: .usdf,
            destinationOwner: nil,
            amountQuarks: sale.tokenQuarks,
            feeQuarks: 0
        )
    }

    /// The same account after a restart, over the same server.
    private func relaunched(_ rig: WithdrawRig) -> WithdrawRig {
        let next = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], sharing: rig)
        next.transport.serverStates = rig.transport.serverStates
        next.transport.pending = rig.transport.pending
        next.transport.pendingError = rig.transport.pendingError
        next.transport.pendingUnreadable = rig.transport.pendingUnreadable
        return next
    }

    /// Everything that reads a withdrawal back without a swipe.
    private func readBack(_ rig: WithdrawRig) async {
        await rig.coordinator.checkStatus()
        await rig.coordinator.resume()
        rig.coordinator.startVisit()
        await rig.coordinator.reconcile()
    }

    private func reportedErrors(_ rig: WithdrawRig) -> [WithdrawTransportError?] {
        rig.transport.reports.map { $0.error as? WithdrawTransportError }
    }

    // MARK: A new run

    @Test(
        "A withdrawal pending elsewhere to the same wallet stops a swipe before any money call, whatever its amount",
        arguments: [9_750_000, 4_750_000, 1] as [UInt64], [.created, .funding, .unknown] as [SwapState]
    )
    func newRun_pendingElsewhere_isBlocked(amountQuarks: UInt64, state: SwapState) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.pending = [foreign(amountQuarks: amountQuarks, state: state)]

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.events == ["pending"])
        #expect(rig.coordinator.state == .failed(.pendingElsewhere))
        #expect(rig.store.attempt == nil)
        #expect(!rig.coordinator.blocksRepeat)
        #expect(reportedErrors(rig) == [.otherWithdrawalPending])
        #expect(rig.transport.tracked.map(\.successful) == [false])
    }

    @Test("A swipe that would sell first is stopped before its first sale")
    func newRun_mixed_pendingElsewhere_sellsNothing() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        rig.transport.pending = [foreign()]

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.transport.events == ["pending"])
        #expect(rig.coordinator.state == .failed(.pendingElsewhere))
    }

    @Test("Pending swaps that pay another wallet, or none, stop nothing")
    func newRun_pendingToOtherWallets_sendsOnce() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.pending = [foreign(to: .generate()!), foreign(to: nil)]

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.events == ["pending", "refresh", "pending", "send", "wait"])
        #expect(rig.transport.sends.map(\.destination) == [WithdrawFunds.destination])
        #expect(rig.succeeded)
    }

    @Test("Another account's pending withdrawal to the same wallet stops nothing here")
    func newRun_pendingInOtherAccount_sendsOnce() async throws {
        let other = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        other.transport.pending = [foreign()]
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let plan = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)

        await other.submit(plan)
        await rig.submit(plan)

        #expect(other.transport.moneyCalls.isEmpty)
        #expect(rig.transport.moneyCalls == ["send"])
        #expect(rig.succeeded)
    }

    // MARK: Unavailable list

    @Test("A swipe sends nothing when the pending list can't be read", arguments: [0, 1])
    func newRun_listUnavailable_isBlocked(readsBefore: Int) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.pendingSequence = Array(repeating: [], count: readsBefore)
        rig.transport.pendingError = ListUnavailable()

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.events == (readsBefore == 0 ? ["pending"] : ["pending", "refresh", "pending"]))
        #expect(rig.coordinator.state == .failed(.swipeAgain))
        #expect(rig.transport.reports.map { $0.error is ListUnavailable } == [true])
    }

    @Test("A pending list that never answers stops the swipe once its budget is spent")
    func newRun_listNeverAnswers_isBlocked() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.holdPending = true

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))
        rig.transport.heldPending?.resume()
        for _ in 0..<20 { await Task.yield() }

        #expect(rig.transport.events == ["pending"])
        #expect(rig.coordinator.state == .failed(.swipeAgain))
    }

    @Test("A pending list that stops answering after a sale keeps the sale and sends nothing")
    func mixed_listUnavailableBeforeSend_isPartial() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        rig.transport.pendingSequence = [[], []]
        rig.transport.pendingError = ListUnavailable()

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.transport.moneyCalls == ["sell jeffy"])
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.store.attempt?.completedSells.count == 1)
        #expect(rig.store.attempt?.send == nil)
    }

    // MARK: Unreadable entry

    @Test("A pending entry the app can't read stops a swipe before any money call, as a listed one does", arguments: [0, 1])
    func newRun_entryUnreadable_isBlocked(readsBefore: Int) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.pendingSequence = Array(repeating: [], count: readsBefore)
        rig.transport.pendingUnreadable = true

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.events == (readsBefore == 0 ? ["pending"] : ["pending", "refresh", "pending"]))
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .failed(.pendingElsewhere))
        // The second read comes after the attempt's ids are kept, and before any call that moves money.
        #expect(readsBefore == 0 ? rig.store.attempt == nil : rig.store.attempt?.completedSells.isEmpty == true)
        #expect(rig.store.attempt?.send == nil)
        #expect(!rig.coordinator.blocksRepeat)
        #expect(reportedErrors(rig) == [.pendingUnreadable])
        #expect(rig.transport.reports.allSatisfy { $0.metadata["amountMicros"] == nil }, "Counts only for an unreadable entry")
    }

    @Test("An entry that can't be read after a sale keeps the sale and sends nothing")
    func mixed_entryUnreadableBeforeSend_isPartial() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        rig.transport.pendingSequence = [[], []]
        rig.transport.pendingUnreadable = true

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.transport.moneyCalls == ["sell jeffy"])
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.store.attempt?.send == nil)
    }

    @Test("A listed withdrawal after a sale keeps the sale and sends nothing")
    func mixed_listedBeforeSend_isPartial() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        rig.transport.pendingSequence = [[], []]
        rig.transport.pending = [foreign()]

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.transport.moneyCalls == ["sell jeffy"])
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.store.attempt?.send == nil)
    }

    // MARK: Appearing during a run

    @Test("A withdrawal that appears elsewhere before a Dollars send stops it")
    func dollars_appearsBeforeSend_isBlocked() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.pendingSequence = [[]]
        rig.transport.pending = [foreign()]

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.events == ["pending", "refresh", "pending"])
        #expect(rig.coordinator.state == .failed(.pendingElsewhere))
        #expect(rig.store.attempt?.send == nil)
        #expect(!rig.coordinator.blocksRepeat)
        #expect(reportedErrors(rig) == [.otherWithdrawalPending])
    }

    @Test(
        "A withdrawal that appears elsewhere stops the next money call and keeps the sales already made",
        arguments: [(1, []), (2, ["sell speck"]), (3, ["sell speck", "sell jeffy"])] as [(Int, [String])]
    )
    func twoSales_appearsDuringRun_stopsNextCall(clearReads: Int, moneyCalls: [String]) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.twoSells, WithdrawFunds.twoDelivered])
        rig.transport.pendingSequence = Array(repeating: [], count: clearReads)
        rig.transport.pending = [foreign()]

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.twoSells))

        #expect(rig.transport.moneyCalls == moneyCalls)
        #expect(rig.transport.events.last == "pending")
        #expect(rig.coordinator.state == .failed(moneyCalls.isEmpty ? .pendingElsewhere : .partiallyConverted))
        #expect(rig.store.attempt?.completedSells.count == moneyCalls.count)
        #expect(rig.store.attempt?.sells.filter(\.mayLand).count == moneyCalls.count)
        #expect(rig.store.attempt?.send == nil)
    }

    @Test("A clear run lists pending swaps before it starts and again before each money call")
    func twoSales_clear_listsBeforeEachCall() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.twoSells, WithdrawFunds.twoDelivered])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.twoSells))

        #expect(rig.transport.events == [
            "pending", "refresh",
            "pending", "sell speck", "wait",
            "pending", "sell jeffy", "wait",
            "refresh", "pending", "send", "wait",
        ])
        #expect(rig.succeeded)
    }

    // MARK: Recovery

    @Test("A kept send is funded only while its own swap is the one listed to its wallet", arguments: [false, true], [false, true])
    func recoveredSend_pendingElsewhere_isNotFunded(mayLand: Bool, appearsLast: Bool) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let own = try keepSend(in: rig, mayLand: mayLand)
        rig.transport.serverStates[own.swapID] = .created
        rig.transport.pendingSequence = appearsLast ? [[own]] : []
        rig.transport.pending = [foreign(), own]
        let kept = try #require(rig.store.attempt)
        let plan = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)

        await rig.submit(plan)

        #expect(rig.transport.events == ["pending", "state", "refresh", "state", "pending"])
        #expect(rig.coordinator.state == (mayLand ? .stillProcessing : .failed(.pendingElsewhere)))
        #expect(rig.store.attempt?.send == kept.send, "Its ids and what may land are kept as they were")
        #expect(rig.store.attempt?.authorization == kept.authorization)

        // The other withdrawal clearing funds nothing until the next swipe.
        rig.transport.pendingSequence = []
        rig.transport.pending = [own]
        await readBack(rig)
        let next = relaunched(rig)
        await readBack(next)
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(next.transport.moneyCalls.isEmpty)

        await next.submit(plan)
        #expect(next.transport.moneyCalls == ["fund"])
        #expect(next.transport.funded.map(\.swapID) == [own.swapID])
        #expect(next.transport.funded.map(\.fundingIntentID) == [try #require(own.fundingIntentID)])
    }

    @Test("A kept send is not funded when the pending list can't be read again")
    func recoveredSend_listUnavailable_isNotFunded() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let own = try keepSend(in: rig, mayLand: true)
        rig.transport.serverStates[own.swapID] = .created
        rig.transport.pendingSequence = [[own]]
        rig.transport.pendingError = ListUnavailable()

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.store.attempt?.send?.ids.swap == own.swapID)
    }

    @Test("A kept sale is not funded while another withdrawal to the wallet is pending", arguments: [false, true])
    func recoveredSale_pendingElsewhere_isNotFunded(mayLand: Bool) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        let own = try keepCreatedSell(in: rig, mayLand: mayLand)
        rig.transport.pending = [own, foreign()]
        let kept = try #require(rig.store.attempt)

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == (mayLand ? .stillProcessing : .failed(.pendingElsewhere)))
        #expect(rig.store.attempt?.sells == kept.sells)
        #expect(rig.store.attempt?.authorization == kept.authorization)
    }

    @Test("This device's own unfunded send blocks a different amount until the server drops it")
    func ownPendingSend_differentAmount_isBlockedUntilCleared() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let own = try keepSend(in: rig, mayLand: false)
        rig.transport.serverStates[own.swapID] = .created
        rig.transport.pending = [own]
        let smaller = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly, 5_000_000)

        await rig.submit(smaller)
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .failed(.pendingElsewhere))
        #expect(rig.store.attempt?.send?.ids.swap == own.swapID)

        rig.transport.serverStates[own.swapID] = .cancelled
        rig.transport.pending = []
        await rig.submit(smaller)
        #expect(rig.transport.moneyCalls == ["send"])
        #expect(rig.transport.sends.map(\.amountMicros) == [5_000_000])
        #expect(rig.transport.sends.first?.swapID != own.swapID)
    }

    // MARK: Clearing

    @Test("A cleared list sends nothing by itself, and one new swipe then sends once under its own id")
    func cleared_waitsForNewSwipe_thenSendsOnce() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let other = foreign()
        rig.transport.pending = [other]
        let plan = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)
        await rig.submit(plan)

        rig.transport.pending = []
        await readBack(rig)
        let next = relaunched(rig)
        await readBack(next)
        #expect(rig.transport.events == ["pending"])
        #expect(next.transport.events.isEmpty)

        await next.submit(plan)

        #expect(next.transport.events == ["pending", "refresh", "pending", "send", "wait"])
        #expect(next.transport.sends.count == 1)
        #expect(next.transport.sends.first?.swapID != other.swapID)
        #expect(next.transport.sends.first?.fundingIntentID != other.fundingIntentID)
        #expect(next.succeeded)
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    // MARK: Signing out

    @Test("Signing out while the pending list is awaited sends nothing", arguments: [false, true])
    func stop_whileListing_sendsNothing(beforeSend: Bool) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], callTimeout: .seconds(60))
        let transport = rig.transport
        transport.holdRefresh = beforeSend
        transport.holdPending = !beforeSend
        let plan = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)
        let running = Task { await rig.submit(plan) }
        if beforeSend {
            try await WithdrawRig.until { transport.heldRefresh != nil }
            transport.holdPending = true
            transport.heldRefresh?.resume()
        }
        try await WithdrawRig.until { transport.heldPending != nil }

        rig.coordinator.stop()
        try await WithdrawRig.until { !rig.store.isBusy }
        transport.heldPending?.resume()
        await running.value
        await rig.submit(plan)
        await readBack(rig)

        #expect(transport.events == (beforeSend ? ["pending", "refresh", "pending"] : ["pending"]))
        #expect(rig.store.attempt?.send == nil)
        #expect(transport.reports.isEmpty)
        #expect(transport.tracked.isEmpty)
    }

    // MARK: Status reads

    @Test("Check Status and coming back read both the pending list and the swap, and send nothing")
    func statusReads_readBoth() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.waitAnswer = .unknown
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))
        let ran = rig.transport.events.count
        let swapID = try #require(rig.store.attempt?.send?.ids.swap)

        await rig.coordinator.checkStatus()
        await rig.coordinator.resume()

        #expect(Array(rig.transport.events.dropFirst(ran)) == ["pending", "state", "pending", "state"])
        #expect(rig.transport.stateReads.allSatisfy { $0 == swapID })
        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.transport.moneyCalls == ["send"])
    }

    @Test("A send only the pending list knows is under way is not called failed", arguments: [SwapState.funding, .funded, .submitting])
    func status_listedInFlight_staysProcessing(state: SwapState) async throws {
        let before = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        before.transport.pending = [try keepSend(in: before, mayLand: false, state: state)]
        let rig = relaunched(before)

        await rig.coordinator.reconcile()

        #expect(rig.transport.events == ["pending", "state"])
        #expect(rig.coordinator.blocksRepeat)
        #expect(rig.transport.tracked.isEmpty)
    }

    @Test("A send is not called failed while the pending list can't be read, but a final answer stands")
    func status_listUnavailable_waitsForFinalAnswer() async throws {
        let before = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let own = try keepSend(in: before, mayLand: false)
        before.transport.pendingError = ListUnavailable()
        let rig = relaunched(before)

        await rig.coordinator.reconcile()
        #expect(rig.coordinator.blocksRepeat)
        #expect(rig.transport.tracked.isEmpty)

        rig.transport.serverStates[own.swapID] = .finalized
        await rig.coordinator.reconcile()
        #expect(!rig.coordinator.blocksRepeat)
        #expect(rig.transport.tracked.map(\.successful) == [true])
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    @Test(
        "A final answer stands while the pending list still shows the swap",
        arguments: [.finalized, .failed, .cancelled] as [SwapState], [.created, .funding] as [SwapState]
    )
    func status_finalWhileListed_isSettled(final: SwapState, listed: SwapState) async throws {
        let before = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let own = try keepSend(in: before, mayLand: true, state: listed)
        before.transport.pending = [own]
        before.transport.serverStates[own.swapID] = final
        let rig = relaunched(before)

        await rig.coordinator.reconcile()

        #expect(rig.transport.events == ["pending", "state"])
        #expect(!rig.coordinator.blocksRepeat)
        #expect(rig.transport.tracked.map(\.successful) == [final == .finalized])
    }

    @Test("Another device's listed withdrawal says nothing about this one's status")
    func status_foreignListed_isIgnored() async throws {
        let before = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        _ = try keepSend(in: before, mayLand: false)
        before.transport.pending = [foreign(state: .funding)]
        let rig = relaunched(before)

        await rig.coordinator.reconcile()

        #expect(!rig.coordinator.blocksRepeat, "No call was made under its id, and nothing lists it")
        #expect(rig.transport.tracked.map(\.successful) == [false])
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    @Test("A send that may have landed stays unsettled when neither read knows it")
    func status_absentFromBoth_staysProcessing() async throws {
        let before = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        _ = try keepSend(in: before, mayLand: true)
        let rig = relaunched(before)

        await rig.coordinator.reconcile()

        #expect(rig.transport.events == ["pending", "state"])
        #expect(rig.coordinator.blocksRepeat)
        #expect(rig.transport.tracked.isEmpty)
    }
}
