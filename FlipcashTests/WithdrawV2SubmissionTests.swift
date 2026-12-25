//
//  WithdrawV2SubmissionTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("Withdraw v2 submission")
struct WithdrawV2SubmissionTests {

    // MARK: Success

    @Test("Dollars alone send once, wait for finality, and report one success")
    func dollarsOnly() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.events == ["pending", "refresh", "pending", "send", "wait"])
        #expect(rig.coordinator.state == .succeeded(WithdrawReceipt(
            receiveMicros: 9_750_000,
            usdcMicros: 9_750_000,
            currency: .usd,
            destination: WithdrawFunds.destination.base58,
            celebrate: true
        )))
        #expect(rig.transport.sends.map(\.amountMicros) == [10_000_000])
        #expect(rig.transport.tracked.map(\.successful) == [true])
        #expect(rig.transport.idsKeptBeforeCalls)
        #expect(rig.store.attempt == nil)
    }

    @Test("Sells run one at a time, each waited on, before the send")
    func sellsInOrder() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.twoSells, WithdrawFunds.twoDelivered])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.twoSells))

        #expect(rig.transport.events == [
            "pending", "refresh",
            "pending", "sell speck", "wait",
            "pending", "sell jeffy", "wait",
            "refresh",
            "pending", "send", "wait",
        ])
        #expect(rig.transport.idsKeptBeforeCalls)
        #expect(rig.succeeded)
    }

    @Test("The send waits until the sale is proven, then uses balances read after it")
    func deliveryWait() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        rig.transport.unprovenChecks = 1

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.transport.events == [
            "pending", "refresh",
            "pending", "sell jeffy", "wait",
            "unproven", "refresh",
            "pending", "send", "wait",
        ])
        let sold = try #require(rig.transport.sells.first)
        let sale = WithdrawSale(
            swapID: sold.swapID,
            fundingIntentID: sold.fundingIntentID,
            source: try PublicKey(base58: sold.source),
            quarks: sold.quarks
        )
        #expect(rig.transport.proofs.map(\.sales) == [[], [sale], [sale]])
        #expect(rig.transport.proofs.allSatisfy { $0.sources == [WithdrawFunds.jeffy] })
        #expect(rig.succeeded)
    }

    @Test("A finished sell that is never proven is never sold again, in this process or the next")
    func deliveryNeverArrives() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        rig.transport.unprovenChecks = .max

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.transport.sells.count == 1)
        #expect(rig.transport.sends.isEmpty)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))

        let relaunched = WithdrawRig(funds: [WithdrawFunds.mixed], sharing: rig)
        await relaunched.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))
        #expect(relaunched.transport.moneyCalls.isEmpty)
        #expect(relaunched.coordinator.state == .failed(.partiallyConverted))

        relaunched.transport.serverStates = rig.transport.serverStates
        relaunched.transport.funds = [WithdrawFunds.mixedDelivered]
        await relaunched.submit(try WithdrawFunds.plan(WithdrawFunds.mixedDelivered, WithdrawFunds.mixedDeliveredAmount))
        #expect(relaunched.transport.moneyCalls == ["send"])
        #expect(relaunched.succeeded)
    }

    @Test("A review from before a sale never sells again once that sale is proven, and finishes the kept send")
    func reviewBeforeSale_sellsNothing() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        rig.transport.unprovenChecks = .max
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.mixed)
        await rig.submit(reviewed)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))

        let relaunched = WithdrawRig(funds: [WithdrawFunds.mixedDelivered], sharing: rig)
        relaunched.transport.serverStates = rig.transport.serverStates
        await relaunched.submit(reviewed)

        // The same withdrawal with its one sale finished is finished, not planned again (finish case
        // `interrupted-all-sold-review-open-while-the-last-sale-finished`): the Dollars held, 4,000,000
        // plus the 5,940,000 the sale delivered, cover the approved send, which goes out as approved.
        #expect(relaunched.transport.sells.isEmpty)
        #expect(relaunched.transport.moneyCalls == ["send"])
        #expect(relaunched.transport.sentQuarks == [reviewed.sendQuarks])
        #expect(relaunched.succeeded)
    }

    @Test("Two sales with only one proven are not topped up with another sale")
    func staggeredCredits_sellNothing() async throws {
        let before = WithdrawFunds.usd(dollars: 0, others: [(WithdrawFunds.speck, 3_010_101), (WithdrawFunds.jeffy, 120_000_000)])
        let rig = WithdrawRig(funds: [before])
        var kept = try WithdrawFunds.kept(before, 100_000_000, startedAt: rig.wall.date)
        kept.sells = kept.authorization.sells.map {
            .init(source: $0.source, quarks: $0.quarks, netQuarks: $0.netQuarks, ids: .generate(), finalizedAt: rig.wall.date)
        }
        try #require(kept.sells.count == 2)
        kept.keepReviewedFees()
        #expect(rig.store.begin(kept, replacing: nil))
        var left = before.holdings
        for sell in kept.sells { left[sell.source, default: 0] -= sell.quarks }
        let swaps = try kept.sells.map { try #require($0.ids.swap) }
        rig.transport.serverStates = [swaps[0]: .finalized, swaps[1]: .submitting]
        let delivered = { (dollars: UInt64) in
            WithdrawFunds.usd(dollars: dollars, tokens: [
                (WithdrawFunds.speck, left[WithdrawFunds.speck] ?? 0),
                (WithdrawFunds.jeffy, left[WithdrawFunds.jeffy] ?? 0),
            ])
        }

        // Both debits show, but only the larger sale's Dollars.
        let partly = delivered(kept.sells.map(\.netQuarks).max()!)
        rig.transport.funds = [partly]
        let topUp = try WithdrawFunds.plan(partly, 100_000_000)
        try #require(!topUp.legs.filter(\.conversion).isEmpty)
        await rig.submit(topUp)
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))

        // Each sale delivered its gross less the 1% fee, so the Dollars show a little under the $100.00: a swipe
        // sized to what they hold sells nothing.
        let fullNet = kept.sells.map(\.netQuarks).reduce(0, +)
        let fully = delivered(fullNet)
        rig.transport.funds = [fully]
        rig.transport.serverStates[swaps[1]] = .finalized
        await rig.submit(try WithdrawFunds.plan(fully, Int64(fullNet)))
        #expect(rig.transport.moneyCalls == ["send"])
        #expect(rig.succeeded)
    }

    /// $1.00 of Dollars and $9.00 of Jeffy: a $5.00 withdrawal sells Jeffy for $4.00.
    private static let oneAndNine = WithdrawFunds.usd(dollars: 1_000_000, others: [(WithdrawFunds.jeffy, 9_000_000)])
    /// `oneAndNine` once that sale delivered.
    private static let oneAndNineSold = WithdrawFunds.settled(oneAndNine, 5_000_000)

    /// What the balances list for Jeffy.
    enum JeffyRow: Sendable {
        case whole, sold, missing
    }

    @Test("An unrelated credit never stands in for an unproven sale, whatever the balances show, across relaunches", arguments: [
        // $3.98 from elsewhere while the $4.00 sale is unproven, before and after its debit shows.
        (3_980_000, .whole),
        (3_980_000, .sold),
        // A deposit as large as the sale, with the sale's debit missing or its row left out.
        (4_000_000, .whole),
        (4_000_000, .missing),
    ] as [(UInt64, JeffyRow)])
    func unrelatedCredit_sellsNothing(credit: UInt64, jeffy: JeffyRow) async throws {
        let rig = WithdrawRig(funds: [Self.oneAndNine])
        rig.transport.unprovenChecks = .max
        await rig.submit(try WithdrawFunds.plan(Self.oneAndNine, 5_000_000))
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.transport.sells.map(\.quarks) == [try WithdrawFunds.sale(WithdrawFunds.jeffy, in: Self.oneAndNine, 5_000_000).tokenQuarks])
        let kept = try #require(rig.store.attempt)

        let row: UInt64? = switch jeffy {
        case .whole: Self.oneAndNine.holdings[WithdrawFunds.jeffy]
        case .sold: Self.oneAndNineSold.holdings[WithdrawFunds.jeffy]
        case .missing: nil
        }
        let credited = WithdrawFunds.usd(dollars: 1_000_000 + credit, tokens: row.map { [(WithdrawFunds.jeffy, $0)] } ?? [])
        for _ in 0..<2 {
            let next = WithdrawRig(funds: [credited], sharing: rig)
            next.transport.serverStates = rig.transport.serverStates.mapValues { _ in .submitting }
            // A review from before the credit, then one that counts it.
            await next.submit(try WithdrawFunds.plan(Self.oneAndNine, 5_000_000))
            await next.submit(try WithdrawFunds.plan(credited, 5_000_000))
            #expect(next.transport.moneyCalls.isEmpty)
            #expect(next.coordinator.state == .failed(.partiallyConverted))
            #expect(next.store.attempt == kept)
        }
    }

    @Test("A proven sale pays for the approved amount only, never for a larger withdrawal that sells more")
    func provenSale_neverGrowsTheWithdrawal() async throws {
        let rig = WithdrawRig(funds: [Self.oneAndNine])
        await rig.submit(try WithdrawFunds.plan(Self.oneAndNine, 5_000_000))
        #expect(rig.transport.sells.count == 1)

        let credited = Self.oneAndNineSold
        // The $4.00 sale delivered $3.96 after its 1% fee, so the $1.00 held is $4.96.
        #expect(credited.holdings[WithdrawEntryFunds.dollarsID] == 4_960_000)
        let next = WithdrawRig(funds: [credited], sharing: rig)
        next.transport.serverStates = rig.transport.serverStates
        await next.submit(try WithdrawFunds.plan(credited, 8_000_000))
        #expect(next.transport.moneyCalls.isEmpty)
        #expect(next.coordinator.state == .failed(.partiallyConverted))

        await next.submit(try WithdrawFunds.plan(credited, 4_960_000))
        #expect(next.transport.moneyCalls == ["send"])
        #expect(next.succeeded)
    }

    @Test("Balances with no row for the sold currency prove no sale")
    func missingSource_sendsNothing() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        let missing = WithdrawFunds.usd(dollars: 10_000_000)
        rig.transport.funds = [missing]
        rig.transport.accountsError = WithdrawTransportError.accountsUntracked
        rig.transport.events = []
        await rig.submit(try WithdrawFunds.plan(missing))

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
    }

    @Test("A sale that is never proven is not sold again after 601 seconds, even once more of it is held")
    func unprovenSale_after601Seconds_sellsNothing() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        rig.transport.unprovenChecks = .max
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))
        #expect(rig.transport.sells.count == 1)

        rig.wall.date += 601
        let refilled = WithdrawFunds.usd(dollars: 4_000_000, others: [(WithdrawFunds.jeffy, 25_000_000)])
        rig.transport.funds = [refilled]
        await rig.submit(try WithdrawFunds.plan(refilled))

        #expect(rig.transport.sells.count == 1)
        #expect(rig.transport.sends.isEmpty)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
    }

    // MARK: Duplicates

    @Test("A second swipe while one runs starts no second send")
    func duplicateSubmit() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], callTimeout: .seconds(2))
        rig.transport.holdSend = true
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)

        let first = Task { await rig.submit(reviewed) }
        try await WithdrawRig.until { rig.transport.heldSend != nil }
        let second = Task { await rig.submit(reviewed) }
        for _ in 0..<20 { await Task.yield() }
        rig.transport.heldSend?.resume()
        await first.value
        await second.value

        #expect(rig.transport.sends.count == 1)
        #expect(rig.transport.tracked.count == 1)
    }

    @Test("A kept send that finalizes under a new swipe ends it with no receipt, no failure and no second send")
    func keptSendFinalized() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        var kept = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, startedAt: rig.wall.date)
        kept.send = .init(ids: ids, mayLand: true)
        #expect(rig.store.begin(kept, replacing: nil))
        rig.transport.serverStates[ids.swap!] = .funding

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.transport.tracked.map(\.successful) == [true])
        #expect(rig.coordinator.state == .superseded)
        #expect(rig.store.attempt == nil)
        #expect(!rig.coordinator.blocksRepeat)
    }

    @Test("A kept send whose call never went out is sent under new ids")
    func keptSend_neverCalled_usesNewIDs() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        var kept = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, startedAt: rig.wall.date)
        kept.send = .init(ids: ids)
        #expect(rig.store.begin(kept, replacing: nil))

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        let sent = try #require(rig.transport.sends.first)
        #expect(rig.transport.sends.count == 1)
        #expect(sent.swapID != ids.swap)
        #expect(sent.fundingIntentID != ids.fundingIntent)
        #expect(rig.succeeded)
    }

    @Test("A different send that may still land holds the new swipe at 4.2")
    func otherSendMayLand() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        var kept = try WithdrawFunds.kept(WithdrawFunds.dollarsOnly, 5_000_000, startedAt: rig.wall.date - 10)
        kept.send = .init(ids: .generate(), mayLand: true)
        #expect(rig.store.begin(kept, replacing: nil))

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.coordinator.state == .stillProcessing)
    }

    // MARK: Unknown outcomes

    @Test("A send that times out unread opens 4.2, and Check Status only reads")
    func sendTimeout() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.sendLands = false
        rig.transport.unanswered = [.send]

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))
        #expect(rig.coordinator.state == .stillProcessing)
        #expect(rig.transport.tracked.isEmpty)

        rig.transport.events = []
        await rig.coordinator.checkStatus()
        #expect(rig.transport.events == ["pending", "state"])
        #expect(rig.coordinator.state == .stillProcessing)

        let swapID = try #require(rig.store.attempt?.send?.ids.swap)
        rig.transport.serverStates[swapID] = .finalized
        await rig.coordinator.checkStatus()
        await rig.coordinator.checkStatus()

        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.transport.sends.count == 1)
        #expect(rig.transport.tracked.map(\.successful) == [true])
        guard case .succeeded(let receipt) = rig.coordinator.state else {
            Issue.record("Expected success, got \(rig.coordinator.state)")
            return
        }
        #expect(receipt.celebrate)
    }

    @Test("Resume draws the outcome with no haptic and submits nothing")
    func resumeNoHaptic() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.sendLands = false
        rig.transport.unanswered = [.send]
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))
        let swapID = try #require(rig.store.attempt?.send?.ids.swap)
        rig.transport.serverStates[swapID] = .finalized
        rig.transport.events = []

        await rig.coordinator.resume()

        #expect(rig.transport.moneyCalls.isEmpty)
        guard case .succeeded(let receipt) = rig.coordinator.state else {
            Issue.record("Expected success, got \(rig.coordinator.state)")
            return
        }
        #expect(!receipt.celebrate)
    }

    @Test("A send the server failed reads back as 4.3c")
    func checkStatusFailedSend() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.sendLands = false
        rig.transport.unanswered = [.send]
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))
        let swapID = try #require(rig.store.attempt?.send?.ids.swap)
        rig.transport.serverStates[swapID] = .failed

        await rig.coordinator.checkStatus()

        #expect(rig.coordinator.state == .failed(.couldNotComplete))
        #expect(rig.transport.tracked.map(\.successful) == [false])
    }

    @Test("4.2 opens 30 seconds after the swipe in wall-clock time")
    func thirtySecondClock() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly], callTimeout: .seconds(2))
        rig.transport.holdSend = true
        let reviewed = try WithdrawFunds.plan(WithdrawFunds.dollarsOnly)

        let run = Task { await rig.submit(reviewed) }
        try await WithdrawRig.until { rig.transport.heldSend != nil }
        #expect(rig.submitting)
        rig.wall.date += 29
        rig.coordinator.refreshClock()
        #expect(rig.submitting)
        rig.wall.date += 1
        rig.coordinator.refreshClock()
        #expect(rig.coordinator.state == .stillProcessing)

        rig.transport.heldSend?.resume()
        await run.value
        #expect(rig.succeeded)
    }

    @Test("A sell still in flight at the wait bound opens 4.2 before any send")
    func delayedSell() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        rig.transport.unanswered = [.wait]

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.transport.sends.isEmpty)
        #expect(rig.coordinator.state == .stillProcessing)
    }

    @Test("An unknown send after a finished sell routes to 4.2 ahead of 4.3d")
    func unknownBeforePartial() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        rig.transport.sendLands = false
        rig.transport.unanswered = [.send]

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.coordinator.state == .stillProcessing)
    }

    // MARK: Retries

    @Test("A swipe funds a kept unfunded sell by its id, never an unrelated swap, and never sells it again")
    func keptCreatedSell() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        let jeffy = try PublicKey(base58: WithdrawFunds.jeffy)
        let ids = WithdrawSubmissionStore.KeptIDs.generate()
        var kept = try WithdrawFunds.kept(WithdrawFunds.mixed, startedAt: rig.wall.date)
        let sale = try WithdrawFunds.sale(WithdrawFunds.jeffy, in: WithdrawFunds.mixed)
        kept.sells = [.init(source: sale.source, quarks: sale.tokenQuarks, netQuarks: sale.deliveredQuarks, ids: ids, mayLand: true)]
        kept.authorization.keepSignedFees([sale.source: sale.soldQuarks - sale.deliveredQuarks])
        kept.reported = true
        #expect(rig.store.begin(kept, replacing: nil))
        func created(_ swapID: SwapId, funding: PublicKey) -> PendingWithdrawSwap {
            PendingWithdrawSwap(
                swapID: swapID, state: .created, fundingIntentID: funding, fromMint: jeffy, toMint: .usdf,
                destinationOwner: nil, amountQuarks: sale.tokenQuarks, feeQuarks: 0
            )
        }
        rig.transport.pending = [
            created(.generate(), funding: .generate()!),
            created(ids.swap!, funding: ids.fundingIntent!),
        ]
        rig.transport.serverStates[ids.swap!] = .created

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        // Funding moved the balances, so the reviewed allocation no longer holds: review again.
        #expect(rig.transport.funded.map(\.swapID) == [ids.swap!])
        #expect(rig.transport.funded.map(\.fundingIntentID) == [ids.fundingIntent!])
        #expect(rig.transport.sells.isEmpty)
        #expect(rig.transport.sends.isEmpty)
        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.store.attempt?.sells.map(\.completed) == [true])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixedDelivered, WithdrawFunds.mixedDeliveredAmount))

        #expect(rig.transport.funded.count == 1)
        #expect(rig.transport.sells.isEmpty)
        #expect(rig.transport.sends.count == 1)
        #expect(rig.succeeded)
    }

    @Test("Review Again after a partial failure never sells the converted currency again")
    func partialThenReviewAgain() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.twoSells])
        rig.transport.sellErrors[WithdrawFunds.jeffy] = ErrorSwap.invalidSwap(reasons: [])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.twoSells))

        #expect(rig.coordinator.state == .failed(.partiallyConverted))
        #expect(rig.transport.sends.isEmpty)
        #expect(rig.transport.tracked.map(\.successful) == [false])

        rig.transport.funds = [WithdrawFunds.speckDelivered, WithdrawFunds.twoDelivered]
        // The Speck sale delivered $2.97 of its $3.00, so $9.97 is what the first approval left room to sell for.
        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.speckDelivered, 9_970_000))

        #expect(rig.transport.sells.map(\.source) == [WithdrawFunds.speck, WithdrawFunds.jeffy, WithdrawFunds.jeffy])
        #expect(rig.transport.sends.count == 1)
        #expect(rig.succeeded)
    }

    // MARK: Failure routes (Q43)

    @Test("A failed balance read before any swap asks to swipe again")
    func swipeAgain() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.refreshError = URLError(.notConnectedToInternet)

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.coordinator.state == .failed(.swipeAgain))
        #expect(rig.transport.moneyCalls.isEmpty)
        #expect(rig.transport.reports.count == 1)
        #expect(rig.transport.tracked.map(\.successful) == [false])
    }

    @Test("No fresh rate shows 4.3a and signs nothing")
    func rateUnavailable() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.refreshError = WithdrawTransportError.rateUnavailable

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.coordinator.state == .failed(.rateUnavailable))
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    @Test("A stale pin at the first sell shows 4.3a")
    func stalePinAtSell() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed])
        rig.transport.sellErrors[WithdrawFunds.jeffy] = WithdrawTransportError.rateUnavailable

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.coordinator.state == .failed(.rateUnavailable))
        #expect(rig.transport.sends.isEmpty)
    }

    @Test("Balances that changed since review show 4.3b, with no swap started")
    func balanceChanged() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.usd(dollars: 4_000_000, others: [(WithdrawFunds.jeffy, 5_000_000)])])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.coordinator.state == .failed(.balanceChanged))
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    @Test("A quote that moved since review is never sent silently")
    func quoteMoved() async throws {
        // Same balances, a higher fee: the amount still clears the fee, but less arrives.
        let rig = WithdrawRig(funds: [WithdrawFunds.usd(dollars: 20_000_000, feeMicros: 500_000)])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.coordinator.state == .failed(.feeChanged))
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    @Test("A fee raised to the amount shows 2.10 with Enter Another Amount")
    func feeExceedsAmount() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.usd(dollars: 20_000_000, feeMicros: 1_000_000)])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly, 1_000_000))

        #expect(rig.coordinator.state == .failed(.feeExceedsAmount(onlyDone: false, feeText: "$1.00")))
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    @Test("A fee raised to the whole balance shows 2.10 with only Done")
    func feeExceedsBalance() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.usd(dollars: 1_000_000, feeMicros: 1_000_000)])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.usd(dollars: 1_000_000), 1_000_000))

        #expect(rig.coordinator.state == .failed(.feeExceedsAmount(onlyDone: true, feeText: "$1.00")))
        #expect(rig.transport.moneyCalls.isEmpty)
    }

    @Test("A failed send with nothing converted shows 4.3c")
    func sendFailed() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.failWaits = .all

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.coordinator.state == .failed(.couldNotComplete))
        #expect(rig.transport.tracked.map(\.successful) == [false])
    }

    @Test("A failed send after a finished sell shows 4.3d")
    func sendFailedAfterSell() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        rig.transport.failWaits = .sends

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.coordinator.state == .failed(.partiallyConverted))
    }

    @Test("A send the server refused asks to swipe again")
    func sendRefused() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.sendError = ErrorSwap.invalidSwap(reasons: [])

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.coordinator.state == .failed(.swipeAgain))
        let send = try #require(rig.store.attempt?.send)
        #expect(!send.mayLand)
    }

    @Test("The send carries the reviewed fee, and a fee or balance changed at signing shows 4.3b")
    func quoteChangedAtSend() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.dollarsOnly])
        rig.transport.sendError = WithdrawTransportError.quoteChanged

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.dollarsOnly))

        #expect(rig.transport.sentFees == [250_000])
        #expect(rig.coordinator.state == .failed(.balanceChanged))
        let send = try #require(rig.store.attempt?.send)
        #expect(!send.mayLand)
    }

    @Test("A fee or balance changed at signing after a finished sell shows 4.3d")
    func quoteChangedAfterSell() async throws {
        let rig = WithdrawRig(funds: [WithdrawFunds.mixed, WithdrawFunds.mixedDelivered])
        rig.transport.sendError = WithdrawTransportError.quoteChanged

        await rig.submit(try WithdrawFunds.plan(WithdrawFunds.mixed))

        #expect(rig.coordinator.state == .failed(.partiallyConverted))
    }
}
