//
//  AccessKeyPaymentHolds.swift
//  Flipcash
//

import Foundation
import FlipcashCore
import Logging

nonisolated private let logger = Logger(label: "flipcash.access-key-holds")

/// One pass-through payment hold, kept in the per-user store until its end-of-hold check writes a
/// result.
nonisolated struct AccessKeyHold: Codable, Equatable, Sendable {
    /// The account, in base58, whose funding the hold suppresses.
    let account: String
    /// The request being paid.
    let requestID: Data
    /// When the hold was first written.
    var start: Date
    /// Wall-clock time of the latest Pay tap, top-up resume or top-up landing for the request.
    var anchor: Date
    /// The newest activity id, in base58, when the hold started; nil when it is unknown.
    var cursor: String?
    /// What became of the hold's Apple Pay charge.
    var charge: AccessKeyFunding.Charge
    /// When the hold resolved; nil while it is open.
    var resolvedAt: Date?
    /// How the hold resolved; nil while it is open.
    var resolution: AccessKeyFunding.Resolution?

    /// Whether the hold has not resolved yet.
    var isOpen: Bool { resolvedAt == nil }
}

/// Where pass-through payment holds persist, beside the pending top-up record they outlive.
@MainActor
protocol AccessKeyHoldStoring: AnyObject {
    /// Every hold stored for `account`; throws when any of them can't be read.
    func accessKeyHolds(account: String) throws -> [AccessKeyHold]
    /// Writes `hold`, replacing the one for the same account and request.
    func setAccessKeyHold(_ hold: AccessKeyHold)
    /// Deletes the hold for `account` and `requestID`.
    func removeAccessKeyHold(account: String, requestID: Data)
    /// Whether a top-up ordered for `requestID` hasn't been seen landing yet.
    func hasPendingTopUp(for requestID: PaymentRequestID) -> Bool
    /// The top-up ordered for `requestID` that hasn't been seen landing yet, if any.
    func pendingTopUp(for requestID: PaymentRequestID) -> CollectionFundingStore.PendingTopUp?
    /// Forgets the pending top-up for `requestID`.
    func clearPendingTopUp(for requestID: PaymentRequestID)
}

/// What the server answered about a held request's payment.
struct AccessKeyHoldPaymentStatus: Sendable {
    /// What `GetPaymentIntentId` answered; nil when the call failed.
    let intentStatus: AccessKeyFunding.IntentStatus?
    /// Whether the payer record shows the caller paid.
    let payerRecordPaid: Bool
    /// The request's state as the server answered it.
    let requestState: AccessKeyFunding.RequestState
}

/// The activity feed read for an end-of-hold check.
struct AccessKeyHoldFeed: Sendable {
    /// The entries read; all of them came after the cursor when ``cursorKnown`` is true.
    let items: [AccessKeyFunding.FeedItem]
    /// Whether the feed was read after the hold's cursor, rather than from the start.
    let cursorKnown: Bool
    /// Whether the read stopped before the feed's end, at the page cap or on a full page with no
    /// id to read after.
    let isTruncated: Bool

    /// A feed of `items`, read after the hold's cursor when `cursorKnown`, cut off before its end
    /// when `isTruncated`.
    init(items: [AccessKeyFunding.FeedItem], cursorKnown: Bool, isTruncated: Bool = false) {
        self.items = items
        self.cursorKnown = cursorKnown
        self.isTruncated = isTruncated
    }
}

/// The server reads that resolve holds and run the end-of-hold check.
@MainActor
protocol AccessKeyHoldServing: AnyObject {
    /// The newest activity id this device holds, the cursor a new hold starts from.
    func latestActivityID() -> PublicKey?
    /// Asks the server about `requestID`'s payment.
    func paymentStatus(for requestID: PaymentRequestID) async -> AccessKeyHoldPaymentStatus
    /// The activity after `cursor`, or all of it when `cursor` is nil; nil when the read failed.
    func feed(after cursor: PublicKey?) async -> AccessKeyHoldFeed?
    /// Every holding, read from the server and stored locally; nil when the read failed.
    func balances() async -> [AccessKeyFunding.Balance]?
    /// The Dollars balance in USD, read from the server; nil when the read failed.
    func dollarsBalance() async -> Decimal?
    /// Whether Coinbase reads the order `orderID` back as failed; false when it can't tell.
    func topUpOrderFailed(orderID: String) async -> Bool
}

