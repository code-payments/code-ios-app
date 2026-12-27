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
        #expect(rig.keep(kept))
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
        #expect(rig.keep(kept))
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

    // MARK: A swipe the second read stopped

    /// What a withdrawal over `funds` is swiped on: a Dollars send, or a sale first.
    enum Spend: CaseIterable, Sendable, CustomTestStringConvertible {
        case dollars, mixed

        var testDescription: String {
            switch self {
            case .dollars: "Dollars"
            case .mixed: "mixed"
            }
        }

        var funds: [WithdrawEntryFunds] {
            switch self {
            case .dollars: [WithdrawFunds.dollarsOnly]
            case .mixed: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered]
            }
        }

        var plan: WithdrawPricedPlan {
            get throws { try WithdrawFunds.plan(funds[0]) }
        }

        var moneyCalls: [String] {
            switch self {
            case .dollars: ["send"]
            case .mixed: ["sell jeffy", "send"]
            }
        }
    }

    /// What stops a swipe at a pending read.
    enum Blocker: CaseIterable, Sendable, CustomTestStringConvertible {
        case unreadable, listed

        var testDescription: String {
            switch self {
            case .unreadable: "an unreadable entry"
            case .listed: "a listed withdrawal"
            }
        }

        var route: WithdrawFailureRoute { .pendingElsewhere }
    }

    private func block(_ transport: FakeWithdrawTransport, by blocker: Blocker?) {
        transport.pendingUnreadable = blocker == .unreadable
        transport.pending = blocker == .listed ? [foreign()] : []
    }

    /// A rig whose first swipe passed the first pending read and was stopped by `blocker` at the second,
    /// which comes after the attempt's ids are kept and before any call that moves money.
    private func stoppedAtSecondRead(_ spend: Spend, by blocker: Blocker) async throws -> (rig: WithdrawRig, kept: WithdrawSubmissionStore.Attempt) {
        let rig = WithdrawRig(funds: spend.funds)
        rig.transport.pendingSequence = [[]]
        block(rig.transport, by: blocker)

        await rig.submit(try spend.plan)

        #expect(rig.transport.events == ["pending", "refresh", "pending"])
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .failed(blocker.route))
        #expect(!rig.coordinator.blocksRepeat)
        return (rig, try #require(rig.store.attempt))
    }

    @Test(
        "Once the block clears, a swipe after one the second read stopped goes through under new ids",
        arguments: Spend.allCases, [.unreadable, .listed] as [Blocker]
    )
    func stoppedAtSecondRead_blockClears_sendsUnderNewIds(spend: Spend, blocker: Blocker) async throws {
        let (rig, kept) = try await stoppedAtSecondRead(spend, by: blocker)
        // Meets the block once more first, as a user who swipes again would.
        await rig.submit(try spend.plan)
        #expect(rig.coordinator.state == .failed(blocker.route))
        #expect(!rig.coordinator.blocksRepeat)

        block(rig.transport, by: nil)
        rig.transport.pendingSequence = []
        rig.transport.funds = spend.funds
        await rig.submit(try spend.plan)

        #expect(rig.transport.moneyCalls == spend.moneyCalls)
        #expect(rig.succeeded)
        #expect(rig.store.attempt == nil)
        let oldSwaps = Set(kept.sells.compactMap(\.ids.swap))
        #expect(Set(rig.transport.sells.map(\.swapID)).isDisjoint(with: oldSwaps))
    }

    /// What a record that can't show no call was made keeps blocking, as it does without this: the swipe
    /// after the second read stopped is held at 4.2, the record stays as it was, and nothing is sold or sent.
    @Test("A record that may have moved money is never ignored or replaced", arguments: [
        "a sell that may land", "a sell that may land, marked failed", "a send with ids", "a send that may land",
        "an untagged record", "a record not marked failed", "a record with no failure kept", "an earlier conversion",
        "a finished sell", "an unknown tag", "a tagged record without the amount entered",
        "a sell with no call recorded",
    ])
    func stoppedAtSecondRead_recordMayHaveMovedMoney_keepsBlocking(damage: String) async throws {
        let (rig, kept) = try await stoppedAtSecondRead(.mixed, by: .unreadable)
        var record = kept
        switch damage {
        case "a sell that may land":
            record.sells[0].mayLand = true
            record.failed = false
        case "a sell that may land, marked failed":
            // `failed` stays true, so only the sell's own flag says it may land.
            record.sells[0].mayLand = true
        case "an earlier conversion":
            var finished = record.sells[0]
            finished.finalizedAt = rig.wall.date
            record.earlier = .init(
                approved: .init(currency: record.currency, amountMicros: record.amountMicros, amountQuarks: record.authorization.amountQuarks),
                sells: [finished]
            )
        case "a finished sell":
            // Not landed and marked failed, so only the sell reading back finalized says it moved money.
            record.sells[0].finalizedAt = rig.wall.date
        case "an unknown tag":
            record.authorization.terms = "unknown_tag"
        case "a tagged record without the amount entered":
            record.authorization.enteredQuarks = nil
        case "a sell with no call recorded":
            // A record written before `called` existed: it proves nothing, so it keeps blocking.
            record.sells[0].called = nil
        case "a send with ids":
            record.send = .init(ids: .generate(), mayLand: false)
        case "a send that may land":
            record.send = .init(ids: .generate(), mayLand: true)
            record.failed = false
        case "an untagged record":
            record.authorization.terms = nil
        case "a record not marked failed":
            record.failed = false
        default:
            record.failed = nil
        }
        try #require(rig.store.save(record))
        let reads = rig.transport.events.count

        await rig.submit(try Spend.mixed.plan)

        // It reads the list and goes no further; a finished sell without its signed fee stops before the read.
        let events = Array(rig.transport.events.dropFirst(reads))
        #expect(events == ["pending"] || (damage == "a finished sell" && events.isEmpty), "events: \(events)")
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.store.attempt == record, "The record stays exactly as it was")
    }

    /// A sell the server accepted and the funding was refused for: its swap sits in CREATED, listed
    /// without a destination. The refusal restores `mayLand`, but `called` stays true.
    private func refusedSell(by error: Error = ErrorSwap.fundingIntent(.denied([], messages: []))) async throws
        -> (rig: WithdrawRig, kept: WithdrawSubmissionStore.Attempt, swap: PendingWithdrawSwap)
    {
        let rig = WithdrawRig(funds: Spend.mixed.funds)
        rig.transport.sellErrors[WithdrawFunds.jeffy] = error
        await rig.submit(try Spend.mixed.plan)

        let kept = try #require(rig.store.attempt)
        let ids = try #require(kept.sells.first?.ids)
        let swapID = try #require(ids.swap)
        try #require(rig.transport.moneyCalls == ["sell jeffy"])
        try #require(kept.sells.first?.mayLand == false, "A refused call restores mayLand")
        try #require(kept.sells.first?.called == true, "A refused call stays recorded as made")
        try #require(!kept.provesNoCallMade)
        // The server holds the swap the refused funding never moved.
        rig.transport.serverStates[swapID] = .created
        let swap = PendingWithdrawSwap(
            swapID: swapID,
            state: .created,
            fundingIntentID: try #require(ids.fundingIntent),
            fromMint: try PublicKey(base58: WithdrawFunds.jeffy),
            toMint: .usdf,
            destinationOwner: nil,
            amountQuarks: kept.sells[0].quarks,
            feeQuarks: 0
        )
        return (rig, kept, swap)
    }

    @Test("A sell refused after its swap was created, and funded from elsewhere since, is waited for, then sent, never sold again")
    func refusedSell_fundedElsewhere_isNotSoldAgain() async throws {
        let (rig, _, swap) = try await refusedSell()
        // The swap is funding now, whoever funded it.
        rig.transport.serverStates[swap.swapID] = .funding
        rig.transport.pending = [PendingWithdrawSwap(
            swapID: swap.swapID, state: .funding, fundingIntentID: swap.fundingIntentID, fromMint: swap.fromMint,
            toMint: swap.toMint, destinationOwner: nil, amountQuarks: swap.amountQuarks, feeQuarks: 0
        )]
        rig.transport.funds = Spend.mixed.funds

        await rig.submit(try Spend.mixed.plan)

        #expect(rig.transport.sells.count == 1, "events: \(rig.transport.events)")
        #expect(rig.transport.funded.isEmpty)
        #expect(rig.transport.moneyCalls == ["sell jeffy", "send"], "The sale is waited for, then the send follows")
    }

    @Test("A sell refused after its swap was created, with the pending list unreadable at the next swipe, shows the pending dialog and keeps the record")
    func refusedSell_listUnreadable_showsPendingDialog() async throws {
        let (rig, kept, _) = try await refusedSell()
        rig.transport.pendingUnreadable = true

        await rig.submit(try Spend.mixed.plan)

        #expect(rig.coordinator.state == .failed(.pendingElsewhere), "events: \(rig.transport.events)")
        #expect(rig.transport.moneyCalls == ["sell jeffy"])
        #expect(rig.transport.sells.count == 1)
        #expect(rig.store.attempt == kept, "The record stays exactly as it was")
        #expect(!rig.coordinator.blocksRepeat)
    }

    // MARK: A refused sell and a new review (M1)

    /// A review opened after the refused sell's attempt was kept, for `amountMicros` over `funds`.
    private func submitNewReview(
        _ rig: WithdrawRig,
        over funds: WithdrawEntryFunds = WithdrawFunds.mixed,
        _ amountMicros: Int64
    ) async throws {
        await rig.submitReviewedAfterKept(try WithdrawFunds.plan(funds, amountMicros))
    }

    /// What a swipe that must not fund the kept swap leaves: the pending dialog, no money call but
    /// the refused sell, and the record exactly as it was.
    /// `calls` is what this rig's own transport saw: the refused sell, unless the rig is a relaunch of it.
    private func expectHeldPending(
        _ rig: WithdrawRig,
        kept: WithdrawSubmissionStore.Attempt,
        calls: [String] = ["sell jeffy"],
        route: WithdrawFailureRoute = .pendingElsewhere
    ) {
        #expect(rig.coordinator.state == .failed(route), "events: \(rig.transport.events), state: \(rig.coordinator.state)")
        #expect(rig.transport.moneyCalls == calls, "Nothing is sold, funded or sent: \(rig.transport.moneyCalls)")
        #expect(rig.transport.sells.count == calls.count)
        #expect(rig.transport.funded.isEmpty, "The kept swap is not funded for another review")
        #expect(rig.store.attempt == kept, "The record stays exactly as it was")
        #expect(!rig.coordinator.blocksRepeat)
    }

    @Test("The review that made the refused sell, swiped again, funds the swap once under its kept ids")
    func refusedSell_sameReview_fundsKeptSwapOnce() async throws {
        let (rig, kept, swap) = try await refusedSell()
        rig.transport.pending = [swap]
        rig.transport.funds = Spend.mixed.funds

        await rig.submit(try Spend.mixed.plan)

        #expect(rig.transport.sells.count == 1, "events: \(rig.transport.events)")
        #expect(rig.transport.funded.map(\.swapID) == [swap.swapID])
        #expect(rig.transport.funded.map(\.fundingIntentID) == [kept.sells[0].ids.fundingIntent])
    }

    @Test("A requote after the refusal makes a new review: its swipe does not fund the swap while it is CREATED")
    func refusedSell_tryAgainThenSwipe_isHeldPending() async throws {
        let (rig, kept, swap) = try await refusedSell()
        rig.transport.pending = [swap]
        rig.transport.funds = Spend.mixed.funds
        let coordinator = rig.coordinator
        let model = WithdrawReviewModel(
            amountMicros: 10_000_000,
            address: WithdrawFunds.destination,
            funds: WithdrawFunds.mixed,
            onSubmit: { terms, address in await coordinator.submit(terms: terms, address: address) }
        )

        await model.requote { WithdrawFunds.mixed }
        try await model.commitSwipe(arm: model.swipeArm)

        expectHeldPending(rig, kept: kept)
    }

    @Test("A new review's swipe, once the refused sell's swap finalized elsewhere, never sells or funds again")
    func refusedSell_swapFinalizedLate_newReviewIsNotSoldAgain() async throws {
        let (rig, _, swap) = try await refusedSell()
        rig.transport.serverStates[swap.swapID] = .finalized
        rig.transport.pending = []
        rig.transport.funds = Spend.mixed.funds

        try await submitNewReview(rig, 10_000_000)

        #expect(rig.transport.sells.count == 1, "events: \(rig.transport.events), state: \(rig.coordinator.state)")
        #expect(rig.transport.funded.isEmpty)
        #expect(rig.transport.moneyCalls == ["sell jeffy"], "Another review sends nothing: \(rig.transport.moneyCalls)")
        #expect(rig.coordinator.state == .failed(.balanceChanged))
        #expect(rig.store.attempt == nil)
    }

    @Test("A new review's swipe after a sale finished and the next one's swap is left CREATED is held at 4.3d, not funded, sold or sent")
    func twoSales_secondCreated_newReviewIsHeldPartial() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.twoSells, WithdrawFunds.speckDelivered])
        rig.transport.sellErrors[WithdrawFunds.jeffy] = ErrorSwap.fundingIntent(.denied([], messages: []))
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.twoSells))

        let kept = try #require(rig.store.attempt)
        try #require(rig.transport.moneyCalls == ["sell speck", "sell jeffy"], "events: \(rig.transport.events)")
        try #require(kept.sells.map(\.completed) == [true, false])
        let jeffy = kept.sells[1]
        let swapID = try #require(jeffy.ids.swap)
        rig.transport.serverStates[swapID] = .created
        rig.transport.pending = [PendingWithdrawSwap(
            swapID: swapID, state: .created, fundingIntentID: jeffy.ids.fundingIntent, fromMint: try PublicKey(base58: WithdrawFunds.jeffy),
            toMint: .usdf, destinationOwner: nil, amountQuarks: jeffy.quarks, feeQuarks: 0
        )]
        rig.transport.funds = [WithdrawFunds.speckDelivered]

        try await submitNewReview(rig, over: WithdrawFunds.speckDelivered, 12_000_000)

        expectHeldPending(rig, kept: kept, calls: ["sell speck", "sell jeffy"], route: .partiallyConverted)
    }

    @Test("A new review swiped while a sale may still land is waited for at 4.2, never funded, sold or sent")
    func keptSaleMayLand_newReviewIsHeldUnknown() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        let own = try keepCreatedSell(in: rig, mayLand: true)
        rig.transport.pending = [own]
        let kept = try #require(rig.store.attempt)

        try await submitNewReview(rig, 12_000_000)

        #expect(rig.coordinator.state == .stillProcessing, "events: \(rig.transport.events), state: \(rig.coordinator.state)")
        #expect(rig.transport.moneyCalls.isEmpty, "calls: \(rig.transport.moneyCalls)")
        #expect(rig.transport.funded.isEmpty)
        #expect(rig.store.attempt == kept, "The record stays exactly as it was")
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
        #expect(rig.store.sales().count == moneyCalls.count)
        #expect(rig.store.attempt?.send == nil)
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

        await rig.submit(plan)
        #expect(rig.transport.moneyCalls == ["fund"])
        #expect(rig.transport.funded.map(\.swapID) == [own.swapID])
        #expect(rig.transport.funded.map(\.fundingIntentID) == [try #require(own.fundingIntentID)])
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

        await rig.submitReviewedAfterKept(smaller)
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .failed(.pendingElsewhere))
        #expect(rig.store.attempt?.send?.ids.swap == own.swapID)

        rig.transport.serverStates[own.swapID] = .cancelled
        rig.transport.pending = []
        await rig.submitReviewedAfterKept(smaller)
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
}
