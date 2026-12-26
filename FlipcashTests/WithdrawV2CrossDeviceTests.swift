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
        case unreadable, listed, listUnavailable

        var testDescription: String {
            switch self {
            case .unreadable: "an unreadable entry"
            case .listed: "a listed withdrawal"
            case .listUnavailable: "a list that fails"
            }
        }

        /// Where a swipe blocked by this ends: the pending-transaction dialog, or a retry.
        var route: WithdrawFailureRoute {
            switch self {
            case .unreadable, .listed: .pendingElsewhere
            case .listUnavailable: .swipeAgain
            }
        }
    }

    /// The block a swipe meets at the second read, and the one it meets when swiped again.
    struct Blocks: Sendable, CustomTestStringConvertible {
        let first: Blocker
        let second: Blocker

        var testDescription: String { "\(first.testDescription), then \(second.testDescription)" }

        static let all = [Blocker.unreadable, .listed].flatMap { first in Blocker.allCases.map { Blocks(first: first, second: $0) } }
    }

    /// A relaunch after the second read stopped a swipe, with the block still there or gone.
    struct Relaunch: Sendable, CustomTestStringConvertible {
        let blocker: Blocker
        let cleared: Bool

        var testDescription: String { "\(blocker.testDescription), \(cleared ? "cleared" : "still there")" }

        static let all = [Blocker.unreadable, .listed].flatMap { blocker in [false, true].map { Relaunch(blocker: blocker, cleared: $0) } }
    }

    private func block(_ transport: FakeWithdrawTransport, by blocker: Blocker?) {
        transport.pendingUnreadable = blocker == .unreadable
        transport.pendingError = blocker == .listUnavailable ? ListUnavailable() : nil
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
        "A swipe after one the second read stopped meets the same block again and sells and sends nothing",
        arguments: Spend.allCases, Blocks.all
    )
    func stoppedAtSecondRead_swipeAgain_isBlockedAgain(spend: Spend, blocks: Blocks) async throws {
        let (first, second) = (blocks.first, blocks.second)
        let (rig, kept) = try await stoppedAtSecondRead(spend, by: first)
        let reads = rig.transport.events.count
        block(rig.transport, by: second)
        rig.transport.pendingSequence = []

        await rig.submit(try spend.plan)

        #expect(Array(rig.transport.events.dropFirst(reads)) == ["pending"])
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .failed(second.route), "Not 4.2: no call was ever made")
        #expect(!rig.coordinator.blocksRepeat)
        #expect(rig.store.attempt?.id == kept.id, "The record is kept, not dropped or replaced")
        #expect(rig.store.attempt?.send == nil)
        #expect(rig.store.attempt?.sells.contains(where: \.mayLand) != true)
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

    @Test(
        "A relaunch after a swipe the second read stopped makes no call until a fresh swipe",
        arguments: Spend.allCases, Relaunch.all
    )
    func stoppedAtSecondRead_relaunch_makesNoCallUntilSwipe(spend: Spend, relaunch: Relaunch) async throws {
        let (blocker, cleared) = (relaunch.blocker, relaunch.cleared)
        let (rig, kept) = try await stoppedAtSecondRead(spend, by: blocker)
        let next = relaunched(rig)
        next.transport.funds = spend.funds
        if cleared { block(next.transport, by: nil) }

        await readBack(next)

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(next.transport.moneyCalls.isEmpty, "events: \(next.transport.events)")
        #expect(!next.coordinator.blocksRepeat)
        #expect(next.store.attempt?.id == kept.id)

        await next.submit(try spend.plan)

        if cleared {
            #expect(next.transport.moneyCalls == spend.moneyCalls)
            #expect(next.succeeded)
        } else {
            #expect(next.transport.moneyCalls.isEmpty)
            #expect(next.coordinator.state == .failed(.pendingElsewhere), "Not 4.2: no call was ever made")
            #expect(!next.coordinator.blocksRepeat)
        }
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

    @Test("A record that can't be decoded keeps blocking and stays as it is")
    func stoppedAtSecondRead_recordUndecodable_keepsBlocking() async throws {
        let (rig, _) = try await stoppedAtSecondRead(.mixed, by: .unreadable)
        let key = "withdrawV2.attempt.\(rig.userID.uuidString)"
        let garbage = Data("not a record".utf8)
        rig.defaults.set(garbage, forKey: key)
        let reads = rig.transport.events.count

        await rig.submit(try Spend.mixed.plan)

        #expect(rig.transport.events.count == reads)
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.defaults.data(forKey: key) == garbage)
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

    @Test("A sell refused after its swap was created, and still listed, is funded under its kept ids, not sold again")
    func refusedSell_listedCreated_isFundedOnce() async throws {
        let (rig, kept, swap) = try await refusedSell()
        rig.transport.pending = [swap]
        rig.transport.funds = Spend.mixed.funds

        await rig.submit(try Spend.mixed.plan)

        #expect(rig.transport.sells.count == 1, "Only the refused sell: the same tokens are not sold under new ids")
        #expect(rig.transport.funded.map(\.swapID) == [swap.swapID], "events: \(rig.transport.events)")
        #expect(rig.transport.funded.map(\.fundingIntentID) == [kept.sells[0].ids.fundingIntent])
        #expect(rig.coordinator.state != .stillProcessing, "A normal retry or the pending dialog, never a stuck 4.2")
        #expect(!rig.coordinator.blocksRepeat)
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

    /// A review opened after the refused sell's attempt was kept, for `amountMicros` over `funds`: it
    /// carries the note the kept attempt gives (B10), so a swipe on it is a swipe on a new review.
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

    @Test("A new review for a different amount, swiped while the refused sell's swap is still CREATED, does not fund that swap")
    func refusedSell_newReviewOtherAmount_isHeldPending() async throws {
        let (rig, kept, swap) = try await refusedSell()
        rig.transport.pending = [swap]
        rig.transport.funds = Spend.mixed.funds

        try await submitNewReview(rig, 12_000_000)

        expectHeldPending(rig, kept: kept)
    }

    @Test("A new review for another wallet, swiped while the refused sell's swap is still CREATED, does not fund that swap")
    func refusedSell_newReviewOtherWallet_isHeldPending() async throws {
        let (rig, kept, swap) = try await refusedSell()
        rig.transport.pending = [swap]
        rig.transport.funds = Spend.mixed.funds
        // The balances still read as the review's, so only the terms the swipe carries differ.
        var terms = try #require(WithdrawFunds.dollarsOnly.reviewedTerms(plan: try Spend.mixed.plan))
        terms.noted = rig.store.attempt?.interruptedNote
        let elsewhere = try #require(PublicKey.generate())

        await rig.coordinator.submit(terms: terms, address: elsewhere)

        expectHeldPending(rig, kept: kept)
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

    @Test("A swipe on the untouched review, again, funds the kept swap under the kept ids, whatever older attempt its note names")
    func refusedSell_untouchedReviewSwipedAgain_fundsKeptSwap() async throws {
        let (rig, kept, swap) = try await refusedSell()
        rig.transport.pending = [swap]
        rig.transport.funds = Spend.mixed.funds
        // The review was opened over an earlier attempt, never over the refused one.
        var terms = try #require(WithdrawFunds.dollarsOnly.reviewedTerms(plan: try Spend.mixed.plan))
        terms.noted = WithdrawInterruptedSwipe.Noted(attemptID: UUID().uuidString, sales: [])

        await rig.submit(terms: terms)

        #expect(rig.transport.sells.count == 1, "events: \(rig.transport.events)")
        #expect(rig.transport.funded.map(\.swapID) == [swap.swapID])
        #expect(rig.transport.funded.map(\.fundingIntentID) == [kept.sells[0].ids.fundingIntent])
    }

    @Test("A review with no note, for a smaller quantity than the refused sell, does not fund that swap")
    func refusedSell_noNoteSmallerQuantity_isHeldPending() async throws {
        let (rig, kept, swap) = try await refusedSell()
        rig.transport.pending = [swap]
        // Nothing but the amount differs, and a $9.00 review sells less Jeffy than the kept sell holds.
        let smaller = try WithdrawFunds.plan(WithdrawFunds.mixed, 9_000_000)
        let sold = try #require(smaller.legs.first { $0.source == WithdrawFunds.jeffy }).tokenQuarks
        try #require(sold < kept.sells[0].quarks)
        rig.transport.funds = Spend.mixed.funds

        await rig.submit(smaller)

        expectHeldPending(rig, kept: kept)
    }

    @Test("A new review swiped after a relaunch does not fund the refused sell's swap either")
    func refusedSell_newReviewAfterRelaunch_isHeldPending() async throws {
        let (first, kept, swap) = try await refusedSell()
        first.transport.pending = [swap]
        let rig = relaunched(first)
        rig.transport.funds = Spend.mixed.funds
        try #require(rig.store.attempt == kept, "The record survives the restart")

        try await submitNewReview(rig, 12_000_000)

        expectHeldPending(rig, kept: kept, calls: [])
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
            keptNote: { coordinator.keptNote },
            onSubmit: { terms, address in await coordinator.submit(terms: terms, address: address) }
        )

        await model.requote { WithdrawFunds.mixed }
        try await model.commitSwipe(arm: model.swipeArm)

        expectHeldPending(rig, kept: kept)
    }

    @Test("A new review's swipe goes on to one new sale and the send once the refused sell's swap was cancelled")
    func refusedSell_swapCancelled_newReviewSellsOnce() async throws {
        let (rig, kept, swap) = try await refusedSell()
        rig.transport.serverStates[swap.swapID] = .cancelled
        rig.transport.pending = []
        rig.transport.funds = Spend.mixed.funds

        try await submitNewReview(rig, 10_000_000)

        #expect(rig.transport.sells.count == 2, "The kept sale plus exactly one new one; events: \(rig.transport.events)")
        #expect(rig.transport.sells.last?.swapID != kept.sells[0].ids.swap)
        #expect(rig.transport.funded.isEmpty, "The cancelled swap is never funded")
        #expect(rig.transport.moneyCalls == ["sell jeffy", "sell jeffy", "send"], "calls: \(rig.transport.moneyCalls)")
    }

    @Test("A new review's swipe goes on to one new sale and the send once the refused sell's swap failed")
    func refusedSell_swapFailed_newReviewSellsOnce() async throws {
        let (rig, kept, swap) = try await refusedSell()
        rig.transport.serverStates[swap.swapID] = .failed
        rig.transport.pending = []
        rig.transport.funds = Spend.mixed.funds

        try await submitNewReview(rig, 10_000_000)

        #expect(rig.transport.sells.count == 2, "The kept sale plus exactly one new one; events: \(rig.transport.events)")
        #expect(rig.transport.sells.last?.swapID != kept.sells[0].ids.swap)
        #expect(rig.transport.funded.isEmpty, "The failed swap is never funded")
        #expect(rig.transport.moneyCalls == ["sell jeffy", "sell jeffy", "send"], "calls: \(rig.transport.moneyCalls)")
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
        #expect(rig.transport.moneyCalls == ["sell jeffy", "send"], "The sale is learned finished, then the send follows: \(rig.transport.moneyCalls)")
        #expect(rig.succeeded, "state: \(rig.coordinator.state)")
        #expect(rig.store.attempt == nil, "A sent withdrawal keeps no record: \(String(describing: rig.store.attempt))")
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

    @Test("A review with no note, for the same or a larger sale to another wallet, does not fund the refused sell's swap")
    func refusedSell_noNoteOtherWallet_isHeldPending() async throws {
        let (rig, kept, swap) = try await refusedSell()
        rig.transport.pending = [swap]
        rig.transport.funds = Spend.mixed.funds
        // The same plan the sale was made for: only the wallet differs, and nothing names the attempt.
        let terms = try #require(WithdrawFunds.dollarsOnly.reviewedTerms(plan: try Spend.mixed.plan))
        try #require(terms.noted == nil)
        let elsewhere = try #require(PublicKey.generate())

        await rig.coordinator.submit(terms: terms, address: elsewhere)

        expectHeldPending(rig, kept: kept)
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

    @Test("A review refreshed after the refusal is a new review: its swipe does not fund the swap while it is CREATED (current rule)")
    func refusedSell_refreshThenSwipe_isHeldPending() async throws {
        let (rig, kept, swap) = try await refusedSell()
        rig.transport.pending = [swap]
        rig.transport.funds = Spend.mixed.funds
        let coordinator = rig.coordinator
        // Opened before the refusal, so it carried no note.
        let model = WithdrawReviewModel(
            amountMicros: 10_000_000,
            address: WithdrawFunds.destination,
            funds: WithdrawFunds.mixed,
            keptNote: { coordinator.keptNote },
            onSubmit: { terms, address in await coordinator.submit(terms: terms, address: address) }
        )

        await model.refresh { WithdrawFunds.mixed }
        try await model.commitSwipe(arm: model.swipeArm)

        expectHeldPending(rig, kept: kept)
    }

    @Test("A record written without `called` still decodes, keeps its other fields, and never proves no call was made")
    func recordWithoutCalled_decodesAndProvesNothing() async throws {
        let (rig, kept) = try await stoppedAtSecondRead(.mixed, by: .unreadable)
        try #require(kept.provesNoCallMade)
        // The stored shape before `called` (b6f32815e and 4928b6dd4 wrote the same one): the key is absent.
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(kept)) as? [String: Any])
        let sells = try #require(object["sells"] as? [[String: Any]])
        object["sells"] = sells.map { $0.filter { $0.key != "called" } }
        let key = "withdrawV2.attempt.\(rig.userID.uuidString)"
        rig.defaults.set(try JSONSerialization.data(withJSONObject: object), forKey: key)

        let decoded = try #require(rig.store.attempt, "The record on the phone stays readable")
        var expected = kept
        expected.sells[0].called = nil
        #expect(decoded == expected)
        #expect(!decoded.provesNoCallMade)
        #expect(!rig.store.isUnreadable)
    }

    @Test("A swipe whose first sale finished and whose retry was blocked before its first call still carries that sale")
    func twoSales_blockedRetry_stillCarriesFirstSale() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.twoSells, WithdrawFunds.twoDelivered])
        rig.transport.pendingSequence = [[], []]
        rig.transport.pending = [foreign()]
        let plan = try WithdrawFunds.plan(WithdrawFunds.twoSells)

        // Speck sells and finishes, then the list shows a withdrawal before Jeffy.
        await rig.submit(plan)
        try #require(rig.transport.moneyCalls == ["sell speck"])
        let first = try #require(rig.store.attempt)
        try #require(first.completedSells.map(\.source) == [WithdrawFunds.speck])

        // The retry is blocked at its own read, before any call: its record holds the first sale as
        // earlier and has no sell started.
        rig.transport.funds = [WithdrawFunds.speckDelivered]
        rig.transport.pending = []
        rig.transport.pendingSequence = [[], []]
        block(rig.transport, by: .listed)
        await rig.submit(plan)
        let second = try #require(rig.store.attempt)
        try #require(rig.transport.moneyCalls == ["sell speck"], "events: \(rig.transport.events)")
        try #require(second.earlier != nil || second.completedSells.count == 1)

        // Once the list reads, the swipe goes on from the sale already made, never selling Speck again.
        block(rig.transport, by: nil)
        rig.transport.pendingSequence = []
        rig.transport.funds = [WithdrawFunds.speckDelivered, WithdrawFunds.twoDelivered]
        await rig.submit(plan)

        #expect(rig.transport.sells.filter { $0.source == WithdrawFunds.speck }.count == 1, "events: \(rig.transport.events)")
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