/// The open pass-through payment holds for one account (spec "Pass-through payments"): while any
/// exists, balance updates don't make the account eligible, and once the last resolves an
/// end-of-hold check decides whether money stayed.
@MainActor
@Observable
final class AccessKeyPaymentHolds {

    /// The token a collection top-up lands in: the Apple Pay USDC is swept into Dollars.
    nonisolated static let topUpMint: PublicKey = .usdf

    /// One cent of Dollars in raw quarks, below which a paid hold's leftover is rounding.
    nonisolated static let topUpDustFloor = AccessKeyFunding.oneCent(decimals: MintMetadata.usdf.decimals)

    /// This account's holds, open or resolved, until their end-of-hold check writes a result.
    private(set) var holds: [AccessKeyHold] = []

    /// Whether the stored holds haven't been read yet because the read failed; the account holds
    /// until a read succeeds or the read retries run out.
    private(set) var isUnread = false

    /// Runs when an end-of-hold check finds the account funded, before its holds are deleted.
    @ObservationIgnored var onEligible: () -> Void = {}

    /// Runs once an end-of-hold check that couldn't finish by the cap has deleted its holds, so
    /// the balance can be judged without them.
    @ObservationIgnored var onCapRelease: () -> Void = {}

    /// Runs when the stored holds are read after a failed read, or are given up on as unreadable.
    @ObservationIgnored var onLateRead: () -> Void = {}

    @ObservationIgnored private let account: String
    @ObservationIgnored private let store: any AccessKeyHoldStoring
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleep: (TimeInterval) async -> Void
    @ObservationIgnored private var server: (any AccessKeyHoldServing)?
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var deadlineTask: Task<Void, Never>?
    @ObservationIgnored private var capTask: Task<Void, Never>?
    @ObservationIgnored private var readRetryTask: Task<Void, Never>?
    @ObservationIgnored private let readRetries: Int
    @ObservationIgnored private let readRetryDelay: TimeInterval
    @ObservationIgnored private let checkCallTimeout: TimeInterval
    @ObservationIgnored private var owedCheckTask: Task<Void, Never>?
    @ObservationIgnored private var isChecking = false
    @ObservationIgnored private var attempting: Set<Data> = []

    /// Loads `account`'s holds from `store`, so a hold written before a kill holds again at launch;
    /// a failed read is retried `readRetries` times `readRetryDelay` seconds apart, then read as no
    /// holds. Each end-of-hold server read gives up after `checkCallTimeout` seconds.
    init(
        account: PublicKey,
        store: any AccessKeyHoldStoring,
        now: @escaping () -> Date,
        sleep: @escaping (TimeInterval) async -> Void,
        readRetries: Int = 3,
        readRetryDelay: TimeInterval = 2,
        checkCallTimeout: TimeInterval = 30
    ) {
        self.account = account.base58
        self.store = store
        self.now = now
        self.sleep = sleep
        self.readRetries = readRetries
        self.readRetryDelay = readRetryDelay
        self.checkCallTimeout = checkCallTimeout
        self.isUnread = true
        readStoredHolds()
        if isUnread {
            scheduleReadRetries()
        }
    }

    /// Whether balance updates are held back from making the account eligible.
    var isHolding: Bool {
        isUnread || !holds.isEmpty
    }

    /// Connects the server reads that resolve holds and run the end-of-hold check.
    func attach(server: any AccessKeyHoldServing) {
        self.server = server
        scheduleDeadline()
    }

    // MARK: - Payment events -

    /// A top-up for `requestID` is about to open the wallet sheet, or a pending one resumes: holds
    /// the account and moves the anchor.
    func begin(_ requestID: PaymentRequestID) {
        let time = now()
        if var hold = hold(for: requestID) {
            hold.anchor = time
            hold.charge = .authorized
            reopen(&hold)
            write(hold)
        } else {
            write(AccessKeyHold(
                account: account,
                requestID: requestID.data,
                start: time,
                anchor: time,
                cursor: server?.latestActivityID()?.base58,
                charge: .authorized,
                resolvedAt: nil,
                resolution: nil
            ))
        }
        cancelCheck()
        scheduleDeadline()
    }

    /// A Pay tap or a landed top-up for `requestID`: moves the anchor of a hold it already has.
    func renew(_ requestID: PaymentRequestID) {
        guard var hold = hold(for: requestID) else { return }
        hold.anchor = now()
        reopen(&hold)
        write(hold)
        cancelCheck()
        scheduleDeadline()
    }

