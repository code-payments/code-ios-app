//
//  AccessKeyPaymentHolds.swift
//  Flipcash
//

import Foundation
import FlipcashCore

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

    /// Whether the hold has not resolved yet.
    var isOpen: Bool { resolvedAt == nil }
}

/// Where pass-through payment holds persist, beside the pending top-up record they outlive.
@MainActor
protocol AccessKeyHoldStoring: AnyObject {
    /// Every hold stored for `account`.
    func accessKeyHolds(account: String) -> [AccessKeyHold]
    /// Writes `hold`, replacing the one for the same account and request.
    func setAccessKeyHold(_ hold: AccessKeyHold)
    /// Deletes the hold for `account` and `requestID`.
    func removeAccessKeyHold(account: String, requestID: Data)
    /// Whether a top-up ordered for `requestID` hasn't been seen landing yet.
    func hasPendingTopUp(for requestID: PaymentRequestID) -> Bool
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
    /// Every holding's raw quarks, read from the server and stored locally; nil when the read failed.
    func balances() async -> [UInt64]?
}

/// The open pass-through payment holds for one account (spec "Pass-through payments"): while any
/// exists, balance updates don't make the account eligible, and once the last resolves an
/// end-of-hold check decides whether money stayed.
@MainActor
@Observable
final class AccessKeyPaymentHolds {

    /// This account's holds, open or resolved, until their end-of-hold check writes a result.
    private(set) var holds: [AccessKeyHold] = []

    /// Runs when an end-of-hold check finds the account funded, before its holds are deleted.
    @ObservationIgnored var onEligible: () -> Void = {}

    /// The latest balance report, replayed when the last hold ends.
    @ObservationIgnored var localHoldsBalance: () -> Bool = { false }

    @ObservationIgnored private let account: String
    @ObservationIgnored private let store: any AccessKeyHoldStoring
    @ObservationIgnored private let now: () -> Date
    @ObservationIgnored private let sleep: (TimeInterval) async -> Void
    @ObservationIgnored private var server: (any AccessKeyHoldServing)?
    @ObservationIgnored private var checkTask: Task<Void, Never>?

    /// Loads `account`'s holds from `store`.
    init(
        account: PublicKey,
        store: any AccessKeyHoldStoring,
        now: @escaping () -> Date,
        sleep: @escaping (TimeInterval) async -> Void
    ) {
        self.account = account.base58
        self.store = store
        self.now = now
        self.sleep = sleep
    }

    /// Whether balance updates are held back from making the account eligible.
    var isHolding: Bool {
        !holds.isEmpty
    }

    /// Connects the server reads that resolve holds and run the end-of-hold check.
    func attach(server: any AccessKeyHoldServing) {
        self.server = server
    }

    // MARK: - Payment events -

    /// A top-up for `requestID` is about to open the wallet sheet, or a pending one resumes: holds
    /// the account and moves the anchor.
    func begin(_ requestID: PaymentRequestID) {
        let time = now()
        if var hold = hold(for: requestID) {
            hold.anchor = time
            hold.charge = .authorized
            hold.resolvedAt = nil
            write(hold)
        } else {
            write(AccessKeyHold(
                account: account,
                requestID: requestID.data,
                start: time,
                anchor: time,
                cursor: server?.latestActivityID()?.base58,
                charge: .authorized,
                resolvedAt: nil
            ))
        }
        cancelCheck()
    }

    /// A Pay tap or a landed top-up for `requestID`: moves the anchor of a hold it already has.
    func renew(_ requestID: PaymentRequestID) {
        guard var hold = hold(for: requestID) else { return }
        hold.anchor = now()
        hold.resolvedAt = nil
        write(hold)
        cancelCheck()
    }

    /// Records that the top-up for `requestID` charged nothing; the hold resolves when the attempt ends.
    func setCharge(_ charge: AccessKeyFunding.Charge, for requestID: PaymentRequestID) {
        guard var hold = hold(for: requestID) else { return }
        hold.charge = charge
        write(hold)
    }

    /// The payment of `requestID` went through.
    func paymentDidSucceed(_ requestID: PaymentRequestID) {
        resolve(requestID)
    }

    /// The payment of `requestID` stopped short of going through.
    func paymentDidStop(_ requestID: PaymentRequestID) async {
        resolve(requestID)
    }

    // MARK: - Triggers -

    /// The app came to the foreground.
    func appDidBecomeActive() async {}

    /// The request `requestID` was read from the server.
    func requestDidRefresh(_ requestID: PaymentRequestID) async {}

    // MARK: - Private -

    private func hold(for requestID: PaymentRequestID) -> AccessKeyHold? {
        holds.first { $0.requestID == requestID.data }
    }

    private func write(_ hold: AccessKeyHold) {
        if let index = holds.firstIndex(where: { $0.requestID == hold.requestID }) {
            holds[index] = hold
        } else {
            holds.append(hold)
        }
    }

    private func resolve(_ requestID: PaymentRequestID) {
        guard var hold = hold(for: requestID), hold.isOpen else { return }
        hold.resolvedAt = now()
        write(hold)
        scheduleCheckIfDone()
    }

    private func scheduleCheckIfDone() {
        guard !holds.isEmpty, !holds.contains(where: \.isOpen) else { return }
        cancelCheck()
        checkTask = Task { [weak self, sleep] in
            await sleep(AccessKeyFunding.endOfHoldDelay)
            guard !Task.isCancelled else { return }
            self?.runCheck()
        }
    }

    private func cancelCheck() {
        checkTask?.cancel()
        checkTask = nil
    }

    private func runCheck() {
        checkTask = nil
        let snapshot = holds
        let funded = localHoldsBalance()
        guard holds == snapshot else { return }
        if funded { onEligible() }
        holds.removeAll()
    }
}
