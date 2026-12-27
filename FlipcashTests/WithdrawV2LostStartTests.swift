//
//  WithdrawV2LostStartTests.swift
//  FlipcashTests
//

import Foundation
import GRPCCore
import Testing
import FlipcashCore
@testable import Flipcash

/// A withdrawal whose StartSwap may never have reached the server: when its kept record is let go of, and
/// that nothing let go of is ever paid. The store, the gate and the coordinator are the real ones.
@MainActor
@Suite("Withdraw v2 lost start")
struct WithdrawV2LostStartTests {

    /// The call whose start is lost, by the funds of the withdrawal that makes it.
    enum Step: CaseIterable, Sendable {
        case send, sendAfterSale, firstSale, secondSale

        @MainActor var funds: [WithdrawEntryFunds] {
            switch self {
            case .send: [WithdrawFunds.dollarsOnly]
            case .sendAfterSale: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered]
            case .firstSale: [WithdrawFunds.mixed]
            case .secondSale: [WithdrawFunds.twoSells, WithdrawFunds.speckDelivered]
            }
        }

        var route: WithdrawFailureRoute {
            switch self {
            case .send, .firstSale: .couldNotComplete
            case .sendAfterSale, .secondSale: .partiallyConverted
            }
        }

        var isSend: Bool { self == .send || self == .sendAfterSale }
        var completedSales: Int { self == .sendAfterSale || self == .secondSale ? 1 : 0 }
    }

    /// Where the app decides what to do with a kept record.
    enum Place: CaseIterable, Sendable { case entryPoint, swipe }

    /// What one swap's leg keeps.
    private struct Leg: Equatable {
        let ids: WithdrawSubmissionStore.KeptIDs
        let fundingMaySign: Bool?
        let released: Bool?
    }

    private static let lostCall = ErrorSwap.grpcStatus(RPCError(code: .unavailable, message: ""))

    private func key(_ userID: UserID) -> String { "withdrawV2.attempt.\(userID.uuidString)" }

    private func isolatedDefaults() throws -> FaultyDefaults {
        try #require(FaultyDefaults(suiteName: "WithdrawV2LostStartTests.\(UUID().uuidString)"))
    }

    /// The leg of `attempt` that is still waited on.
    private func waiting(_ attempt: WithdrawSubmissionStore.Attempt?) throws -> Leg {
        let attempt = try #require(attempt)
        if let send = attempt.send { return Leg(ids: send.ids, fundingMaySign: send.fundingMaySign, released: send.released) }
        let sell = try #require(attempt.sells.first { !$0.completed && $0.mayLand })
        return Leg(ids: sell.ids, fundingMaySign: sell.fundingMaySign, released: sell.released)
    }

    private func loseStart(of step: Step, in rig: WithdrawRig) {
        if step.isSend {
            rig.transport.sendError = Self.lostCall
        } else {
            rig.transport.sellErrors[WithdrawFunds.jeffy] = Self.lostCall
        }
    }

    /// Submits the withdrawal of `step`, returning once its StartSwap is out and held, by default before
    /// the server has it.
    private func submitHoldingStart(
        _ step: Step,
        at hold: FakeWithdrawTransport.StartHold = .beforeArriving,
        in rig: WithdrawRig
    ) async throws -> Task<Void, Never> {
        let plan = try WithdrawFunds.plan(step.funds[0])
        if step.completedSales > 0 {
            rig.transport.holdNextWait = true
        } else {
            rig.transport.startHold = hold
        }
        let run = Task { await rig.submit(plan) }
        if step.completedSales > 0 {
            try await WithdrawRig.until { rig.transport.heldWait != nil }
            rig.transport.startHold = hold
            rig.transport.heldWait?.resume()
        }
        try await WithdrawRig.until { !rig.transport.heldStarts.isEmpty }
        return run
    }

    /// Submits the withdrawal of `step`, whose call fails before anything reaches the server, and whose
    /// own check can't read the server either, so its record stays kept.
    private func submitLosingStart(_ step: Step, in rig: WithdrawRig) async throws {
        loseStart(of: step, in: rig)
        rig.transport.stateError = Self.lostCall
        await rig.submit(try WithdrawFunds.plan(step.funds[0]))
        rig.transport.sendError = nil
        rig.transport.stateError = nil
        #expect(rig.coordinator.state == .stillProcessing)
        #expect(try waiting(rig.store.attempt).fundingMaySign == false)
        #expect(rig.store.attempt?.completedSells.count == step.completedSales)
    }

    /// The app launched again on what `rig` keeps, against the same server.
    private func relaunched(_ rig: WithdrawRig, funds: [WithdrawEntryFunds], defaults: UserDefaults? = nil) -> WithdrawRig {
        let next = WithdrawRig(funds: funds, sharing: rig, defaults: defaults)
        next.transport.serverStates = rig.transport.serverStates
        next.transport.pending = rig.transport.pending
        return next
    }

    /// Keeps a $10.00 send that was called and never answered, with its leg as given.
    private func keepSend(
        fundingMaySign: Bool?,
        released: Bool? = nil,
        mayLand: Bool = true,
        failed: Bool? = nil,
        in rig: WithdrawRig
    ) throws -> WithdrawSubmissionStore.Attempt {
        var kept = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, startedAt: rig.wall.date)
        kept.send = .init(ids: .generate(), mayLand: mayLand, fundingMaySign: fundingMaySign, released: released)
        kept.failed = failed
        #expect(rig.store.begin(kept, replacing: nil))
        return try #require(rig.store.attempt)
    }

    /// How the server lists the swap `kept` waits on while it waits to be funded.
    private func listed(_ kept: WithdrawSubmissionStore.Attempt) throws -> PendingWithdrawSwap {
        let ids = try waiting(kept).ids
        let sell = kept.send == nil ? kept.sells.last : nil
        return PendingWithdrawSwap(
            swapID: try #require(ids.swap),
            state: .created,
            fundingIntentID: try #require(ids.fundingIntent),
            fromMint: try sell.map { try PublicKey(base58: $0.source) } ?? .usdf,
            toMint: sell == nil ? .usdc : .usdf,
            destinationOwner: sell == nil ? WithdrawFunds.destination : nil,
            amountQuarks: sell?.quarks ?? kept.authorization.netQuarks,
            feeQuarks: sell == nil ? kept.authorization.feeQuarks : 0
        )
    }

    private func decide(at place: Place, in rig: WithdrawRig) async throws {
        switch place {
        case .entryPoint: await rig.coordinator.reconcile()
        case .swipe: await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))
        }
    }

    // MARK: - Letting go -

    @Test("A start that never reached the server is let go by Check Status, and a new swipe pays under new ids", arguments: Step.allCases)
    func lostStart_checkStatus_letsGo(step: Step) async throws {
        let rig = WithdrawRig(funds: step.funds)
        try await submitLosingStart(step, in: rig)
        let lost = try waiting(rig.store.attempt).ids
        let lostSwap = try #require(lost.swap)
        let attemptID = try #require(rig.store.attempt?.id)
        let calls = rig.transport.moneyCalls

        await rig.coordinator.checkStatus()

        #expect(rig.coordinator.state == .failed(step.route))
        #expect(rig.store.attempt == nil)
        #expect(!rig.coordinator.blocksRepeat)
        #expect(rig.transport.moneyCalls == calls, "Letting go sells and sends nothing")
        #expect(!rig.transport.signed.contains(lostSwap))
        #expect(rig.transport.tracked.map(\.successful) == [false])
        #expect(rig.store.sales().count == step.completedSales, "A finished sale stays counted")

        let funds = try #require(step.funds.last)
        rig.transport.sendLands = false
        rig.transport.sellLands = false
        await rig.submit(try WithdrawFunds.plan(funds))

        #expect(rig.transport.moneyCalls.count == calls.count + 1)
        let fresh = try #require(rig.store.attempt)
        #expect(fresh.id != attemptID)
        #expect(try waiting(fresh).ids != lost)
        #expect(try waiting(fresh).ids.fundingIntentID != lost.fundingIntentID)
        #expect(!rig.transport.signed.contains(lostSwap))
    }

    @Test("A start lost before a restart is let go at the entry point", arguments: Step.allCases)
    func lostStart_afterRelaunch_entryPointOpens(step: Step) async throws {
        let rig = WithdrawRig(funds: step.funds)
        try await submitLosingStart(step, in: rig)

        let next = relaunched(rig, funds: [try #require(step.funds.last)])
        #expect(next.coordinator.blocksRepeat)
        await next.coordinator.reconcile()

        #expect(next.store.attempt == nil)
        #expect(!next.coordinator.blocksRepeat)
        #expect(next.transport.moneyCalls.isEmpty)
        #expect(next.transport.tracked.map(\.successful) == [false])
        #expect(next.store.sales().count == step.completedSales)
    }

    @Test("A swipe over a lost start ends as a failure that needs a fresh swipe", arguments: Step.allCases)
    func lostStart_nextSwipe_endsAsFailure(step: Step) async throws {
        let rig = WithdrawRig(funds: step.funds)
        try await submitLosingStart(step, in: rig)

        let next = relaunched(rig, funds: [try #require(step.funds.last)])
        await next.submit(try WithdrawFunds.plan(step.funds[0]))

        #expect(next.coordinator.state == .failed(step.route))
        #expect(next.store.attempt == nil)
        #expect(next.transport.moneyCalls.isEmpty)
    }

    @Test("An app killed after it kept the record and before StartSwap kept an explicit false, and lets go", arguments: Step.allCases)
    func killedBeforeStart_letsGo(step: Step) async throws {
        let rig = WithdrawRig(funds: step.funds, callTimeout: .seconds(5))
        let run = try await submitHoldingStart(step, in: rig)
        // What the disk held at that moment, on a device where nothing runs any more.
        let stored = try #require(rig.defaults.data(forKey: key(rig.userID)))
        let device = WithdrawRig(funds: step.funds)
        device.defaults.set(stored, forKey: key(device.userID))
        rig.transport.startHold = nil
        rig.transport.heldStarts.first?.resume()
        await run.value

        let object = try #require(JSONSerialization.jsonObject(with: stored) as? [String: Any])
        let leg = step.isSend ? object["send"] as? [String: Any] : (object["sells"] as? [[String: Any]])?.last
        #expect(try #require(leg)["fundingMaySign"] as? Bool == false)

        let next = relaunched(device, funds: [try #require(step.funds.last)])
        next.transport.serverStates = rig.transport.serverStates.filter { $0.key != (try? waiting(device.store.attempt).ids.swap) }
        await next.coordinator.reconcile()
        #expect(next.store.attempt == nil)
        #expect(!next.coordinator.blocksRepeat)
        #expect(next.transport.moneyCalls.isEmpty)
    }

    @Test("Nothing is let go of while the submit's own call is still out", arguments: [Step.send, .firstSale])
    func runningSubmit_isNotLetGo(step: Step) async throws {
        // A sale's credit has to arrive before the send can follow it.
        let funds = step == .firstSale ? step.funds + [WithdrawFunds.mixedDelivered] : step.funds
        let rig = WithdrawRig(funds: funds, callTimeout: .seconds(5))
        rig.transport.startHold = .beforeArriving
        let run = Task { await rig.submit(try WithdrawFunds.plan(step.funds[0])) }
        try await WithdrawRig.until { !rig.transport.heldStarts.isEmpty }
        let kept = try #require(rig.store.attempt)
        let awaiting = WithdrawRig(funds: step.funds, sharing: rig)
        await awaiting.submit(try WithdrawFunds.plan(step.funds[0]))
        let money = WithdrawRig(funds: step.funds, sharing: rig)
        #expect(money.coordinator.blocksRepeat)

        for coordinator in [rig.coordinator, awaiting.coordinator, money.coordinator] {
            await coordinator.checkStatus()
            await coordinator.resume()
            await coordinator.reconcile()
            #expect(coordinator.blocksRepeat)
            #expect(rig.store.attempt == kept)
        }
        #expect(rig.submitting)
        #expect(awaiting.coordinator.state == .stillProcessing)
        #expect(money.transport.events.isEmpty)
        for transport in [rig.transport, awaiting.transport, money.transport] { #expect(transport.tracked.isEmpty) }

        // The call was never let go of, so it pays once it gets there.
        rig.transport.startHold = nil
        rig.transport.heldStarts.first?.resume()
        try await run.value
        #expect(rig.succeeded)
        #expect(rig.transport.refused.isEmpty)
    }

    @Test("A swipe that waited on another screen's withdrawal lets go of it, reports it once and needs a fresh review")
    func contendedSwipe_letsGo() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.startHold = .beforeArriving
        rig.transport.stateError = Self.lostCall
        let run = Task { await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)) }
        try await WithdrawRig.until { !rig.transport.heldStarts.isEmpty }
        let other = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], sharing: rig)
        await other.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))
        #expect(other.coordinator.state == .stillProcessing)
        try await run.value
        #expect(rig.coordinator.state == .stillProcessing)

        await other.coordinator.checkStatus()

        #expect(other.coordinator.state == .superseded)
        #expect(other.store.attempt == nil)
        #expect(!other.coordinator.blocksRepeat)
        #expect(other.transport.moneyCalls.isEmpty)
        #expect(other.transport.tracked.map(\.successful) == [false])
        #expect(rig.transport.tracked.isEmpty)
    }

    // MARK: - The submit's own check -

    /// How a submit learns that its StartSwap has no answer.
    enum Loss: CaseIterable, Sendable { case timesOut, fails }

    @Test("A submit whose StartSwap got no answer ends failed with no tap, and a new swipe pays under new ids",
          arguments: Step.allCases, Loss.allCases)
    func lostStart_submit_endsFailed(step: Step, loss: Loss) async throws {
        let rig = WithdrawRig(funds: step.funds, callTimeout: .milliseconds(500))
        switch loss {
        case .timesOut:
            await (try submitHoldingStart(step, in: rig)).value
        case .fails:
            loseStart(of: step, in: rig)
            await rig.submit(try WithdrawFunds.plan(step.funds[0]))
        }

        #expect(rig.coordinator.state == .failed(step.route))
        #expect(rig.store.attempt == nil)
        #expect(!rig.coordinator.blocksRepeat)
        // The run's own read after a lost call, then the two reads that let go.
        #expect(rig.transport.events.suffix(4) == [step.isSend ? "send" : "sell jeffy", "state", "pending", "state"])
        #expect(rig.transport.moneyCalls.count == step.completedSales + 1, "Nothing is sold, sent or funded again")
        #expect(rig.transport.funded.isEmpty)
        #expect(rig.transport.tracked.map(\.successful) == [false])
        #expect(rig.store.sales().count == step.completedSales, "A finished sale stays counted")
        let lost = try #require(step.isSend ? rig.transport.sends.last?.swapID : rig.transport.sells.last?.swapID)

        let calls = rig.transport.moneyCalls.count
        rig.transport.startHold = nil
        rig.transport.sendError = nil
        rig.transport.sendLands = false
        rig.transport.sellLands = false
        await rig.submit(try WithdrawFunds.plan(try #require(step.funds.last)))
        #expect(rig.transport.moneyCalls.count == calls + 1)
        #expect(try waiting(rig.store.attempt).ids.swap != lost)

        // The first start gets there now, and its funding is refused.
        rig.transport.heldStarts.first?.resume()
        if loss == .timesOut { try await WithdrawRig.until { rig.transport.refused.contains(lost) || rig.transport.signed.contains(lost) } }
        #expect(!rig.transport.signed.contains(lost))
    }

    /// What keeps a submit whose StartSwap got no answer on 4.2.
    enum Stay: CaseIterable, Sendable {
        case stateUnread, listUnread, found, listed, signed, oldFormat, unknownField, markerUnsaved, clearUnsaved
    }

    @Test("A submit stays on 4.2 unless its own check proves the start was lost and its let-go is saved",
          arguments: [Step.send, .secondSale], Stay.allCases)
    func lostStart_submit_staysProcessing(step: Step, stay: Stay) async throws {
        let defaults = try isolatedDefaults()
        let rig = WithdrawRig(funds: step.funds, defaults: defaults, callTimeout: .milliseconds(500))
        let run = try await submitHoldingStart(step, in: rig)
        let kept = try #require(rig.store.attempt)
        let ids = try waiting(kept).ids
        let swap = try #require(ids.swap)
        switch stay {
        case .stateUnread: rig.transport.stateError = Self.lostCall
        case .listUnread: rig.transport.pendingError = Self.lostCall
        case .found: rig.transport.serverStates[swap] = .created
        case .listed: rig.transport.pending = [try listed(kept)]
        case .signed: #expect(rig.store.fundingGate(attemptID: kept.id, ids: ids)())
        case .oldFormat: try setFunding(nil, step: step, in: rig)
        case .unknownField: try setFunding("later", step: step, in: rig)
        case .markerUnsaved: defaults.fault = .synchronizeFails
        case .clearUnsaved: defaults.fault = .keepsRemoved
        }
        let calls = rig.transport.moneyCalls
        let stored = defaults.data(forKey: key(rig.userID))
        rig.transport.events = []

        await run.value

        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.coordinator.blocksRepeat)
        #expect(rig.transport.moneyCalls.isEmpty, "Nothing follows \(calls)")
        switch stay {
        case .unknownField: #expect(rig.transport.events == ["state"])
        // The pending list says what the swap found would be funded for, and here it isn't listed.
        case .found: #expect(rig.transport.events == ["state", "pending", "pending", "state"])
        default: #expect(rig.transport.events == ["state", "pending", "state"])
        }
        #expect(rig.transport.tracked.isEmpty)
        if stay == .clearUnsaved {
            #expect(rig.store.attempt?.letGo == .marked)
        } else {
            #expect(defaults.data(forKey: key(rig.userID)) == stored)
        }

        // The start is answered now, once its submit has ended.
        defaults.fault = nil
        rig.transport.heldStarts.first?.resume()
        try await WithdrawRig.until { rig.transport.refused.contains(swap) || rig.transport.signed.contains(swap) }
        #expect(!rig.transport.signed.contains(swap))
    }

    /// Rewrites the funding field of the leg `step` waits on, or removes it for nil.
    private func setFunding(_ value: Any?, step: Step, in rig: WithdrawRig) throws {
        let data = try #require(rig.defaults.data(forKey: key(rig.userID)))
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        if step.isSend {
            var send = try #require(object["send"] as? [String: Any])
            send["fundingMaySign"] = value
            object["send"] = send
        } else {
            var sells = try #require(object["sells"] as? [[String: Any]])
            sells[sells.count - 1]["fundingMaySign"] = value
            object["sells"] = sells
        }
        rig.defaults.set(try JSONSerialization.data(withJSONObject: object), forKey: key(rig.userID))
    }

    @Test("A refused StartSwap keeps the failure it had, and nothing is let go of", arguments: [Step.send, .secondSale])
    func refusedStart_submit_keepsItsClass(step: Step) async throws {
        let rig = WithdrawRig(funds: step.funds)
        let refusal = ErrorSwap.invalidSwap(reasons: [])
        if step.isSend { rig.transport.sendError = refusal } else { rig.transport.sellErrors[WithdrawFunds.jeffy] = refusal }

        await rig.submit(try WithdrawFunds.plan(step.funds[0]))

        #expect(rig.coordinator.state == .failed(step.isSend ? .swipeAgain : .partiallyConverted))
        #expect(rig.transport.events.suffix(2) == [step.isSend ? "send" : "sell jeffy", "state"])
        #expect(rig.store.attempt?.letGo == WithdrawSubmissionStore.Attempt.LetGo.none)
        #expect(rig.transport.reports.last?.error is ErrorSwap)
    }

    @Test("A swipe that waited on a withdrawal whose own submit let go of it needs a fresh review", arguments: [false, true])
    func contendedSwipe_afterSubmitLetsGo_isSuperseded(onReturn: Bool) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], callTimeout: .milliseconds(500))
        let run = try await submitHoldingStart(.send, in: rig)
        let other = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], sharing: rig)
        await other.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))
        #expect(other.coordinator.state == .stillProcessing)
        await run.value
        #expect(rig.coordinator.state == .failed(.couldNotComplete))

        if onReturn { await other.coordinator.resume() } else { await other.coordinator.checkStatus() }

        #expect(other.coordinator.state == .superseded)
        #expect(!other.coordinator.blocksRepeat)
        #expect(other.transport.moneyCalls.isEmpty)
        #expect((rig.transport.tracked + other.transport.tracked).map(\.successful) == [false])
    }

    // MARK: - A start whose swap was created -

    /// A withdrawal whose StartSwap created its swap and never answered.
    private struct Dropped {
        let rig: WithdrawRig
        let run: Task<Void, Never>
        let kept: WithdrawSubmissionStore.Attempt
        let ids: WithdrawSubmissionStore.KeptIDs
        let swap: SwapId
    }

    /// Submits the withdrawal of `step`, returning while its StartSwap is held after the server created
    /// the swap. The server lists that swap, and no later call is held.
    private func submitDroppingAnswer(
        _ step: Step,
        defaults: UserDefaults? = nil,
        callTimeout: Duration = .milliseconds(500),
        reportsSignedFees: Bool = true
    ) async throws -> Dropped {
        let funds = switch step {
        case .send, .sendAfterSale: step.funds
        // The sale's funding reads the balances again before the sale has delivered.
        case .firstSale: [WithdrawFunds.mixed, WithdrawFunds.mixed, WithdrawFunds.mixedDelivered]
        case .secondSale: [WithdrawFunds.twoSells, WithdrawFunds.speckDelivered, WithdrawFunds.twoDelivered]
        }
        let rig = WithdrawRig(funds: funds, defaults: defaults, callTimeout: callTimeout)
        rig.transport.reportsSignedFees = reportsSignedFees
        let run = try await submitHoldingStart(step, at: .afterCreating, in: rig)
        rig.transport.startHold = nil
        let kept = try #require(rig.store.attempt)
        let ids = try waiting(kept).ids
        let swap = try #require(ids.swap)
        rig.transport.pending = [try listed(kept)]
        #expect(rig.transport.serverStates[swap] == .created)
        #expect(try waiting(kept).fundingMaySign == false)
        return Dropped(rig: rig, run: run, kept: kept, ids: ids, swap: swap)
    }

    /// Lets the StartSwap call that never answered go on, and returns once it asked to sign its funding.
    private func answerLate(_ dropped: Dropped) async throws {
        let transport = dropped.rig.transport
        let asked = transport.signed.count + transport.refused.count
        try #require(transport.heldStarts.first).resume()
        try await WithdrawRig.until { transport.signed.count + transport.refused.count > asked }
    }

    private func signings(of dropped: Dropped) -> Int {
        dropped.rig.transport.signed.count { $0 == dropped.swap }
    }

    /// Answers the start now that its submit has ended, and expects its funding refused and nothing signed
    /// or funded for the swap at any point.
    private func expectLateStartRefused(_ dropped: Dropped, sourceLocation: SourceLocation = #_sourceLocation) async throws {
        let refused = dropped.rig.transport.refused.count
        try await answerLate(dropped)
        #expect(dropped.rig.transport.refused.count == refused + 1, sourceLocation: sourceLocation)
        #expect(signings(of: dropped) == 0, sourceLocation: sourceLocation)
        #expect(dropped.rig.transport.serverStates[dropped.swap] != .funding, sourceLocation: sourceLocation)
    }

    /// `funds` with the display rate or the flat fee moved, and every balance as it was.
    private func drifted(_ funds: WithdrawEntryFunds, fx: Decimal = 1, feeQuarks: UInt64 = 250_000) -> WithdrawEntryFunds {
        var held = funds.holdings
        let dollars = held.removeValue(forKey: WithdrawEntryFunds.dollarsID) ?? 0
        return WithdrawEntryFunds(
            currency: funds.currency,
            rate: Rate(fx: fx, currency: funds.currency),
            dollarsQuarks: dollars,
            sources: held.map { .held($0.key, $0.value) },
            feeMicros: Int64(feeQuarks),
            fee: TokenAmount(quarks: feeQuarks, mint: .usdf)
        )
    }

    @Test("A swap whose StartSwap answer was lost is funded once under its own ids, and the withdrawal ends sent", arguments: Step.allCases)
    func droppedStart_createdSwap_isFundedAndSent(step: Step) async throws {
        let dropped = try await submitDroppingAnswer(step)
        let transport = dropped.rig.transport

        await dropped.run.value

        let calls = switch step {
        case .send: ["send", "fund"]
        case .sendAfterSale: ["sell jeffy", "send", "fund"]
        case .firstSale: ["sell jeffy", "fund", "send"]
        case .secondSale: ["sell speck", "sell jeffy", "fund", "send"]
        }
        #expect(dropped.rig.succeeded)
        #expect(transport.moneyCalls == calls)
        #expect(transport.funded.map(\.swapID) == [dropped.swap])
        let fundingIntent = try #require(dropped.ids.fundingIntent)
        #expect(transport.funded.map(\.fundingIntentID) == [fundingIntent])
        #expect(signings(of: dropped) == 1)
        #expect(transport.tracked.map(\.successful) == [true])

        // The first call gets its answer now, and can't sign a second funding.
        try await answerLate(dropped)
        #expect(transport.refused == [dropped.swap])
        #expect(signings(of: dropped) == 1)
    }

    @Test("The funding of a created swap is kept as one that may be signed before it is signed", arguments: [Step.send, .firstSale])
    func droppedStart_marksBeforeSigning(step: Step) async throws {
        let dropped = try await submitDroppingAnswer(step)
        var fieldBefore: Bool?
        dropped.rig.transport.beforeFunding = {
            fieldBefore = try? waiting(dropped.rig.store.attempt).fundingMaySign
            // Nothing is taken by the server, so the record stays to be read.
            dropped.rig.transport.unanswered = [.wait, .fund]
        }

        await dropped.run.value

        #expect(fieldBefore == false)
        let leg = try waiting(dropped.rig.store.attempt)
        #expect(leg.ids == dropped.ids)
        #expect(leg.fundingMaySign == true)
        #expect(signings(of: dropped) == 1)

        try await answerLate(dropped)
        #expect(dropped.rig.transport.refused == [dropped.swap])
        #expect(signings(of: dropped) == 1)
    }

    /// What keeps a created swap from being funded.
    enum Unfunded: CaseIterable, Sendable {
        case stateUnread, stateUnreadAgain, listUnread, notListed, listedFunding, listedFunded
        case otherFundingID, otherAmount, otherFee, otherMint, otherDestination
        case currencyMoved, rateMoved, feeMoved, balanceGone
    }

    @Test("A created swap that can't be read, doesn't match or can't be paid for is not funded, then or later",
          arguments: Step.allCases, Unfunded.allCases)
    func droppedStart_staysProcessing(step: Step, reason: Unfunded) async throws {
        let dropped = try await submitDroppingAnswer(step)
        let rig = dropped.rig
        let transport = rig.transport
        let match = try listed(dropped.kept)
        func altered(state: SwapState? = nil, funding: PublicKey? = nil, amount: UInt64? = nil, fee: UInt64? = nil, from: PublicKey? = nil, owner: PublicKey? = nil) -> PendingWithdrawSwap {
            PendingWithdrawSwap(
                swapID: match.swapID,
                state: state ?? match.state,
                fundingIntentID: funding ?? match.fundingIntentID,
                fromMint: from ?? match.fromMint,
                toMint: match.toMint,
                destinationOwner: owner ?? match.destinationOwner,
                amountQuarks: amount ?? match.amountQuarks,
                feeQuarks: fee ?? match.feeQuarks
            )
        }
        switch reason {
        case .stateUnread: transport.stateError = Self.lostCall
        case .stateUnreadAgain:
            transport.holdPending = true
            try await WithdrawRig.until { transport.heldPending != nil }
            transport.stateError = Self.lostCall
            transport.heldPending?.resume()
        case .listUnread: transport.pendingError = Self.lostCall
        case .notListed: transport.pending = []
        // GetSwap still reads CREATED: the list is ahead of it.
        case .listedFunding: transport.pending = [altered(state: .funding)]
        case .listedFunded: transport.pending = [altered(state: .funded)]
        case .otherFundingID: transport.pending = [altered(funding: .generate())]
        case .otherAmount: transport.pending = [altered(amount: match.amountQuarks - 1)]
        case .otherFee: transport.pending = [altered(fee: match.feeQuarks + 1)]
        case .otherMint: transport.pending = [altered(from: .generate())]
        case .otherDestination: transport.pending = [altered(owner: .generate())]
        case .currencyMoved: transport.funds = [WithdrawFunds.cad(fx: 1.4, feeMicros: 350_000)]
        case .rateMoved: transport.funds = [drifted(try #require(step.funds.last), fx: 1.01)]
        case .feeMoved: transport.funds = [drifted(try #require(step.funds.last), feeQuarks: 300_000)]
        case .balanceGone: transport.funds = [WithdrawFunds.usd(dollars: 0)]
        }
        let calls = transport.moneyCalls

        await dropped.run.value

        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.coordinator.blocksRepeat)
        #expect(transport.moneyCalls == calls)
        #expect(try waiting(rig.store.attempt) == Leg(ids: dropped.ids, fundingMaySign: false, released: nil))

        // With everything readable again, only a swipe's own submit may fund it.
        transport.stateError = nil
        transport.pendingError = nil
        transport.pending = [match]
        transport.funds = [try #require(step.funds.last)]
        await rig.coordinator.checkStatus()
        await rig.coordinator.resume()
        let next = relaunched(rig, funds: [try #require(step.funds.last)])
        await next.coordinator.reconcile()
        await next.coordinator.checkStatus()
        #expect(transport.moneyCalls == calls)
        #expect(next.transport.moneyCalls.isEmpty)

        try await expectLateStartRefused(dropped)
        #expect(try waiting(next.store.attempt).fundingMaySign == false)
        #expect(transport.moneyCalls == calls)
    }

    @Test("A created swap is not funded when a sale's signed fee isn't known")
    func droppedStart_signedFeeMissing_isNotFunded() async throws {
        let dropped = try await submitDroppingAnswer(.firstSale, reportsSignedFees: false)

        await dropped.run.value

        #expect(dropped.rig.coordinator.state == .stillProcessing)
        #expect(dropped.rig.transport.funded.isEmpty)
        try await expectLateStartRefused(dropped)
    }

    @Test("A created swap whose funding call can't be kept stays on 4.2, and nothing is signed", arguments: Step.allCases)
    func droppedStart_fundingCallUnsaved_staysProcessing(step: Step) async throws {
        let defaults = try isolatedDefaults()
        let dropped = try await submitDroppingAnswer(step, defaults: defaults)
        let transport = dropped.rig.transport
        transport.events = []
        transport.holdPending = true
        try await WithdrawRig.until { transport.heldPending != nil }
        // The second list is the funding call's own, read last before the call is kept.
        transport.holdPending = true
        transport.heldPending?.resume()
        try await WithdrawRig.until { transport.events.count { $0 == "pending" } == 2 }
        defaults.fault = .synchronizeFails
        transport.heldPending?.resume()

        await dropped.run.value
        defaults.fault = nil

        #expect(dropped.rig.coordinator.state == .stillProcessing)
        #expect(dropped.rig.coordinator.blocksRepeat)
        #expect(transport.funded.isEmpty)
        #expect(try waiting(dropped.rig.store.attempt) == Leg(ids: dropped.ids, fundingMaySign: false, released: nil))
        try await expectLateStartRefused(dropped)
    }

    @Test("A sale, or a send a sale paid for, is not funded once conversions are paused", arguments: [Step.firstSale, .secondSale, .sendAfterSale])
    func droppedStart_conversionsPaused_isNotFunded(step: Step) async throws {
        let dropped = try await submitDroppingAnswer(step)
        dropped.rig.transport.conversions = .paused

        await dropped.run.value

        #expect(dropped.rig.coordinator.state == .stillProcessing)
        #expect(!dropped.rig.transport.events.contains("fund"))
        try await expectLateStartRefused(dropped)
    }

    @Test("A new approval's send of Dollars alone is not funded once conversions are paused, when an earlier approval's sale paid in",
          arguments: [false, true])
    func droppedStart_conversionsPaused_sendAfterEarlierApproval(paused: Bool) async throws {
        let before = WithdrawFunds.usd(dollars: 1_000_000, others: [(WithdrawFunds.jeffy, 9_000_000)])
        let first = WithdrawRig(funds: [before])
        await first.submit(try WithdrawFunds.plan(before, 5_000_000))
        let noted = try #require(first.store.attempt).interruptedNote
        // The hold on a credit that may lag has run out.
        first.wall.date += 61

        let funds = WithdrawFunds.dollarsOnly
        let next = WithdrawRig(funds: [funds], sharing: first, callTimeout: .milliseconds(500))
        next.transport.serverStates = first.transport.serverStates
        next.transport.startHold = .afterCreating
        var terms = try #require(funds.reviewedTerms(plan: try WithdrawFunds.plan(funds)))
        terms.noted = noted
        let run = Task { await next.submit(terms: terms) }
        try await WithdrawRig.until { !next.transport.heldStarts.isEmpty }
        let kept = try #require(next.store.attempt)
        try #require(kept.sells.isEmpty && kept.earlier != nil)
        let swap = try #require(kept.send?.ids.swap)
        next.transport.pending = [try listed(kept)]
        if paused { next.transport.conversions = .paused }

        await run.value

        let funded = paused ? [] : [swap]
        #expect(next.transport.funded.map(\.swapID) == funded)
        #expect(paused ? next.coordinator.state == .stillProcessing : next.succeeded)
        next.transport.heldStarts.first?.resume()
        try await WithdrawRig.until { !next.transport.refused.isEmpty || next.transport.signed.count > funded.count }
        #expect(next.transport.signed == funded)
        #expect(next.transport.refused == [swap])
    }

    @Test("A send of Dollars alone is still funded while conversions are paused")
    func droppedStart_conversionsPaused_dollarsSend_isFunded() async throws {
        let dropped = try await submitDroppingAnswer(.send)
        dropped.rig.transport.conversions = .paused

        await dropped.run.value

        #expect(dropped.rig.succeeded)
        #expect(dropped.rig.transport.funded.map(\.swapID) == [dropped.swap])
        #expect(signings(of: dropped) == 1)
    }

    @Test("A created swap has nothing signed when its funding can't be kept first", arguments: Step.allCases)
    func droppedStart_gateRefuses_signsNothing(step: Step) async throws {
        let defaults = try isolatedDefaults()
        let dropped = try await submitDroppingAnswer(step, defaults: defaults)
        let transport = dropped.rig.transport
        transport.beforeFunding = { defaults.fault = .synchronizeFails }

        await dropped.run.value

        #expect(transport.funded.map(\.swapID) == [dropped.swap])
        #expect(transport.refused == [dropped.swap])
        #expect(signings(of: dropped) == 0)
        #expect(dropped.rig.coordinator.state == .stillProcessing)
        #expect(dropped.rig.coordinator.blocksRepeat)

        // The start is refused by its own closed gate, since keeping the record works again.
        transport.beforeFunding = nil
        defaults.fault = nil
        try await expectLateStartRefused(dropped)
        #expect(try waiting(dropped.rig.store.attempt).fundingMaySign == false)
    }

    @Test("A start whose own funding was refused is not funded again", arguments: Step.allCases)
    func droppedStart_ownGateRefused_isNotRetried(step: Step) async throws {
        let defaults = try isolatedDefaults()
        let dropped = try await submitDroppingAnswer(step, defaults: defaults)
        let transport = dropped.rig.transport
        defaults.fault = .synchronizeFails
        try await answerLate(dropped)
        defaults.fault = nil

        await dropped.run.value

        #expect(transport.refused == [dropped.swap])
        #expect(transport.funded.isEmpty)
        #expect(signings(of: dropped) == 0)
        #expect(dropped.rig.coordinator.state == .stillProcessing)
    }

    @Test("A start that signs its own funding while the swap is looked up is not funded again", arguments: Step.allCases)
    func droppedStart_answersDuringLookup_isFundedOnce(step: Step) async throws {
        let dropped = try await submitDroppingAnswer(step)
        let transport = dropped.rig.transport
        // GetSwap keeps answering CREATED after the start's own funding was signed.
        transport.stateSequence[dropped.swap] = Array(repeating: .created, count: 8)
        transport.holdPending = true
        try await WithdrawRig.until { transport.heldPending != nil }
        try await answerLate(dropped)
        transport.heldPending?.resume()

        await dropped.run.value

        #expect(signings(of: dropped) == 1)
        #expect(transport.funded.isEmpty)
        #expect(transport.refused.isEmpty)
        #expect(dropped.rig.coordinator.state == .stillProcessing)
        #expect(try waiting(dropped.rig.store.attempt).fundingMaySign == true)
    }

    @Test("A start whose own funding was signed and never answered is not funded again while the swap reads CREATED", arguments: Step.allCases)
    func droppedStart_ownFundingAnswerLost_isNotRepeated(step: Step) async throws {
        let dropped = try await submitDroppingAnswer(step, callTimeout: .seconds(2))
        let transport = dropped.rig.transport
        transport.unanswered = [.send, .sell]
        transport.stateSequence[dropped.swap] = Array(repeating: .created, count: 32)
        try await answerLate(dropped)
        #expect(try waiting(dropped.rig.store.attempt).fundingMaySign == true)

        await dropped.run.value

        #expect(dropped.rig.coordinator.state == .stillProcessing)
        #expect(dropped.rig.coordinator.blocksRepeat)
        #expect(transport.funded.isEmpty)
        #expect(signings(of: dropped) == 1)
        #expect(try waiting(dropped.rig.store.attempt) == Leg(ids: dropped.ids, fundingMaySign: true, released: nil))
    }

    @Test("A swap left created by a start that was refused, not lost, is not funded by its submit", arguments: Step.allCases)
    func refusedStart_createdSwap_isNotFunded(step: Step) async throws {
        let dropped = try await submitDroppingAnswer(step, callTimeout: .seconds(2))
        let transport = dropped.rig.transport
        transport.startRefusal = ErrorSwap.invalidSwap(reasons: [])
        try #require(transport.heldStarts.first).resume()

        await dropped.run.value

        guard case .failed = dropped.rig.coordinator.state else {
            Issue.record("A refused start fails the withdrawal: \(dropped.rig.coordinator.state)")
            return
        }
        #expect(transport.funded.isEmpty)
        #expect(signings(of: dropped) == 0)
    }

    @Test("A created swap whose funding may already be signed is not funded by its submit", arguments: Step.allCases)
    func droppedStart_mayBeFunded_isNotFunded(step: Step) async throws {
        let dropped = try await submitDroppingAnswer(step)
        // Kept without this start asking, so its own gate is still open.
        #expect(dropped.rig.store.fundingGate(attemptID: dropped.kept.id, ids: dropped.ids)())

        await dropped.run.value

        #expect(dropped.rig.coordinator.state == .stillProcessing)
        #expect(dropped.rig.transport.funded.isEmpty)
        try await expectLateStartRefused(dropped)
        #expect(try waiting(dropped.rig.store.attempt) == Leg(ids: dropped.ids, fundingMaySign: true, released: nil))
    }

    @Test("A funding of a created swap whose own answer is lost is not made again", arguments: Step.allCases)
    func droppedStart_fundingAnswerLost_isNotRepeated(step: Step) async throws {
        let dropped = try await submitDroppingAnswer(step)
        let transport = dropped.rig.transport
        transport.stateSequence[dropped.swap] = Array(repeating: .created, count: 32)
        transport.unanswered = [.fund]

        await dropped.run.value

        #expect(dropped.rig.coordinator.state == .stillProcessing)
        #expect(try waiting(dropped.rig.store.attempt) == Leg(ids: dropped.ids, fundingMaySign: true, released: nil))
        await dropped.rig.coordinator.checkStatus()
        let next = relaunched(dropped.rig, funds: [try #require(step.funds.last)])
        next.transport.serverStates[dropped.swap] = .created
        await next.coordinator.reconcile()
        #expect(next.transport.moneyCalls.isEmpty)
        #expect(transport.funded.map(\.swapID) == [dropped.swap])
        #expect(signings(of: dropped) == 1)
        try await answerLate(dropped)
        #expect(signings(of: dropped) == 1)
    }

    /// How many times a swap reads CREATED before the server's cancel shows.
    enum CancelShows: Int, CaseIterable, Sendable { case atFirstRead, beforeFunding, afterLastRead }

    @Test("A swap the server cancels before its funding ends the withdrawal as a failure", arguments: Step.allCases, CancelShows.allCases)
    func droppedStart_cancelledBeforeFunding_endsFailed(step: Step, shows: CancelShows) async throws {
        let dropped = try await submitDroppingAnswer(step)
        let transport = dropped.rig.transport
        transport.stateSequence[dropped.swap] = Array(repeating: .created, count: shows.rawValue)
        transport.serverStates[dropped.swap] = .cancelled
        transport.fundError = ErrorSwap.fundingIntent(.invalidIntent([]))

        await dropped.run.value

        #expect(dropped.rig.coordinator.state == .failed(step.route))
        #expect(transport.funded.count == (shows == .afterLastRead ? 1 : 0))
        // The server refuses a funding only once it has it, so that one was signed.
        let signed = signings(of: dropped)
        #expect(signed == (shows == .afterLastRead ? 1 : 0))
        #expect(transport.tracked.map(\.successful) == [false])
        #expect(dropped.rig.store.sales().count == step.completedSales)
        try await answerLate(dropped)
        #expect(transport.refused == [dropped.swap])
        #expect(signings(of: dropped) == signed)
    }

    // MARK: - A funding priced after its submit ended -

    /// The swipe that funds a created swap.
    enum Funder: CaseIterable, Sendable {
        /// The one that started it.
        case sameSwipe
        /// A later one that found it kept.
        case nextSwipe
    }

    /// When a funding priced too late goes on.
    enum LateFunding: CaseIterable, Sendable {
        case sameSwipeBeforeTheNext, sameSwipeDuringTheNext
        case nextSwipeBeforeAnother, nextSwipeDuringAnother

        var funder: Funder {
            switch self {
            case .sameSwipeBeforeTheNext, .sameSwipeDuringTheNext: .sameSwipe
            case .nextSwipeBeforeAnother, .nextSwipeDuringAnother: .nextSwipe
            }
        }

        /// Whether a new swipe is already pricing its own funding.
        var isDuringSwipe: Bool {
            switch self {
            case .sameSwipeDuringTheNext, .nextSwipeDuringAnother: true
            case .sameSwipeBeforeTheNext, .nextSwipeBeforeAnother: false
            }
        }
    }

    /// Where a funding call is held.
    enum FundingHold: Sendable { case pricing, signing }

    /// Submits until the created swap of `step` is being funded by `funder` and that call is held, by
    /// default while it is priced. A sale is priced to deliver less than its start was.
    private func holdFunding(
        _ step: Step,
        by funder: Funder,
        at hold: FundingHold = .pricing
    ) async throws -> (dropped: Dropped, run: Task<Void, Never>) {
        let dropped = try await submitDroppingAnswer(step)
        let rig = dropped.rig
        let transport = rig.transport
        var run = dropped.run
        if funder == .nextSwipe {
            let pending = transport.pending
            transport.pending = []
            await run.value
            #expect(rig.coordinator.state == .stillProcessing)
            transport.pending = pending
            transport.funds = [step.funds[0]]
        }
        switch hold {
        case .pricing: transport.holdsFunds = true
        case .signing: transport.holdsSignings = true
        }
        if let sale = dropped.kept.authorization.sells.first {
            transport.signedDeliveries[sale.source] = [sale.netQuarks - 10_000]
        }
        if funder == .nextSwipe {
            let plan = try WithdrawFunds.plan(step.funds[0])
            run = Task { await rig.submit(plan) }
        }
        try await WithdrawRig.until { !transport.heldFunds.isEmpty || !transport.heldSignings.isEmpty }
        return (dropped, run)
    }

    /// Lets the first held funding call go on, and returns once it ended.
    private func finishHeldFunding(_ transport: FakeWithdrawTransport) async throws {
        let ended = transport.endedFunds
        try #require(transport.heldFunds.first).resume()
        try await WithdrawRig.until { transport.endedFunds > ended }
    }

    @Test("A funding still being priced when its submit ends as a failure is never signed, and changes nothing kept",
          arguments: [Step.send, .firstSale], Funder.allCases)
    func fundingPricedLate_afterCancel_isNotSigned(step: Step, funder: Funder) async throws {
        let (dropped, run) = try await holdFunding(step, by: funder)
        let transport = dropped.rig.transport
        transport.serverStates[dropped.swap] = .cancelled

        await run.value
        #expect(dropped.rig.coordinator.state == .failed(step.route))
        let kept = try #require(dropped.rig.store.attempt)
        #expect(try waiting(kept).fundingMaySign == false)

        try await finishHeldFunding(transport)
        #expect(signings(of: dropped) == 0)
        #expect(transport.serverStates[dropped.swap] == .cancelled)
        #expect(dropped.rig.store.attempt == kept)
    }

    @Test("A new swipe funds a created swap once when the funding before it was priced too late to sign",
          arguments: [Step.send, .firstSale], LateFunding.allCases)
    func fundingPricedLate_newSwipe_fundsOnce(step: Step, late: LateFunding) async throws {
        let (dropped, run) = try await holdFunding(step, by: late.funder)
        let rig = dropped.rig
        let transport = rig.transport

        await run.value
        #expect(rig.coordinator.state == .stillProcessing)
        let kept = try #require(rig.store.attempt)
        #expect(try waiting(kept).fundingMaySign == false)
        if !late.isDuringSwipe {
            try await finishHeldFunding(transport)
            #expect(signings(of: dropped) == 0)
            #expect(rig.store.attempt == kept)
        }

        let calls = transport.moneyCalls.count
        transport.holdsFunds = late.isDuringSwipe
        transport.funds = [step.funds[0]]
        let plan = try WithdrawFunds.plan(step.funds[0])
        let next = Task { await rig.submit(plan) }
        if late.isDuringSwipe {
            // The earlier call goes on while the new swipe's own is priced.
            try await WithdrawRig.until { transport.heldFunds.count == 2 }
            let priced = rig.store.attempt
            try await finishHeldFunding(transport)
            #expect(signings(of: dropped) == 0)
            #expect(rig.store.attempt == priced)
            transport.beforeFunding = { transport.funds = [step.isSend ? step.funds[0] : WithdrawFunds.mixedDelivered] }
            transport.heldFunds[1].resume()
        } else {
            transport.beforeFunding = { transport.funds = [step.isSend ? step.funds[0] : WithdrawFunds.mixedDelivered] }
        }
        await next.value

        #expect(rig.succeeded)
        #expect(Array(transport.moneyCalls.dropFirst(calls)) == (step.isSend ? ["fund"] : ["fund", "send"]))
        #expect(Set(transport.funded.map(\.swapID)) == [dropped.swap])
        let fundingIntent = try #require(dropped.ids.fundingIntent)
        #expect(Set(transport.funded.map(\.fundingIntentID)) == [fundingIntent])
        #expect(signings(of: dropped) == 1)
    }

    @Test("A funding first priced while its timed out call looks the swap up is never signed",
          arguments: [Step.send, .firstSale], Funder.allCases)
    func fundingPricedDuringLookup_isNotSigned(step: Step, funder: Funder) async throws {
        for answer in [SwapState.created, .cancelled] {
            let (dropped, run) = try await holdFunding(step, by: funder)
            let transport = dropped.rig.transport
            transport.serverStates[dropped.swap] = answer
            transport.holdNextState = true
            try await WithdrawRig.until { transport.heldState != nil }

            try await finishHeldFunding(transport)
            #expect(signings(of: dropped) == 0)
            transport.heldState?.resume()
            await run.value

            #expect(dropped.rig.coordinator.state == (answer == .created ? .stillProcessing : .failed(step.route)))
            #expect(try waiting(dropped.rig.store.attempt).fundingMaySign == false)
            #expect(signings(of: dropped) == 0)
        }
    }

    // MARK: - A funding allowed before its submit ended -

    /// The call that was allowed to fund and waits for the server's parameters.
    enum Allowed: CaseIterable, Sendable {
        /// The start, before its budget ran out.
        case start
        /// The start, while the submit looked its swap up.
        case startDuringLookup
        /// The funding of the created swap, by the submit that started it.
        case funding
        /// The funding of the created swap, by a later submit.
        case nextFunding
    }

    /// Submits until `call` was allowed to fund the created swap of `step` and is held before it signs. The
    /// server cancels the swap then, when `isCancelled`.
    private func holdSigning(_ step: Step, of call: Allowed, isCancelled: Bool) async throws -> (dropped: Dropped, run: Task<Void, Never>) {
        let held: (dropped: Dropped, run: Task<Void, Never>)
        switch call {
        case .start, .startDuringLookup:
            let dropped = try await submitDroppingAnswer(step)
            let transport = dropped.rig.transport
            transport.holdsSignings = true
            if call == .startDuringLookup {
                transport.holdPending = true
                try await WithdrawRig.until { transport.heldPending != nil }
            }
            try #require(transport.heldStarts.first).resume()
            try await WithdrawRig.until { !transport.heldSignings.isEmpty }
            held = (dropped, dropped.run)
        case .funding: held = try await holdFunding(step, by: .sameSwipe, at: .signing)
        case .nextFunding: held = try await holdFunding(step, by: .nextSwipe, at: .signing)
        }
        let transport = held.dropped.rig.transport
        if isCancelled { transport.serverStates[held.dropped.swap] = .cancelled }
        transport.heldPending?.resume()
        return held
    }

    /// Gives the first call held before signing the server's parameters, and returns once it signed or was refused.
    private func finishHeldSigning(_ transport: FakeWithdrawTransport) async throws {
        let asked = transport.signed.count + transport.refused.count
        try #require(transport.heldSignings.first).resume()
        try await WithdrawRig.until { transport.signed.count + transport.refused.count > asked }
    }

    @Test("A call allowed to fund a swap signs nothing once its submit ended as a failure, and changes nothing kept",
          arguments: [Step.send, .firstSale], Allowed.allCases)
    func fundingAllowed_afterCancel_isNotSigned(step: Step, call: Allowed) async throws {
        let (dropped, run) = try await holdSigning(step, of: call, isCancelled: true)
        let transport = dropped.rig.transport

        await run.value
        #expect(dropped.rig.coordinator.state == .failed(step.route))
        let kept = try #require(dropped.rig.store.attempt)

        try await finishHeldSigning(transport)
        #expect(signings(of: dropped) == 0)
        #expect(transport.refused == [dropped.swap])
        #expect(transport.serverStates[dropped.swap] == .cancelled)
        #expect(dropped.rig.store.attempt == kept)
    }

    @Test("A call allowed to fund a swap still signs after a submit that couldn't tell how it ended",
          arguments: [Step.send, .firstSale], Allowed.allCases)
    func fundingAllowed_afterUnknown_isSigned(step: Step, call: Allowed) async throws {
        let (dropped, run) = try await holdSigning(step, of: call, isCancelled: false)
        let transport = dropped.rig.transport

        await run.value
        #expect(dropped.rig.coordinator.state == .stillProcessing)
        let kept = try #require(dropped.rig.store.attempt)
        #expect(try waiting(kept).fundingMaySign == true)

        try await finishHeldSigning(transport)
        #expect(signings(of: dropped) == 1)
        #expect(transport.refused.isEmpty)
        #expect(dropped.rig.store.attempt == kept)
    }

    @Test("A funding whose parameters are slow, but in time, is signed and the withdrawal ends sent", arguments: Step.allCases)
    func fundingAllowed_slowParameters_isSentOnce(step: Step) async throws {
        let dropped = try await submitDroppingAnswer(step, callTimeout: .seconds(2))
        let transport = dropped.rig.transport
        transport.holdsSignings = true
        try await WithdrawRig.until { !transport.heldSignings.isEmpty }
        #expect(signings(of: dropped) == 0)
        transport.holdsSignings = false
        transport.heldSignings[0].resume()

        await dropped.run.value

        #expect(dropped.rig.succeeded)
        #expect(signings(of: dropped) == 1)
        #expect(transport.funded.map(\.swapID) == [dropped.swap])
        #expect(transport.refused.isEmpty)
    }

    /// What happens to the created send of a swipe that finishes an earlier one.
    enum FinishingSend: CaseIterable, Sendable { case funded, fundingAnswerLost, conversionsPaused }

    @Test("The send of a swipe that finishes an earlier one is funded once when its answer is lost, unless conversions are paused",
          arguments: FinishingSend.allCases)
    func droppedStart_finishingSend_isFundedOnce(outcome: FinishingSend) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        rig.transport.unprovenChecks = .max
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.mixed)
        await rig.submit(reviewed)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))

        let next = WithdrawRig(funds: [WithdrawFunds.mixedDelivered], sharing: rig, callTimeout: .milliseconds(500))
        next.transport.serverStates = rig.transport.serverStates
        next.transport.startHold = .afterCreating
        let run = Task { await next.submit(reviewed) }
        try await WithdrawRig.until { !next.transport.heldStarts.isEmpty }
        let kept = try #require(next.store.attempt)
        let swap = try #require(kept.send?.ids.swap)
        next.transport.pending = [try listed(kept)]
        switch outcome {
        case .funded: break
        case .fundingAnswerLost:
            next.transport.stateSequence[swap] = Array(repeating: .created, count: 32)
            next.transport.unanswered = [.fund]
        case .conversionsPaused: next.transport.conversions = .paused
        }
        await run.value

        let funded = outcome == .conversionsPaused ? [] : [swap]
        if outcome == .funded {
            #expect(next.succeeded)
        } else {
            #expect(next.coordinator.state == .stillProcessing)
        }
        #expect(next.transport.moneyCalls == ["send"] + funded.map { _ in "fund" })
        #expect(next.transport.funded.map(\.swapID) == funded)
        next.transport.heldStarts.first?.resume()
        try await WithdrawRig.until { !next.transport.refused.isEmpty || next.transport.signed.count > funded.count }
        #expect(next.transport.signed == funded)
        #expect(next.transport.refused == [swap])
    }

    @Test("A new swipe on a created send keeps that its funding may be signed before signing it, and signs nothing when it can't",
          arguments: [false, true])
    func createdSend_newSwipe_goesThroughTheGate(saves: Bool) async throws {
        let defaults = try isolatedDefaults()
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], defaults: defaults)
        let kept = try keepSend(fundingMaySign: false, in: rig)
        let swap = try #require(kept.send?.ids.swap)
        rig.transport.serverStates[swap] = .created
        rig.transport.pending = [try listed(kept)]
        // Nothing finishes, so the record stays to be read.
        rig.transport.unanswered = [.wait, .fund]
        var fieldBefore: Bool?
        rig.transport.beforeFunding = {
            fieldBefore = try? waiting(rig.store.attempt).fundingMaySign
            if !saves { defaults.fault = .synchronizeFails }
        }

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))
        defaults.fault = nil

        #expect(fieldBefore == false)
        #expect(rig.transport.moneyCalls == ["fund"])
        #expect(rig.transport.signed == (saves ? [swap] : []))
        #expect(rig.transport.refused == (saves ? [] : [swap]))
        let leg = try waiting(rig.store.attempt)
        #expect(leg.ids == kept.send?.ids)
        #expect(leg.fundingMaySign == saves)
        #expect(rig.coordinator.state == .stillProcessing)
    }

    // MARK: - A start that lands after the let-go -

    @Test("A call still running after its deadline has nothing signed once its record was let go",
          arguments: [Step.send, .firstSale], [FakeWithdrawTransport.StartHold.beforeArriving, .afterCreating])
    func lateStart_afterLetGo_isNotSigned(step: Step, hold: FakeWithdrawTransport.StartHold) async throws {
        let rig = WithdrawRig(funds: step.funds, callTimeout: .milliseconds(500))
        rig.transport.startHold = hold
        // GetSwap and the pending list trail the start they raced with.
        rig.transport.stateLags = true
        let run = Task { await rig.submit(try WithdrawFunds.plan(step.funds[0])) }
        try await WithdrawRig.until { !rig.transport.heldStarts.isEmpty }
        let kept = try #require(rig.store.attempt)
        let lost = try #require(try waiting(kept).ids.swap)
        try await run.value
        #expect(rig.coordinator.state == .failed(step.route))
        #expect(rig.store.attempt == nil)

        rig.transport.heldStarts.first?.resume()
        try await WithdrawRig.until { rig.transport.refused.contains(lost) || rig.transport.signed.contains(lost) }

        #expect(rig.transport.signed.isEmpty)
        #expect(rig.transport.serverStates[lost] == .created)
        #expect(rig.store.attempt == nil)

        // The server shows the late swap from now on, and no later read or swipe funds it.
        rig.transport.startHold = nil
        rig.transport.stateLags = false
        rig.transport.pending = [try listed(kept)]
        await rig.coordinator.reconcile()
        await rig.submit(try WithdrawFunds.plan(step.funds[0]))
        #expect(!rig.transport.funded.map(\.swapID).contains(lost))
        #expect(!rig.transport.signed.contains(lost))
        #expect(rig.transport.serverStates[lost] == .created)
    }

    @Test("The send of a swipe that finishes an earlier one is let go the same way, and is not signed when it starts late")
    func finishingSend_lostStart_isLetGo() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        rig.transport.unprovenChecks = .max
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.mixed)
        await rig.submit(reviewed)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))

        let next = relaunched(rig, funds: [WithdrawFunds.mixedDelivered])
        next.transport.startHold = .beforeArriving
        await next.submit(reviewed)
        #expect(next.transport.moneyCalls == ["send"])
        let lost = try #require(next.transport.sends.last?.swapID)
        #expect(next.coordinator.state == .failed(.partiallyConverted))
        #expect(next.store.attempt == nil)

        next.transport.heldStarts.first?.resume()
        try await WithdrawRig.until { next.transport.refused.contains(lost) || next.transport.signed.contains(lost) }
        #expect(!next.transport.signed.contains(lost))
        #expect(next.store.attempt == nil)
    }

    @Test("A funding is not signed once another withdrawal is kept", arguments: [Step.send, .firstSale])
    func otherAttemptKept_isNotSigned(step: Step) async throws {
        let rig = WithdrawRig(funds: step.funds, callTimeout: .seconds(5))
        rig.transport.startHold = .beforeArriving
        let run = Task { await rig.submit(try WithdrawFunds.plan(step.funds[0])) }
        try await WithdrawRig.until { !rig.transport.heldStarts.isEmpty }
        #expect(rig.store.remove(id: try #require(rig.store.attempt?.id)) != nil)
        let other = try keepSend(fundingMaySign: false, in: rig)

        rig.transport.heldStarts.first?.resume()
        try await run.value

        #expect(rig.transport.signed.isEmpty)
        #expect(rig.store.attempt == other)
    }

    // MARK: - Keeping -

    @Test("A funding that was signed is kept as true, and holds the withdrawal while the server has no swap",
          arguments: [Step.send, .firstSale])
    func signedFunding_answerLost_staysBlocked(step: Step) async throws {
        let rig = WithdrawRig(funds: step.funds)
        rig.transport.sendLands = false
        rig.transport.sellLands = false
        rig.transport.unanswered = [.send, .sell]
        await rig.submit(try WithdrawFunds.plan(step.funds[0]))
        let leg = try waiting(rig.store.attempt)
        #expect(leg.fundingMaySign == true)
        #expect(rig.transport.signed == [try #require(leg.ids.swap)])

        await rig.coordinator.checkStatus()
        #expect(rig.coordinator.state == .stillProcessing)

        let next = relaunched(rig, funds: step.funds)
        await next.coordinator.reconcile()
        await next.submit(try WithdrawFunds.plan(step.funds[0]))
        #expect(next.coordinator.state == .stillProcessing)
        #expect(next.coordinator.blocksRepeat)
        #expect(next.transport.moneyCalls.isEmpty)
        #expect(try waiting(next.store.attempt) == leg)
    }

    @Test("A signed funding the server has no swap for keeps blocking, even when its call can't land",
          arguments: [Step.send, .firstSale], Place.allCases)
    func signedFunding_refusedCall_staysBlocked(step: Step, place: Place) async throws {
        let rig = WithdrawRig(funds: step.funds)
        rig.transport.sendLands = false
        rig.transport.sellLands = false
        rig.transport.unanswered = [.send, .sell]
        await rig.submit(try WithdrawFunds.plan(step.funds[0]))
        var kept = try #require(rig.store.attempt)
        if step == .send { kept.send?.mayLand = false } else { kept.sells[0].mayLand = false }
        #expect(rig.store.save(kept))

        let next = relaunched(rig, funds: step.funds)
        switch place {
        case .entryPoint: await next.coordinator.reconcile()
        case .swipe: await next.submit(try WithdrawFunds.plan(step.funds[0]))
        }

        #expect(next.store.attempt == kept)
        #expect(next.coordinator.blocksRepeat)
        #expect(next.transport.moneyCalls.isEmpty)
        #expect(next.transport.tracked.isEmpty)
    }

    @Test("A send refused after its funding was signed stays processing while the server has no swap", arguments: [
        ErrorSwap.fundingIntent(.invalidIntent([])),
        WithdrawTransportError.feeChanged,
    ] as [any Error & Sendable])
    func refusedAfterSigning_staysBlocked(refusal: any Error & Sendable) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.sendError = refusal
        rig.transport.signsLostSends = true

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.coordinator.state == .stillProcessing)
        let kept = try #require(rig.store.attempt)
        #expect(kept.send?.fundingMaySign == true)
        #expect(kept.send?.mayLand == false)
        await rig.coordinator.checkStatus()
        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.store.attempt == kept)
        #expect(rig.transport.moneyCalls == ["send"])
        #expect(rig.transport.tracked.isEmpty)
    }

    /// What refuses the retry of a call whose answer was lost.
    enum Refusal: CaseIterable, Sendable {
        case byServer, priceMoved, rateStale

        var error: any Error {
            switch self {
            case .byServer: ErrorSwap.fundingIntent(.invalidIntent([]))
            case .priceMoved: WithdrawTransportError.quoteChanged
            case .rateStale: Session.Error.verifiedStateStale
            }
        }
    }

    /// Submits the withdrawal of `step` with its funding signed and the answer lost, then has the server
    /// report the swap as CREATED, as it does until it takes a funding.
    private func submitLosingFundingAnswer(_ step: Step, in rig: WithdrawRig) async throws -> WithdrawSubmissionStore.Attempt {
        // The funding is signed, but the server hasn't taken it by the time the swipe reads the swap.
        if step.isSend { rig.transport.sendLands = false } else { rig.transport.sellLands = false }
        rig.transport.unanswered = step.isSend ? [.send] : [.sell]
        await rig.submit(try WithdrawFunds.plan(step.funds[0]))
        #expect(rig.coordinator.state == .stillProcessing)
        rig.transport.unanswered = []
        let kept = try #require(rig.store.attempt)
        let swap = try #require(try waiting(kept).ids.swap)
        #expect(rig.transport.signed.last == swap)
        rig.transport.serverStates[swap] = .created
        rig.transport.pending = [try listed(kept)]
        return kept
    }

    /// Expects that `rig` still waits on the leg `kept` waits on, under the same ids, with its call still
    /// counted as one that may land.
    private func expectWaiting(on kept: WithdrawSubmissionStore.Attempt, in rig: WithdrawRig, _ location: SourceLocation = #_sourceLocation) throws {
        let now = try #require(rig.store.attempt, sourceLocation: location)
        #expect(rig.coordinator.blocksRepeat, sourceLocation: location)
        #expect(now.id == kept.id, sourceLocation: location)
        #expect(now.send?.ids == kept.send?.ids, sourceLocation: location)
        #expect(now.sells.map(\.ids) == kept.sells.map(\.ids), sourceLocation: location)
        #expect((now.send?.mayLand ?? now.sells.last?.mayLand) == true, sourceLocation: location)
        #expect((now.send?.fundingMaySign ?? now.sells.last?.fundingMaySign) == true, sourceLocation: location)
    }

    @Test("A signed funding whose answer was lost holds a created swap when its retry is refused",
          arguments: [Step.send, .sendAfterSale, .firstSale], Refusal.allCases)
    func signedFunding_retryRefused_createdSwap_staysBlocked(step: Step, refusal: Refusal) async throws {
        for relaunches in [false, true] {
            let rig = WithdrawRig(funds: step.funds)
            let kept = try await submitLosingFundingAnswer(step, in: rig)
            let started = rig.transport.moneyCalls.count
            let funds = [try #require(step.funds.last)]
            let plan = try WithdrawFunds.plan(step.funds[0])

            // The retry funds the same swap under the same ids, and is refused.
            let retry = relaunches ? relaunched(rig, funds: funds) : rig
            retry.transport.fundError = refusal.error
            await retry.submit(plan)
            #expect(retry.transport.moneyCalls.dropFirst(relaunches ? 0 : started) == ["fund"])
            #expect(retry.transport.funded.map(\.swapID) == [try waiting(kept).ids.swap])
            #expect(retry.coordinator.state == .stillProcessing)
            try expectWaiting(on: kept, in: retry)

            // Check Status, the entry point and a swipe for another amount leave it waiting too.
            await retry.coordinator.checkStatus()
            #expect(retry.coordinator.state == .stillProcessing)
            let last = relaunches ? relaunched(retry, funds: funds) : retry
            let calls = last.transport.moneyCalls.count
            await last.coordinator.reconcile()
            try expectWaiting(on: kept, in: last)
            await last.submit(try WithdrawFunds.plan(funds[0], 5_000_000))
            #expect(last.coordinator.state == .stillProcessing)
            #expect(last.transport.moneyCalls.count == calls)
            #expect(last.transport.tracked.isEmpty)
            try expectWaiting(on: kept, in: last)
        }
    }

    @Test("A send read as failed by a swipe that replaced nothing still holds the withdrawal when it reads as created",
          arguments: [Step.send, .sendAfterSale], [false, true])
    func signedSend_readFailedOnce_createdSwap_staysBlocked(step: Step, relaunches: Bool) async throws {
        let rig = WithdrawRig(funds: step.funds)
        let kept = try await submitLosingFundingAnswer(step, in: rig)
        let swap = try #require(kept.send?.ids.swap)
        let funds = [try #require(step.funds.last)]
        let plan = try WithdrawFunds.plan(step.funds[0])

        // The swipe takes the send as ended, then can't read the balances it would plan from.
        let first = relaunched(rig, funds: funds)
        first.transport.pending = []
        first.transport.stateSequence[swap] = [.failed]
        first.transport.refreshError = Self.lostCall
        await first.submit(plan)
        #expect(first.transport.stateReads.first == swap)
        #expect(first.transport.moneyCalls.isEmpty)
        #expect(first.store.attempt?.send?.ids == kept.send?.ids)
        #expect(first.store.attempt?.send?.mayLand == true)

        let next = relaunches ? relaunched(rig, funds: funds) : first
        next.transport.refreshError = nil
        next.transport.pending = rig.transport.pending
        next.transport.fundError = Refusal.byServer.error
        await next.submit(plan)

        #expect(next.coordinator.state == .stillProcessing)
        #expect(next.transport.moneyCalls == ["fund"])
        try expectWaiting(on: kept, in: next)
    }

    @Test("A sale's signed funding is still kept as true once the run saved its later steps")
    func signedSale_survivesLaterSaves() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        rig.transport.sendError = Self.lostCall
        rig.transport.stateError = Self.lostCall
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        let kept = try #require(rig.store.attempt)
        #expect(kept.completedSells.map(\.fundingMaySign) == [true])
        #expect(kept.send?.fundingMaySign == false, "The send starts with its own false")
    }

    /// A row of the decision table that keeps a record nobody let go of.
    enum Row: CaseIterable, Sendable {
        case listed, listUnread, stateUnread, found, signed, oldFormat

        var fundingMaySign: Bool? {
            switch self {
            case .listed, .listUnread, .stateUnread, .found: false
            case .signed: true
            case .oldFormat: nil
            }
        }
    }

    @Test("A record is kept unless both reads answer that a swap nothing funded is missing", arguments: Row.allCases, Place.allCases)
    func keptRows_stayBlocked(row: Row, place: Place) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let kept = try keepSend(fundingMaySign: row.fundingMaySign, in: rig)
        let swap = try #require(kept.send?.ids.swap)
        let next = relaunched(rig, funds: [WithdrawFunds.dollarsOnly])
        switch row {
        case .listed: next.transport.pending = [try listed(kept)]
        case .listUnread: next.transport.pendingError = Self.lostCall
        case .stateUnread: next.transport.stateError = Self.lostCall
        case .found:
            next.transport.serverStates[swap] = .submitting
            next.transport.waitAnswer = .unknown
        case .signed, .oldFormat: break
        }

        try await decide(at: place, in: next)

        #expect(next.store.attempt == kept)
        #expect(next.coordinator.blocksRepeat)
        #expect(next.transport.moneyCalls.isEmpty)
        #expect(next.transport.tracked.isEmpty)
    }

    @Test("A record nothing funded is let go wherever it is met, once both reads answer", arguments: Place.allCases)
    func neverFunded_isLetGo(place: Place) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        _ = try keepSend(fundingMaySign: false, in: rig)
        let next = relaunched(rig, funds: [WithdrawFunds.dollarsOnly])

        try await decide(at: place, in: next)

        #expect(next.store.attempt == nil)
        #expect(!next.coordinator.blocksRepeat)
        #expect(next.transport.moneyCalls.isEmpty)
    }

    @Test("A record an earlier build kept has neither new field, and a new one keeps an explicit false")
    func storedFields() throws {
        for (field, expected) in [(nil, nil), (false, false)] as [(Bool?, Bool?)] {
            let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
            _ = try keepSend(fundingMaySign: field, in: rig)
            let data = try #require(rig.defaults.data(forKey: key(rig.userID)))
            let object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
            let send = try #require(object["send"] as? [String: Any])
            #expect(send["fundingMaySign"] as? Bool == expected)
            #expect(send["released"] == nil)
        }
    }

    @Test("A funding field this build can't read keeps blocking", arguments: Place.allCases)
    func unknownField_staysBlocked(place: Place) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        _ = try keepSend(fundingMaySign: false, in: rig)
        let data = try #require(rig.defaults.data(forKey: key(rig.userID)))
        var object = try #require(JSONSerialization.jsonObject(with: data) as? [String: Any])
        var send = try #require(object["send"] as? [String: Any])
        send["fundingMaySign"] = "later"
        object["send"] = send
        let unknown = try JSONSerialization.data(withJSONObject: object)
        rig.defaults.set(unknown, forKey: key(rig.userID))

        let next = relaunched(rig, funds: [WithdrawFunds.dollarsOnly])
        try await decide(at: place, in: next)

        #expect(next.store.isUnreadable)
        #expect(rig.defaults.data(forKey: key(rig.userID)) == unknown)
        #expect(next.transport.moneyCalls.isEmpty)
    }

    // MARK: - Recovering a created swap -

    @Test("A created swap nothing funded is funded once by the swipe that recovers it, and kept as true first")
    func createdSwap_isFundedOnce() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let kept = try keepSend(fundingMaySign: false, in: rig)
        let swap = try #require(kept.send?.ids.swap)
        let next = relaunched(rig, funds: [WithdrawFunds.dollarsOnly])
        next.transport.serverStates[swap] = .created
        next.transport.pending = [try listed(kept)]
        next.transport.waitAnswer = .unknown

        await next.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(next.transport.moneyCalls == ["fund"])
        #expect(next.transport.signed == [swap])
        #expect(next.store.attempt?.send?.fundingMaySign == true)
    }

    @Test("A recovery that loses its record before it funds signs nothing")
    func createdSwap_letGoDuringRecovery_isNotSigned() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let kept = try keepSend(fundingMaySign: false, in: rig)
        let ids = try #require(kept.send?.ids), swap = try #require(ids.swap)
        let next = relaunched(rig, funds: [WithdrawFunds.dollarsOnly])
        next.transport.serverStates[swap] = .created
        next.transport.pending = [try listed(kept)]
        let store = next.store
        next.transport.beforeFunding = { #expect(store.letGo(id: kept.id, of: [ids]) != nil) }

        await next.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(next.transport.moneyCalls == ["fund"])
        #expect(next.transport.signed.isEmpty)
        #expect(next.transport.serverStates[swap] == .created)
    }

    // MARK: - The marker -

    /// The record of a send let go of by a process that died before it cleared it.
    private func killedBeforeClear() throws -> (rig: WithdrawRig, kept: WithdrawSubmissionStore.Attempt) {
        let defaults = try isolatedDefaults()
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], defaults: defaults)
        let kept = try keepSend(fundingMaySign: false, in: rig)
        defaults.fault = .keepsRemoved
        #expect(rig.store.letGo(id: kept.id, of: [try #require(kept.send?.ids)]) == nil)
        defaults.fault = nil
        let marked = try #require(rig.store.attempt)
        #expect(marked.send?.released == true)
        #expect(marked.send?.fundingMaySign == false)
        return (rig, kept)
    }

    @Test("A let-go cut short after its marker is finished on the next launch without a read", arguments: Place.allCases)
    func killedAfterMarker_finishesWithoutReads(place: Place) async throws {
        let (rig, kept) = try killedBeforeClear()
        let next = relaunched(rig, funds: [WithdrawFunds.dollarsOnly])
        // The swap landed since. Nothing asks.
        next.transport.serverStates[try #require(kept.send?.ids.swap)] = .created
        next.transport.pending = [try listed(kept)]

        try await decide(at: place, in: next)

        #expect(next.store.attempt == nil)
        #expect(!next.coordinator.blocksRepeat)
        #expect(next.transport.events.isEmpty)
        #expect(next.transport.signed.isEmpty)
        #expect(next.transport.tracked.map(\.successful) == [false])
    }

    @Test("Ids marked let go are refused by the gate, and no later save brings them back")
    func marked_isRefused() throws {
        let (rig, kept) = try killedBeforeClear()
        let ids = try #require(kept.send?.ids)

        #expect(!rig.store.fundingGate(attemptID: kept.id, ids: ids)())
        #expect(rig.store.attempt?.send?.fundingMaySign == false)

        // A run's copy, older than the marker.
        _ = rig.store.save(kept)
        #expect(rig.store.attempt?.send?.released == true)
        var without = kept
        without.send = nil
        #expect(!rig.store.save(without))
        without.send = .init(ids: .generate(), mayLand: true, fundingMaySign: false)
        #expect(!rig.store.save(without))
        let other = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, startedAt: rig.wall.date)
        #expect(!rig.store.begin(other, replacing: kept.id), "A new swipe never replaces a let-go that isn't finished")
        #expect(rig.store.attempt?.send?.ids == ids)
        #expect(rig.store.attempt?.letGo == .marked)
    }

    @Test("A marker beside a funding that may have been signed keeps blocking", arguments: [true, nil], Place.allCases)
    func contradictoryMarker_staysBlocked(fundingMaySign: Bool?, place: Place) async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        // Marked failed, which would let a new withdrawal start if the contradiction didn't stop it.
        let kept = try keepSend(fundingMaySign: fundingMaySign, released: true, failed: true, in: rig)
        let ids = try #require(kept.send?.ids)
        let next = relaunched(rig, funds: [WithdrawFunds.dollarsOnly])

        try await decide(at: place, in: next)

        #expect(next.store.attempt == kept)
        #expect(next.coordinator.blocksRepeat)
        #expect(next.transport.moneyCalls.isEmpty)
        #expect(next.store.letGo(id: kept.id, of: [ids]) == nil)
        #expect(!next.store.fundingGate(attemptID: kept.id, ids: ids)())
        #expect(next.store.attempt == kept)
    }

    // MARK: - One lock, no lost update -

    @Test("A copy older than the gate's write is saved with the funding still kept as true")
    func staleSave_afterFunding_staysTrue() throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let stale = try keepSend(fundingMaySign: false, in: rig)
        let ids = try #require(stale.send?.ids)
        #expect(rig.store.fundingGate(attemptID: stale.id, ids: ids)())
        #expect(rig.store.attempt?.send?.fundingMaySign == true)

        var later = stale
        later.failed = false
        #expect(rig.store.save(later))

        #expect(rig.store.attempt?.send?.fundingMaySign == true)
        #expect(rig.store.attempt?.failed == false)
        #expect(rig.store.letGo(id: stale.id, of: [ids]) == nil)
        #expect(rig.store.attempt != nil)
    }

    @Test("The gate allows a swap again before each message, and only the one it names")
    func gate_isPerLeg() throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let kept = try keepSend(fundingMaySign: false, in: rig)
        let gate = rig.store.fundingGate(attemptID: kept.id, ids: try #require(kept.send?.ids))

        #expect(!rig.store.fundingGate(attemptID: kept.id, ids: .generate())())
        #expect(!rig.store.fundingGate(attemptID: UUID(), ids: try #require(kept.send?.ids))())
        #expect(rig.store.attempt == kept)
        #expect(gate())
        #expect(gate())
        _ = rig.store.remove(id: kept.id)
        #expect(!gate())
        #expect(rig.store.attempt == nil)
    }

    @Test("The gate and a let-go that race never both succeed")
    func gateAndLetGo_race() async throws {
        let userID = UserID()
        let defaults = try isolatedDefaults()
        let record = WithdrawFundingRecord(defaults: defaults, key: key(userID))
        var kept = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, startedAt: .now)
        var wins = (gate: 0, letGo: 0)
        for round in 0..<300 {
            let ids = WithdrawSubmissionStore.KeptIDs.generate()
            kept = .init(
                id: UUID(), startedAt: kept.startedAt, amountMicros: kept.amountMicros, receiveMicros: kept.receiveMicros,
                currency: kept.currency, destination: kept.destination, authorization: kept.authorization
            )
            kept.send = .init(ids: ids, mayLand: true, fundingMaySign: false)
            try #require(record.begin(kept, replacing: nil))
            let id = kept.id
            async let allowed = Task.detached { record.allowFunding(attemptID: id, ids: ids) }.value
            async let released = Task.detached { record.letGo(id: id, of: [ids]) != nil }.value
            let (gate, letGo) = await (allowed, released)

            try #require(gate != letGo, "Round \(round): gate \(gate), let go \(letGo)")
            try #require(record.exists == gate)
            if gate { wins.gate += 1 } else { wins.letGo += 1 }
            _ = record.remove(id: id)
        }
        #expect(wins.gate + wins.letGo == 300)
    }

    // MARK: - Writes that fail -

    @Test("A funding whose record can't be written is not signed", arguments: [FaultyDefaults.Fault.synchronizeFails, .dropsWrites])
    func failedWrite_isNotSigned(fault: FaultyDefaults.Fault) async throws {
        let defaults = try isolatedDefaults()
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], defaults: defaults, callTimeout: .seconds(5))
        rig.transport.startHold = .beforeArriving
        let run = Task { await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)) }
        try await WithdrawRig.until { !rig.transport.heldStarts.isEmpty }
        defaults.fault = fault
        rig.transport.heldStarts.first?.resume()
        try await run.value

        #expect(rig.transport.signed.isEmpty)
        #expect(rig.transport.refused.count == 1)
        #expect(rig.store.attempt?.send?.fundingMaySign == false, "A refused write leaves nothing behind")
    }

    @Test("A withdrawal whose record can't be written leaves no record and makes no call", arguments: [FaultyDefaults.Fault.synchronizeFails, .dropsWrites])
    func failedBegin_leavesNothing(fault: FaultyDefaults.Fault) async throws {
        let defaults = try isolatedDefaults()
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], defaults: defaults)
        defaults.fault = fault

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.store.attempt == nil)
        #expect(!rig.store.isUnreadable)
        #expect(defaults.object(forKey: key(rig.userID)) == nil)
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    @Test("A replacement that can't be written keeps the record it would have replaced", arguments: [FaultyDefaults.Fault.synchronizeFails, .dropsWrites])
    func failedReplacement_keepsEarlier(fault: FaultyDefaults.Fault) throws {
        let defaults = try isolatedDefaults()
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], defaults: defaults)
        let kept = try keepSend(fundingMaySign: false, in: rig)
        let other = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, startedAt: rig.wall.date)
        defaults.fault = fault

        #expect(!rig.store.begin(other, replacing: kept.id))

        #expect(rig.store.attempt == kept)
    }

    @Test("A let-go whose marker can't be written keeps the withdrawal blocked", arguments: [FaultyDefaults.Fault.synchronizeFails, .dropsWrites])
    func failedMarker_staysBlocked(fault: FaultyDefaults.Fault) async throws {
        let defaults = try isolatedDefaults()
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], defaults: defaults)
        let kept = try keepSend(fundingMaySign: false, in: rig)
        let next = relaunched(rig, funds: [WithdrawFunds.dollarsOnly], defaults: defaults)
        defaults.fault = fault

        for check in 1...2 {
            await next.coordinator.reconcile()

            #expect(next.store.attempt == kept, "Check \(check) left a marker")
            #expect(next.coordinator.blocksRepeat)
            #expect(next.transport.tracked.isEmpty)
        }
    }

    @Test("A let-go whose clearing isn't saved keeps its marker, and one later check finishes it without a read",
          arguments: [FaultyDefaults.Fault.removalNotSaved, .keepsRemoved])
    func failedClear_isFinishedLater(fault: FaultyDefaults.Fault) async throws {
        let defaults = try isolatedDefaults()
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], defaults: defaults)
        _ = try keepSend(fundingMaySign: false, in: rig)
        let next = relaunched(rig, funds: [WithdrawFunds.dollarsOnly], defaults: defaults)
        defaults.fault = fault

        await next.coordinator.reconcile()

        #expect(next.store.attempt?.letGo == .marked)
        #expect(next.coordinator.blocksRepeat)
        #expect(next.transport.tracked.isEmpty)

        defaults.fault = nil
        next.transport.events = []
        await next.coordinator.reconcile()
        #expect(next.store.attempt == nil)
        #expect(!next.coordinator.blocksRepeat)
        #expect(next.transport.events.isEmpty)
        #expect(next.transport.tracked.map(\.successful) == [false])
    }

    @Test("A sent withdrawal whose clearing isn't saved is kept, and is reported once when it clears",
          arguments: [FaultyDefaults.Fault.removalNotSaved, .keepsRemoved])
    func failedRemoval_isReportedOnce(fault: FaultyDefaults.Fault) async throws {
        let defaults = try isolatedDefaults()
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], defaults: defaults)
        let kept = try keepSend(fundingMaySign: true, in: rig)
        let next = relaunched(rig, funds: [WithdrawFunds.dollarsOnly], defaults: defaults)
        next.transport.serverStates[try #require(kept.send?.ids.swap)] = .finalized
        defaults.fault = fault

        await next.coordinator.reconcile()

        #expect(next.store.attempt == kept)
        #expect(next.coordinator.blocksRepeat)
        #expect(next.transport.tracked.isEmpty)

        defaults.fault = nil
        await next.coordinator.reconcile()
        #expect(next.store.attempt == nil)
        #expect(next.transport.tracked.map(\.successful) == [true])
    }
}

/// Defaults that can fail the way a disk or a killed process leaves them.
final class FaultyDefaults: UserDefaults, @unchecked Sendable {

    enum Fault: Sendable {
        /// The write is held in memory and reported as not saved.
        case synchronizeFails
        /// The write changes nothing, though it is reported as saved.
        case dropsWrites
        /// Nothing is removed, as when the process dies first.
        case keepsRemoved
        /// What was removed is gone from memory, and its removal is reported as not saved.
        case removalNotSaved
    }

    var fault: Fault?
    private var hasUnsavedRemoval = false

    override func synchronize() -> Bool {
        super.synchronize() && fault != .synchronizeFails && !(fault == .removalNotSaved && hasUnsavedRemoval)
    }

    override func set(_ value: Any?, forKey defaultName: String) {
        guard fault != .dropsWrites else { return }
        hasUnsavedRemoval = false
        super.set(value, forKey: defaultName)
    }

    override func removeObject(forKey defaultName: String) {
        guard fault != .keepsRemoved else { return }
        super.removeObject(forKey: defaultName)
        // After the removal, which goes through `set`.
        hasUnsavedRemoval = true
    }
}