    /// Records that the top-up for `requestID` charged nothing; the hold resolves when the attempt ends.
    func setCharge(_ charge: AccessKeyFunding.Charge, for requestID: PaymentRequestID) {
        guard var hold = hold(for: requestID), hold.charge != charge else { return }
        hold.charge = charge
        write(hold)
    }

    /// The payment of `requestID` went through.
    func paymentDidSucceed(_ requestID: PaymentRequestID) {
        resolve(requestID, as: .paid)
    }

    /// The payment of `requestID` stopped short of going through: asks the server how it stands.
    func paymentDidStop(_ requestID: PaymentRequestID) async {
        await attempt(requestID)
    }

    // MARK: - Triggers -

    /// The app came to the foreground, or launched: reads the stored holds again if that failed,
    /// tries to resolve every open hold, then reruns an end-of-hold check a failed fetch left owed.
    func appDidBecomeActive() async {
        if isUnread {
            readStoredHolds()
            guard !isUnread else { return }
            readRetryTask?.cancel()
            readRetryTask = nil
            scheduleDeadline()
            onLateRead()
        }
        await resolveAndRerunCheck()
    }

    /// The request `requestID` was read from the server: tries to resolve its hold.
    func requestDidRefresh(_ requestID: PaymentRequestID) async {
        await attempt(requestID)
    }

    // MARK: - Resolve -

    private var isAwaitingCheck: Bool {
        !isUnread && !holds.isEmpty && !holds.contains(where: \.isOpen)
    }

    private func attemptAll() async {
        for hold in holds where hold.isOpen {
            await attempt(PaymentRequestID(data: hold.requestID))
        }
    }

    /// Ends any hold past its cap, then asks the server; timed out applies only when the server
    /// doesn't settle the hold, including when its calls fail.
    private func attempt(_ requestID: PaymentRequestID) async {
        resolveCapped()
        // The attempt's own request refresh notifies the holds; that trigger is this attempt.
        guard hold(for: requestID)?.isOpen == true, attempting.insert(requestID.data).inserted else { return }
        defer { attempting.remove(requestID.data) }
        await settlePendingTopUp(requestID)
        guard let asked = hold(for: requestID), asked.isOpen else { return }
        let status = await server?.paymentStatus(for: requestID)
            ?? AccessKeyHoldPaymentStatus(intentStatus: nil, payerRecordPaid: false, requestState: .unknown)
        // A Pay tap, a resume or a charge report during the call moved the hold on; the trigger
        // that comes with it asks again.
        guard let hold = hold(for: requestID), hold == asked else { return }
        let resolution = AccessKeyFunding.resolve(
            intentStatus: status.intentStatus,
            payerRecordPaid: status.payerRecordPaid,
            charge: hold.charge,
            requestState: status.requestState,
            topUpPending: store.hasPendingTopUp(for: requestID),
            sinceAnchor: now().timeIntervalSince(hold.anchor)
        )
        switch resolution {
        case .unknown:
            scheduleDeadline()
        case .paid, .notCharged, .notPaid, .timedOut:
            resolve(requestID, as: resolution)
        }
    }

    /// Checks whether `requestID`'s pending top-up landed or failed, for a record whose payment
    /// attempt is gone: a landed one moves the anchor to when it was seen, a failed one marks the
    /// charge failed, and either clears the record. Anything else leaves it pending.
    private func settlePendingTopUp(_ requestID: PaymentRequestID) async {
        guard let server, let topUp = store.pendingTopUp(for: requestID) else { return }
        let target = CollectionTopUpTarget.target(baselineUSD: topUp.baselineUSD, amountUSD: topUp.amountUSD)
        let landed: Bool
        if let dollars = await server.dollarsBalance(), dollars >= target {
            landed = true
        } else if topUp.authorized, let orderID = topUp.orderID, await server.topUpOrderFailed(orderID: orderID) {
            landed = false
        } else {
            return
        }
        // A new order or an authorization report during the reads replaced the record; the next
        // attempt checks that one.
        guard store.pendingTopUp(for: requestID) == topUp, var hold = hold(for: requestID), hold.isOpen else { return }
        store.clearPendingTopUp(for: requestID)
        if landed {
            hold.anchor = now()
        } else {
            hold.charge = .topUpFailed
        }
        write(hold)
        logger.info("Access Key hold's pending top-up settled", metadata: ["landed": "\(landed)"])
    }

