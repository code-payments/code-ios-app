//
//  AccessKeyPaymentHoldsTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// Spec "Pass-through payments" rows 3–3n, as the per-account hold layer applies them.
@Suite("Access Key payment holds")
@MainActor
struct AccessKeyPaymentHoldsTests {

    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)

        func advance(minutes: Double) {
            now = now.addingTimeInterval(minutes * 60)
        }
    }

    private final class Counter {
        var count = 0
    }

    @MainActor
    private struct Harness {
        let holds: AccessKeyPaymentHolds
        let store: MemoryAccessKeyHoldStore
        let server: FakeAccessKeyHoldServer
        let clock: Clock
        let sleeper: ManualSleeper
        let prompts: Counter

        /// The stored hold for `requestID`.
        func stored(_ requestID: PaymentRequestID) -> AccessKeyHold? {
            store.holds.values.first {
                $0.account == AccessKeyPaymentHoldsTests.account.base58 && $0.requestID == requestID.data
            }
        }
    }

    private static let account = PublicKey.mock
    private static let requestA = PaymentRequestID(data: Data([1]))
    private static let requestB = PaymentRequestID(data: Data([2]))

    private func make(
        account: PublicKey = Self.account,
        store: MemoryAccessKeyHoldStore = MemoryAccessKeyHoldStore(),
        server: FakeAccessKeyHoldServer = FakeAccessKeyHoldServer(),
        clock: Clock = Clock(),
        prompts: Counter = Counter()
    ) -> Harness {
        let sleeper = ManualSleeper()
        let holds = AccessKeyPaymentHolds(
            account: account,
            store: store,
            now: { clock.now },
            sleep: { await sleeper.sleep($0) }
        )
        holds.attach(server: server)
        holds.onEligible = { prompts.count += 1 }
        return Harness(holds: holds, store: store, server: server, clock: clock, sleeper: sleeper, prompts: prompts)
    }

    /// The same store, server and clock after a process kill.
    private func relaunch(_ harness: Harness) -> Harness {
        make(store: harness.store, server: harness.server, clock: harness.clock, prompts: harness.prompts)
    }

    // MARK: - Row 3 -

    @Test("Row 3: a direct Apple Pay payment that empties the wallet doesn't prompt")
    func row3_directPayment_noPrompt() async {
        let h = make()
        h.holds.begin(Self.requestA)
        h.holds.paymentDidSucceed(Self.requestA)
        await h.sleeper.wakeAll()

        #expect(h.prompts.count == 0)
        #expect(!h.holds.isHolding)
        #expect(h.store.holds.isEmpty)
    }

    // MARK: - Item 9: resolve rules and the timeout -

    @Test("Row 3d: a send that times out keeps holding until the server shows it paid")
    func row3d_sendTimesOut_holdsUntilPaid() async {
        let h = make()
        h.holds.begin(Self.requestA)
        await h.holds.paymentDidStop(Self.requestA)

        #expect(h.stored(Self.requestA)?.isOpen == true)

        h.clock.advance(minutes: 5)
        h.server.status = AccessKeyHoldPaymentStatus(intentStatus: .alreadyPaid, payerRecordPaid: true, requestState: .open)
        await h.holds.requestDidRefresh(Self.requestA)
        await h.sleeper.wakeAll()

        #expect(h.prompts.count == 0)
        #expect(h.store.holds.isEmpty)
    }

    @Test("Row 3e: a failed payment with the money left holds 10 min after the last Pay tap, then prompts")
    func row3e_failedPayment_timesOutAfterTenMinutes() async {
        let h = make()
        h.server.balanceResult = [5]
        h.holds.begin(Self.requestA)
        await h.holds.paymentDidStop(Self.requestA)

        h.clock.advance(minutes: 9)
        await h.holds.appDidBecomeActive()
        await h.sleeper.wakeAll()
        #expect(h.stored(Self.requestA)?.isOpen == true)
        #expect(h.prompts.count == 0)

        h.clock.advance(minutes: 1)
        await h.sleeper.wakeAll()
        #expect(h.stored(Self.requestA)?.resolution == .timedOut)
        await h.sleeper.wakeAll()
        #expect(h.prompts.count == 1)
        #expect(h.store.holds.isEmpty)
    }

    @Test("Round 5 item 6: a declined charge resolves paid when the server says the request was already paid")
    func declinedCharge_alreadyPaid_resolvesPaid() async {
        let h = make()
        h.server.status = AccessKeyHoldPaymentStatus(intentStatus: .alreadyPaid, payerRecordPaid: false, requestState: .open)
        h.holds.begin(Self.requestA)
        h.holds.setCharge(.declined, for: Self.requestA)
        await h.holds.paymentDidStop(Self.requestA)

        #expect(h.stored(Self.requestA)?.resolution == .paid)
    }

    @Test("Round 5 item 6: a declined charge resolves not charged when the server can't be asked")
    func declinedCharge_serverUnreachable_resolvesNotCharged() async {
        let h = make()
        h.server.status = AccessKeyHoldPaymentStatus(intentStatus: nil, payerRecordPaid: false, requestState: .unknown)
        h.holds.begin(Self.requestA)
        h.holds.setCharge(.declined, for: Self.requestA)
        await h.holds.paymentDidStop(Self.requestA)

        #expect(h.stored(Self.requestA)?.resolution == .notCharged)
    }

    @Test("Row 3j: a second Pay tap 8 min after a failure restarts the 10 min")
    func row3j_secondTap_restartsDeadline() async {
        let h = make()
        h.holds.begin(Self.requestA)
        await h.holds.paymentDidStop(Self.requestA)

        h.clock.advance(minutes: 8)
        h.holds.begin(Self.requestA)
        await h.holds.paymentDidStop(Self.requestA)

        h.clock.advance(minutes: 4)
        await h.holds.appDidBecomeActive()
        #expect(h.stored(Self.requestA)?.isOpen == true)

        h.clock.advance(minutes: 6)
        await h.holds.appDidBecomeActive()
        #expect(h.stored(Self.requestA)?.resolution == .timedOut)
    }

    @Test("Row 3n: a hold past its deadline asks the server first, and ALREADY_PAID resolves it paid")
    func row3n_pastDeadline_alreadyPaid() async {
        let h = make()
        h.holds.begin(Self.requestA)
        h.clock.advance(minutes: 20)
        h.server.status = AccessKeyHoldPaymentStatus(intentStatus: .alreadyPaid, payerRecordPaid: false, requestState: .open)

        await h.holds.appDidBecomeActive()

        #expect(h.stored(Self.requestA)?.resolution == .paid)
    }

    @Test("Row 3l: a top-up that takes 12 min to land keeps holding while its record exists")
    func row3l_slowTopUp_keepsHolding() async {
        let h = make()
        h.holds.begin(Self.requestA)
        h.store.pendingTopUps.insert(Self.requestA.data)

        h.clock.advance(minutes: 11)
        await h.holds.appDidBecomeActive()
        #expect(h.stored(Self.requestA)?.isOpen == true)

        h.clock.advance(minutes: 1)
        h.store.pendingTopUps.remove(Self.requestA.data)
        h.holds.renew(Self.requestA)
        h.holds.paymentDidSucceed(Self.requestA)
        await h.sleeper.wakeAll()

        #expect(h.prompts.count == 0)
        #expect(h.store.holds.isEmpty)
    }

    @Test("Row 3f: resolving one account's hold never ends another account's or request's")
    func row3f_holdsAreIndependent() async throws {
        let store = MemoryAccessKeyHoldStore()
        let clock = Clock()
        let a = make(store: store, clock: clock)
        let b = make(account: .usdcAuthority, store: store, clock: clock)
        a.holds.begin(Self.requestA)
        a.holds.begin(Self.requestB)
        b.holds.begin(Self.requestA)

        a.holds.paymentDidSucceed(Self.requestA)
        await a.sleeper.wakeAll()

        #expect(a.holds.isHolding)
        #expect(a.stored(Self.requestB)?.isOpen == true)
        #expect(b.holds.isHolding)
        #expect(try store.accessKeyHolds(account: PublicKey.usdcAuthority.base58).count == 1)
    }

    @Test("A request refresh made by a resolve attempt doesn't start a second attempt")
    func attempt_refreshDuringAttempt_asksOnce() async {
        let h = make()
        h.holds.begin(Self.requestA)
        h.server.onStatus = { [holds = h.holds] in
            await holds.requestDidRefresh(Self.requestA)
        }

        await h.holds.paymentDidStop(Self.requestA)

        #expect(h.server.statusCalls == 1)
    }

    // MARK: - Abandoned pending top-up -

    private func topUp(
        orderRef: String = "ref-1",
        authorized: Bool = true,
        orderID: String? = "order-1",
        placedAt: Date
    ) -> CollectionFundingStore.PendingTopUp {
        CollectionFundingStore.PendingTopUp(
            orderRef: orderRef,
            amountUSD: 10,
            baselineUSD: 5,
            placedAt: placedAt,
            authorized: authorized,
            payingCurrency: nil,
            orderID: orderID
        )
    }

    @Test("An abandoned top-up whose Dollars landed clears at the next attempt, moves the anchor, then times out")
    func abandonedTopUp_landed_clearsAndMovesAnchor() async throws {
        let h = make()
        h.holds.begin(Self.requestA)
        h.store.topUpRecords[Self.requestA.data] = topUp(placedAt: h.clock.now)

        h.clock.advance(minutes: 30)
        h.server.dollars = Decimal(string: "14.8")!
        await h.holds.appDidBecomeActive()

        #expect(h.store.pendingTopUp(for: Self.requestA) == nil)
        let hold = try #require(h.stored(Self.requestA))
        #expect(hold.isOpen)
        #expect(hold.anchor == h.clock.now)

        h.clock.advance(minutes: 10)
        await h.holds.appDidBecomeActive()
        #expect(h.stored(Self.requestA)?.resolution == .timedOut)
    }

    @Test("An abandoned top-up whose order failed clears and resolves the hold not charged")
    func abandonedTopUp_orderFailed_resolvesNotCharged() async {
        let h = make()
        h.holds.begin(Self.requestA)
        h.store.topUpRecords[Self.requestA.data] = topUp(placedAt: h.clock.now)
        h.server.dollars = 5
        h.server.failedOrders = ["order-1"]

        h.clock.advance(minutes: 30)
        await h.holds.appDidBecomeActive()

        #expect(h.store.pendingTopUp(for: Self.requestA) == nil)
        #expect(h.stored(Self.requestA)?.resolution == .notCharged)
    }

    @Test("An abandoned top-up neither landed nor known failed stays pending and keeps holding")
    func abandonedTopUp_unsettled_staysPending() async {
        let h = make()
        h.holds.begin(Self.requestA)
        let start = h.clock.now
        h.store.topUpRecords[Self.requestA.data] = topUp(placedAt: start)
        h.server.dollars = Decimal(string: "14.7")!

        h.clock.advance(minutes: 30)
        await h.holds.appDidBecomeActive()

        #expect(h.store.pendingTopUp(for: Self.requestA) != nil)
        #expect(h.stored(Self.requestA)?.isOpen == true)
        #expect(h.stored(Self.requestA)?.anchor == start)
    }

    @Test("A Dollars read that fails leaves an abandoned top-up pending")
    func abandonedTopUp_dollarsReadFails_staysPending() async {
        let h = make()
        h.holds.begin(Self.requestA)
        h.store.topUpRecords[Self.requestA.data] = topUp(placedAt: h.clock.now)
        h.server.dollars = nil

        h.clock.advance(minutes: 30)
        await h.holds.appDidBecomeActive()

        #expect(h.store.pendingTopUp(for: Self.requestA) != nil)
        #expect(h.stored(Self.requestA)?.isOpen == true)
    }

    @Test("A top-up record replaced while its landing check runs isn't cleared")
    func abandonedTopUp_replacedDuringCheck_kept() async {
        let h = make()
        h.holds.begin(Self.requestA)
        h.store.topUpRecords[Self.requestA.data] = topUp(placedAt: h.clock.now)
        h.clock.advance(minutes: 30)
        let replacement = topUp(orderRef: "ref-2", authorized: false, orderID: nil, placedAt: h.clock.now)
        h.server.dollars = 15
        h.server.onDollars = { [store = h.store] in
            store.topUpRecords[Self.requestA.data] = replacement
        }

        await h.holds.appDidBecomeActive()

        #expect(h.store.pendingTopUp(for: Self.requestA) == replacement)
    }

    // MARK: - Item 1: fresh balances -

    @Test("Row 3h: a holding worth less than one cent prompts")
    func row3h_subCentHolding_prompts() async {
        let h = make()
        h.server.balanceResult = [0, 1]
        h.holds.begin(Self.requestA)
        h.holds.paymentDidSucceed(Self.requestA)
        await h.sleeper.wakeAll()

        #expect(h.server.balanceCalls == 1)
        #expect(h.prompts.count == 1)
    }

    @Test("Row 3p: a paid hold that leaves less than one cent of Dollars doesn't prompt")
    func row3p_paidDollarsDust_noPrompt() async {
        let h = make()
        h.server.balanceResult = [0]
        h.server.topUpQuarks = 9_999
        h.holds.begin(Self.requestA)
        h.holds.paymentDidSucceed(Self.requestA)
        await h.sleeper.wakeAll()

        #expect(h.server.balanceCalls == 1)
        #expect(h.prompts.count == 0)
        #expect(!h.holds.isHolding)
    }

    @Test("Row 3p: a paid hold that leaves one cent of Dollars prompts")
    func row3p_paidDollarsOneCent_prompts() async {
        let h = make()
        h.server.balanceResult = [0]
        h.server.topUpQuarks = 10_000
        h.holds.begin(Self.requestA)
        h.holds.paymentDidSucceed(Self.requestA)
        await h.sleeper.wakeAll()

        #expect(h.prompts.count == 1)
    }

    @Test("Row 3p: when one hold paid and another wasn't charged, Dollars dust counts")
    func row3p_mixedOutcomes_dustPrompts() async {
        let h = make()
        h.server.status = AccessKeyHoldPaymentStatus(intentStatus: nil, payerRecordPaid: false, requestState: .unknown)
        h.server.balanceResult = [0]
        h.server.topUpQuarks = 9_999
        h.holds.begin(Self.requestA)
        h.holds.begin(Self.requestB)
        h.holds.paymentDidSucceed(Self.requestA)
        h.holds.setCharge(.declined, for: Self.requestB)
        await h.holds.paymentDidStop(Self.requestB)
        #expect(h.stored(Self.requestB)?.resolution == .notCharged)
        await h.sleeper.wakeAll()

        #expect(h.server.balanceCalls == 1)
        #expect(h.prompts.count == 1)
    }

    @Test("Round 5 item 5: a feed read that stops at the page cap counts as eligible")
    func truncatedFeed_prompts() async {
        let h = make()
        h.server.feedItems = []
        h.server.feedTruncated = true
        h.server.balanceResult = [0]
        h.holds.begin(Self.requestA)
        h.holds.paymentDidSucceed(Self.requestA)
        await h.sleeper.wakeAll()

        #expect(h.prompts.count == 1)
        #expect(!h.holds.isHolding)
    }

    @Test("Row 3g: a failed end-of-hold fetch keeps the hold and reruns on the next foreground")
    func row3g_failedFetch_rerunsOnForeground() async {
        let h = make()
        h.server.balanceResult = nil
        h.holds.begin(Self.requestA)
        h.holds.paymentDidSucceed(Self.requestA)
        await h.sleeper.wakeAll()

        #expect(h.prompts.count == 0)
        #expect(h.holds.isHolding)
        #expect(h.stored(Self.requestA) != nil)

        h.server.balanceResult = [5]
        await h.holds.appDidBecomeActive()

        #expect(h.prompts.count == 1)
        #expect(h.store.holds.isEmpty)
    }

    // MARK: - Item 8: the feed after the cursor -

    @Test("Row 3c: a transfer received and spent during the hold prompts after it resolves")
    func row3c_receivedAndSpent_prompts() async {
        let h = make()
        let cursor = PublicKey.usdcAuthority
        h.server.activityID = cursor
        h.holds.begin(Self.requestA)
        h.server.feedItems = [
            AccessKeyFunding.FeedItem(kind: .received, isCompleted: true, date: h.clock.now, isAfterCursor: true),
        ]
        h.holds.paymentDidSucceed(Self.requestA)
        await h.sleeper.wakeAll()

        #expect(h.server.feedCursors == [cursor])
        #expect(h.prompts.count == 1)
    }

    @Test("Row 3c: with the cursor lost, a transfer received since 60 s before the hold started counts")
    func row3c_lostCursor_usesStartGrace() async {
        let h = make()
        h.holds.begin(Self.requestA)
        h.server.feedItems = [
            AccessKeyFunding.FeedItem(kind: .received, isCompleted: true, date: h.clock.now.addingTimeInterval(-30), isAfterCursor: false),
        ]
        h.holds.paymentDidSucceed(Self.requestA)
        await h.sleeper.wakeAll()

        #expect(h.server.feedCursors == [nil])
        #expect(h.prompts.count == 1)
    }

    // MARK: - Item 7: holds outlive the process -

    @Test("A hold written before a kill is restored at launch")
    func relaunch_restoresHold() {
        let h = make()
        h.holds.begin(Self.requestA)

        let relaunched = relaunch(h)

        #expect(relaunched.holds.isHolding)
    }

    @Test("A hold read that fails at launch holds, owes nothing, and reads again on a foreground inside the retry window")
    func relaunch_failedRead_holdsUntilReadSucceeds() async {
        let h = make()
        h.server.balanceResult = [5]
        h.holds.begin(Self.requestA)
        h.holds.paymentDidSucceed(Self.requestA)
        h.store.failsReads = true

        let relaunched = relaunch(h)
        #expect(relaunched.holds.isHolding)

        await relaunched.holds.appDidBecomeActive()
        #expect(relaunched.holds.isHolding)
        #expect(h.server.feedCursors.isEmpty)
        #expect(h.prompts.count == 0)

        h.store.failsReads = false
        await relaunched.holds.appDidBecomeActive()
        await relaunched.sleeper.wakeAll()
        #expect(h.prompts.count == 1)
        #expect(!relaunched.holds.isHolding)
    }

    @Test("A hold begun while the stored holds are unread is kept beside them once the read succeeds")
    func failedRead_holdBegunMeanwhile_merged() async {
        let h = make()
        h.holds.begin(Self.requestA)
        h.store.failsReads = true
        let relaunched = relaunch(h)

        relaunched.holds.begin(Self.requestB)
        h.store.failsReads = false
        await relaunched.holds.appDidBecomeActive()

        #expect(Set(relaunched.holds.holds.map(\.requestID)) == [Self.requestA.data, Self.requestB.data])
    }

    @Test("A successful read of no holds stops holding")
    func failedRead_thenEmptyRead_stopsHolding() async {
        let h = make()
        h.store.failsReads = true
        let relaunched = relaunch(h)
        #expect(relaunched.holds.isHolding)

        h.store.failsReads = false
        await relaunched.holds.appDidBecomeActive()

        #expect(!relaunched.holds.isHolding)
    }

    @Test("ak-hold-04: a hold store still unreadable after the read retries is read as no holds")
    func failedRead_afterRetries_readsAsNoHolds() async {
        let h = make()
        h.holds.begin(Self.requestA)
        h.store.failsReads = true
        let relaunched = relaunch(h)
        var lateReads = 0
        relaunched.holds.onLateRead = { lateReads += 1 }
        #expect(relaunched.holds.isHolding)

        for _ in 0..<5 { await relaunched.sleeper.wakeAll() }

        #expect(!relaunched.holds.isHolding)
        #expect(relaunched.holds.holds.isEmpty)
        #expect(lateReads == 1)
    }

    @Test("ak-hold-04: a read retry that succeeds runs the owed check without a foreground")
    func failedRead_retrySucceeds_runsCheck() async {
        let h = make()
        h.server.balanceResult = [5]
        h.holds.begin(Self.requestA)
        h.holds.paymentDidSucceed(Self.requestA)
        h.store.failsReads = true
        let relaunched = relaunch(h)

        h.store.failsReads = false
        await relaunched.sleeper.wakeAll()
        await relaunched.sleeper.wakeAll()

        #expect(h.prompts.count == 1)
        #expect(!relaunched.holds.isHolding)
    }

    @Test("Row 3b: a kill after the charge holds while unknown, then prompts only if the check finds money")
    func row3b_killAfterCharge() async {
        let h = make()
        h.holds.begin(Self.requestA)
        h.store.pendingTopUps.insert(Self.requestA.data)

        h.clock.advance(minutes: 2)
        let relaunched = relaunch(h)
        await relaunched.holds.appDidBecomeActive()
        #expect(relaunched.holds.isHolding)
        #expect(relaunched.stored(Self.requestA)?.isOpen == true)

        h.server.status = AccessKeyHoldPaymentStatus(intentStatus: .ok, payerRecordPaid: true, requestState: .completed)
        h.server.balanceResult = [5]
        await relaunched.holds.requestDidRefresh(Self.requestA)
        await relaunched.sleeper.wakeAll()

        #expect(h.prompts.count == 1)
        #expect(h.store.holds.isEmpty)
    }

    @Test("Row 3i: the top-up landed and the send failed; relaunched 15 min later with the request open, it prompts")
    func row3i_landedThenKilled_prompts() async {
        let h = make()
        h.holds.begin(Self.requestA)
        h.holds.renew(Self.requestA)

        h.clock.advance(minutes: 15)
        h.server.balanceResult = [5]
        let relaunched = relaunch(h)
        await relaunched.holds.appDidBecomeActive()
        await relaunched.sleeper.wakeAll()

        #expect(h.prompts.count == 1)
        #expect(h.store.holds.isEmpty)
    }

    @Test("Row 3k: relaunched 30 min later, a top-up that resumes and pays doesn't prompt")
    func row3k_resumeAfterThirtyMinutes() async {
        let h = make()
        h.holds.begin(Self.requestA)
        h.store.pendingTopUps.insert(Self.requestA.data)

        h.clock.advance(minutes: 30)
        let relaunched = relaunch(h)
        await relaunched.holds.appDidBecomeActive()
        #expect(relaunched.stored(Self.requestA)?.isOpen == true)

        relaunched.holds.begin(Self.requestA)
        h.store.pendingTopUps.remove(Self.requestA.data)
        relaunched.holds.paymentDidSucceed(Self.requestA)
        await relaunched.sleeper.wakeAll()

        #expect(h.prompts.count == 0)
        #expect(h.store.holds.isEmpty)
    }

    @Test("A resume after a relaunch moves the anchor and keeps the hold's start and feed cursor")
    func resumeAfterRelaunch_movesAnchorOnly() throws {
        let h = make()
        h.server.activityID = PublicKey.mock
        h.holds.begin(Self.requestA)
        let original = try #require(h.stored(Self.requestA))

        h.clock.advance(minutes: 15)
        h.server.activityID = nil
        let relaunched = relaunch(h)
        relaunched.holds.begin(Self.requestA)

        let resumed = try #require(relaunched.stored(Self.requestA))
        #expect(resumed.anchor == h.clock.now)
        #expect(resumed.start == original.start)
        #expect(resumed.cursor == original.cursor)
        #expect(resumed.cursor != nil)
    }

    // MARK: - Capped -

    private static let failing = AccessKeyHoldPaymentStatus(intentStatus: nil, payerRecordPaid: false, requestState: .unknown)

    @Test("Capped: an open request with a pending top-up times out at 1 hour after the anchor, not before")
    func resolve_pendingTopUp_capsAtOneHour() {
        func resolve(_ sinceAnchor: TimeInterval) -> AccessKeyFunding.Resolution {
            AccessKeyFunding.resolve(
                intentStatus: nil,
                payerRecordPaid: false,
                charge: .authorized,
                requestState: .open,
                topUpPending: true,
                sinceAnchor: sinceAnchor
            )
        }
        #expect(resolve(3599) == .unknown)
        #expect(resolve(3600) == .timedOut)
    }

    @Test("Row 3o: a pending top-up whose server calls never answer ends at the cap, prompts if funded, and keeps the record")
    func row3o_pendingTopUp_hungCalls_resolvesAtCap() async {
        let h = make()
        let hang = ManualSleeper()
        h.server.balanceResult = [5]
        h.server.onDollars = { await hang.sleep(0) }
        h.server.onStatus = { await hang.sleep(0) }
        h.holds.begin(Self.requestA)
        h.store.topUpRecords[Self.requestA.data] = topUp(placedAt: h.clock.now)
        let stuck = Task { await h.holds.paymentDidStop(Self.requestA) }
        await settleHoldTasks()

        h.clock.advance(minutes: 60)
        await h.sleeper.wakeAll()
        #expect(h.stored(Self.requestA)?.resolution == .timedOut)

        await h.sleeper.wakeAll()
        #expect(h.prompts.count == 1)
        #expect(!h.holds.isHolding)
        #expect(h.store.pendingTopUp(for: Self.requestA) != nil)

        // The Dollars read, then the status read the attempt would make if the hold were open.
        await hang.wakeAll()
        await hang.wakeAll()
        await stuck.value
        #expect(!h.holds.isHolding)
    }

    @Test("Row 3o: a foreground past the cap ends the hold while an earlier attempt's call still hangs")
    func row3o_foregroundPastCap_resolvesBesideHungAttempt() async {
        let h = make()
        let hang = ManualSleeper()
        h.server.onDollars = { await hang.sleep(0) }
        h.server.onStatus = { await hang.sleep(0) }
        h.holds.begin(Self.requestA)
        h.store.topUpRecords[Self.requestA.data] = topUp(placedAt: h.clock.now)
        let stuck = Task { await h.holds.paymentDidStop(Self.requestA) }
        await settleHoldTasks()

        h.clock.advance(minutes: 60)
        await h.holds.appDidBecomeActive()
        #expect(h.stored(Self.requestA)?.resolution == .timedOut)
        #expect(h.store.pendingTopUp(for: Self.requestA) != nil)

        await hang.wakeAll()
        await hang.wakeAll()
        await stuck.value
    }

    @Test("Row 3o: a pending top-up whose server calls fail keeps holding under 1 hour and ends at it")
    func row3o_pendingTopUp_failingCalls_holdsUntilCap() async {
        let h = make()
        h.server.balanceResult = [5]
        h.server.dollars = nil
        h.server.status = Self.failing
        h.holds.begin(Self.requestA)
        h.store.topUpRecords[Self.requestA.data] = topUp(placedAt: h.clock.now)
        await h.holds.paymentDidStop(Self.requestA)

        h.clock.advance(minutes: 59)
        await h.holds.appDidBecomeActive()
        await h.sleeper.wakeAll()
        #expect(h.stored(Self.requestA)?.isOpen == true)
        #expect(h.prompts.count == 0)

        h.clock.advance(minutes: 1)
        await h.sleeper.wakeAll()
        #expect(h.stored(Self.requestA)?.resolution == .timedOut)
        await h.sleeper.wakeAll()
        #expect(h.prompts.count == 1)
        #expect(h.store.pendingTopUp(for: Self.requestA) != nil)
    }

    @Test("Row 3o: resuming the pending top-up after the cap starts a new hold anchored at the resume")
    func row3o_resumeAfterCap_startsNewHold() async throws {
        let h = make()
        h.server.dollars = nil
        h.server.status = Self.failing
        h.holds.begin(Self.requestA)
        h.store.topUpRecords[Self.requestA.data] = topUp(placedAt: h.clock.now)
        h.clock.advance(minutes: 60)
        await h.holds.appDidBecomeActive()
        await h.sleeper.wakeAll()
        #expect(!h.holds.isHolding)

        h.clock.advance(minutes: 5)
        h.holds.begin(Self.requestA)
        let resumed = try #require(h.stored(Self.requestA))
        #expect(resumed.isOpen)
        #expect(resumed.anchor == h.clock.now)

        h.clock.advance(minutes: 59)
        await h.holds.appDidBecomeActive()
        #expect(h.stored(Self.requestA)?.isOpen == true)

        h.clock.advance(minutes: 1)
        await h.holds.appDidBecomeActive()
        #expect(h.stored(Self.requestA)?.resolution == .timedOut)
    }

    @Test("Row 3o: a hold with a pending top-up restored past its cap resolves at the first attempt")
    func row3o_restoredPastCap_resolvesAtFirstAttempt() async {
        let store = MemoryAccessKeyHoldStore()
        let clock = Clock()
        let anchor = clock.now
        store.setAccessKeyHold(AccessKeyHold(
            account: Self.account.base58,
            requestID: Self.requestA.data,
            start: anchor,
            anchor: anchor,
            cursor: nil,
            charge: .authorized,
            resolvedAt: nil,
            resolution: nil
        ))
        store.topUpRecords[Self.requestA.data] = topUp(placedAt: anchor)
        clock.advance(minutes: 61)
        let server = FakeAccessKeyHoldServer()
        server.dollars = nil
        server.status = Self.failing
        let h = make(store: store, server: server, clock: clock)

        await h.holds.appDidBecomeActive()

        #expect(h.stored(Self.requestA)?.resolution == .timedOut)
        #expect(store.pendingTopUp(for: Self.requestA) != nil)
    }

    // MARK: - Bounded end-of-hold check -

    @Test("A feed read that never answers times out, so the next foreground runs the check again")
    func check_hungFeed_timesOutAndReruns() async {
        let h = make()
        h.server.balanceResult = [5]
        let hang = ManualSleeper()
        h.server.onFeed = { await hang.sleep(0) }
        h.holds.begin(Self.requestA)
        h.holds.paymentDidSucceed(Self.requestA)
        await h.sleeper.wakeAll()
        await h.sleeper.wakeAll()
        #expect(h.server.feedCursors.count == 1)

        h.server.onFeed = nil
        await h.holds.appDidBecomeActive()

        #expect(h.server.feedCursors.count == 2)
        #expect(h.prompts.count == 1)
        #expect(!h.holds.isHolding)
        await hang.wakeAll()
        await hang.wakeAll()
    }

    @Test("A balances read that never answers times out, so the next foreground runs the check again")
    func check_hungBalances_timesOutAndReruns() async {
        let h = make()
        h.server.balanceResult = [5]
        let hang = ManualSleeper()
        h.server.onBalances = { await hang.sleep(0) }
        h.holds.begin(Self.requestA)
        h.holds.paymentDidSucceed(Self.requestA)
        await h.sleeper.wakeAll()
        await h.sleeper.wakeAll()
        #expect(h.server.balanceCalls == 1)

        h.server.onBalances = nil
        await h.holds.appDidBecomeActive()

        #expect(h.server.balanceCalls == 2)
        #expect(h.prompts.count == 1)
        #expect(!h.holds.isHolding)
        await hang.wakeAll()
        await hang.wakeAll()
    }

    @Test("ak-hold-04: an end-of-hold check still owed 1 hour after the anchor clears the holds without a foreground")
    func check_owedPastCap_clearsHolds() async {
        let h = make()
        h.server.feedItems = nil
        h.holds.begin(Self.requestA)
        h.holds.paymentDidSucceed(Self.requestA)
        await h.sleeper.wakeAll()
        #expect(h.holds.isHolding)

        h.clock.advance(minutes: 60)
        await h.sleeper.wakeAll()
        await h.sleeper.wakeAll()

        #expect(!h.holds.isHolding)
        #expect(h.stored(Self.requestA) == nil)
        #expect(h.prompts.count == 0)
    }

    @Test("ak-hold-04: an end-of-hold check owed before the cap keeps holding")
    func check_owedUnderCap_holds() async {
        let h = make()
        h.server.feedItems = nil
        h.holds.begin(Self.requestA)
        h.holds.paymentDidSucceed(Self.requestA)
        await h.sleeper.wakeAll()

        h.clock.advance(minutes: 59)
        await h.holds.appDidBecomeActive()
        await h.sleeper.wakeAll()

        #expect(h.holds.isHolding)
        #expect(h.stored(Self.requestA) != nil)
    }

    @Test("ak-hold-04: a feed read that hangs past the cap clears the holds at its timeout")
    func check_hungFeedPastCap_clearsHolds() async {
        let h = make()
        let hang = ManualSleeper()
        h.server.onFeed = { await hang.sleep(0) }
        h.holds.begin(Self.requestA)
        h.holds.paymentDidSucceed(Self.requestA)
        await h.sleeper.wakeAll()

        h.clock.advance(minutes: 60)
        await h.sleeper.wakeAll()
        await h.sleeper.wakeAll()

        #expect(!h.holds.isHolding)
        #expect(h.prompts.count == 0)
        await hang.wakeAll()
        await hang.wakeAll()
    }
}