    private func resolve(_ requestID: PaymentRequestID, as resolution: AccessKeyFunding.Resolution) {
        guard var hold = hold(for: requestID), hold.isOpen else { return }
        hold.resolvedAt = now()
        hold.resolution = resolution
        write(hold)
        logger.info("Access Key hold resolved", metadata: [
            "resolution": "\(resolution.rawValue)",
            "openHolds": "\(holds.filter(\.isOpen).count)",
        ])
        scheduleDeadline()
        scheduleCheckIfDone()
    }

    /// Resolves every open hold 1 hour past its anchor as timed out without asking the server, so
    /// a call that fails or never answers can't keep the account held past the cap.
    private func resolveCapped() {
        let time = now()
        for hold in holds where hold.isOpen && time.timeIntervalSince(hold.anchor) >= AccessKeyFunding.holdCap {
            resolve(PaymentRequestID(data: hold.requestID), as: .timedOut)
        }
    }

    /// Wakes when the earliest open hold without a pending top-up passes its deadline, and when
    /// the earliest open hold reaches its cap.
    private func scheduleDeadline() {
        deadlineTask?.cancel()
        deadlineTask = nil
        scheduleCap()
        let deadline = holds
            .filter { $0.isOpen && !store.hasPendingTopUp(for: PaymentRequestID(data: $0.requestID)) }
            .map { $0.anchor.addingTimeInterval(AccessKeyFunding.holdTimeout) }
            .min()
        guard let deadline else { return }
        let delay = max(1, deadline.timeIntervalSince(now()))
        deadlineTask = Task { [weak self, sleep] in
            await sleep(delay)
            guard !Task.isCancelled else { return }
            await self?.attemptAll()
        }
    }

    // A timer apart from the deadline's attempts, which a call that never answers blocks.
    private func scheduleCap() {
        capTask?.cancel()
        capTask = nil
        let cap = holds
            .filter(\.isOpen)
            .map { $0.anchor.addingTimeInterval(AccessKeyFunding.holdCap) }
            .min()
        guard let cap else { return }
        let delay = max(1, cap.timeIntervalSince(now()))
        capTask = Task { [weak self, sleep] in
            await sleep(delay)
            guard !Task.isCancelled, let self else { return }
            resolveCapped()
            scheduleCap()
        }
    }

    // MARK: - End-of-hold check -

    private func scheduleCheckIfDone() {
        guard isAwaitingCheck else { return }
        cancelCheck()
        checkTask = Task { [weak self, sleep] in
            await sleep(AccessKeyFunding.endOfHoldDelay)
            guard !Task.isCancelled, let self else { return }
            checkTask = nil
            await runCheck()
        }
    }

    // A check owed while the app stays in the foreground runs again at the cap, so a server that
    // keeps failing can't hold the account past it.
    private func scheduleOwedCheck(at cap: Date) {
        owedCheckTask?.cancel()
        let delay = max(1, cap.timeIntervalSince(now()))
        owedCheckTask = Task { [weak self, sleep] in
            await sleep(delay)
            guard !Task.isCancelled, let self else { return }
            owedCheckTask = nil
            if checkTask == nil {
                await runCheck()
            }
        }
    }

    // Unstructured, so a call that never answers is left running instead of awaited; either way
    // the check goes on after `checkCallTimeout`.
    private func withinCheckTimeout<T: Sendable>(
        _ call: @escaping @MainActor (any AccessKeyHoldServing) async -> T?
    ) async -> T? {
        guard let server else { return nil }
        let once = ResumeOnce<T?>()
        return await withCheckedContinuation { continuation in
            once.continuation = continuation
            let timeout = Task { @MainActor [sleep, checkCallTimeout] in
                await sleep(checkCallTimeout)
                once.resume(nil)
            }
            Task { @MainActor in
                let value = await call(server)
                timeout.cancel()
                once.resume(value)
            }
        }
    }

    private func cancelCheck() {
        checkTask?.cancel()
        checkTask = nil
    }

    /// Reads the feed after the oldest hold's cursor and the balances from the server; the holds
    /// are deleted only once the result is written. A failed or timed-out read leaves the check
    /// owed until 1 hour after the latest anchor, when the holds are deleted without a result.
    private func runCheck() async {
        guard !isChecking, isAwaitingCheck, let oldest = holds.min(by: { $0.start < $1.start }) else { return }
        isChecking = true
        defer { isChecking = false }
        owedCheckTask?.cancel()
        owedCheckTask = nil
        let snapshot = holds
        let cursor = oldest.cursor.flatMap { try? PublicKey(base58: $0) }
        let feed = await withinCheckTimeout { await $0.feed(after: cursor) }
        let balances = await withinCheckTimeout { await $0.balances() }
        // A hold began or reopened during the reads; its own check follows when it resolves.
        guard holds == snapshot else { return }
        // A feed cut off at the page cap may hide a receipt, so the check errs toward the prompt.
        let check = feed?.isTruncated == true ? .eligible : AccessKeyFunding.endOfHold(
            holdStart: oldest.start,
            cursorKnown: feed?.cursorKnown ?? false,
            feed: feed?.items,
            balances: balances,
            // With mixed outcomes, a hold that didn't pay may have left its top-up behind.
            afterPaid: snapshot.allSatisfy { $0.resolution == .paid },
            dustFloor: Self.topUpDustFloor
        )
        switch check {
        case .owed:
            logger.warning("Access Key end-of-hold check owed", metadata: [
                "feedRead": "\(feed != nil)",
                "balancesRead": "\(balances != nil)",
            ])
            let cap = (snapshot.map(\.anchor).max() ?? oldest.anchor).addingTimeInterval(AccessKeyFunding.holdCap)
            guard now() >= cap else {
                scheduleOwedCheck(at: cap)
                return
            }
            logger.warning("Cleared Access Key holds with an owed check at the cap", metadata: [
                "holds": "\(snapshot.count)",
            ])
        case .eligible:
            onEligible()
        case .notEligible:
            break
        }
        logger.info("Access Key end-of-hold check ran", metadata: [
            "eligible": "\(check == .eligible)",
            "holds": "\(snapshot.count)",
        ])
        for hold in snapshot {
            store.removeAccessKeyHold(account: hold.account, requestID: hold.requestID)
        }
        holds.removeAll()
        if check == .owed {
            onCapRelease()
        }
    }

    // MARK: - Private -

    private func resolveAndRerunCheck() async {
        await attemptAll()
        if checkTask == nil, !isChecking, isAwaitingCheck {
            await runCheck()
        }
    }

    // A store that stays unreadable would hold the account forever, so after the retries the
    // account evaluates as if it had no stored holds.
    private func scheduleReadRetries() {
        readRetryTask = Task { [weak self, sleep, readRetries, readRetryDelay] in
            for _ in 0..<readRetries {
                await sleep(readRetryDelay)
                guard !Task.isCancelled, let self, isUnread else { return }
                readStoredHolds()
                if !isUnread {
                    await finishLateRead()
                    return
                }
            }
            guard !Task.isCancelled, let self, isUnread else { return }
            logger.warning("Reading unreadable Access Key holds as none", metadata: [
                "retries": "\(readRetries)",
            ])
            isUnread = false
            await finishLateRead()
        }
    }

    private func finishLateRead() async {
        readRetryTask = nil
        scheduleDeadline()
        onLateRead()
        await resolveAndRerunCheck()
    }

    /// Reads the stored holds, keeping any written in memory since a failed read.
    private func readStoredHolds() {
        do {
            let stored = try store.accessKeyHolds(account: account)
            let written = Set(holds.map(\.requestID))
            holds += stored.filter { !written.contains($0.requestID) }
            isUnread = false
        } catch {
            logger.warning("Failed to read stored Access Key holds", metadata: ["error": "\(error)"])
        }
    }

    private func hold(for requestID: PaymentRequestID) -> AccessKeyHold? {
        holds.first { $0.requestID == requestID.data }
    }

    private func reopen(_ hold: inout AccessKeyHold) {
        hold.resolvedAt = nil
        hold.resolution = nil
    }

    private func write(_ hold: AccessKeyHold) {
        if let index = holds.firstIndex(where: { $0.requestID == hold.requestID }) {
            holds[index] = hold
        } else {
            holds.append(hold)
        }
        store.setAccessKeyHold(hold)
    }
}

/// Resumes a continuation with the first value given and ignores the rest.
@MainActor
private final class ResumeOnce<T: Sendable> {
    var continuation: CheckedContinuation<T, Never>?

    func resume(_ value: T) {
        continuation?.resume(returning: value)
        continuation = nil
    }
}
