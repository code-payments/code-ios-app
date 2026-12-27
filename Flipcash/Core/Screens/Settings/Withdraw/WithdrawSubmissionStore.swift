//
//  WithdrawSubmissionStore.swift
//  Flipcash
//

import Foundation
import FlipcashCore

nonisolated private let logger = Logger(label: "flipcash.withdraw-v2")

/// What a Withdraw v2 send remembers across launches, per user: the swap and funding intent ids
/// each sell and the send started under, written before each call, so a retry or a status check
/// finds those swaps instead of starting second ones (Q2, Q3).
///
/// Every write names the attempt it belongs to and does nothing once another attempt is kept, so
/// a late result can't overwrite or clear a newer withdrawal's ids.
///
/// Swaps are matched by the kept swap id only, never by currency pair, so a collection payment's
/// conversion from the same currency is never taken for a withdrawal's.
@MainActor
final class WithdrawSubmissionStore {

    /// The ids one swap started under.
    nonisolated struct KeptIDs: Codable, Equatable, Sendable {
        let swapID: Data
        let fundingIntentID: Data

        var swap: SwapId? { SwapId(data: swapID) }
        var fundingIntent: PublicKey? { try? PublicKey(fundingIntentID) }

        static func generate() -> KeptIDs {
            KeptIDs(swapID: SwapId.generate().value, fundingIntentID: KeyPair.generate()!.publicKey.data)
        }
    }

    /// One authorized sell of a currency into Dollars.
    nonisolated struct KeptSell: Codable, Equatable, Sendable {
        /// The source's mint in base58, the planner id.
        let source: String
        /// The exact token quarks the sell takes from the source.
        let quarks: UInt64
        /// The Dollars quarks the sell was priced to deliver, after its fee: the review's figure until the
        /// sale is signed, then the one it was signed at (its `expected_delivered`).
        var netQuarks: UInt64
        let ids: KeptIDs
        /// Whether a call for this sell can still reach the server: one was made and not known to be
        /// refused. Only the server's own answer about the swap settles it, however long that takes.
        var mayLand: Bool = false
        /// Whether a call for this sell was ever made: false from the sell's creation, set to true in the
        /// write that sets `mayLand` before the call goes out, and never set back, a refusal included.
        /// Nil for a sell kept before it was recorded, which proves nothing. Optional so a record written
        /// without it still decodes.
        var called: Bool?
        /// When the sell read back finalized. A completed sell is never sold again.
        var finalizedAt: Date?
        /// The Dollars quarks the account held when the swipe that made this sell was authorized, or
        /// nil for a sell kept before it was recorded.
        var dollarsBefore: UInt64?
        /// The source's token quarks held then.
        var heldBefore: UInt64?
        /// The attempt that made this sell, or nil for a sell kept before it was recorded. Sells of
        /// different attempts can share a ``dollarsBefore`` and are never one swipe's.
        var attemptID: UUID?
        /// The share of the approved conversion this sell was approved for, in Dollars quarks, or nil
        /// for a sell kept before it was recorded.
        var approvedQuarks: UInt64?
        /// What the sell was priced to sell for, in Dollars quarks, or nil for a sell kept before it was
        /// recorded.
        var soldQuarks: UInt64?
        /// Whether funding this sell may have been signed. False from the write that creates the sell, and
        /// set to true, for good, by the gate that allows the signing. Nil for a sell kept before it was
        /// recorded, which proves nothing.
        var fundingMaySign: Bool?
        /// Whether this sell was let go because it never started. Its ids are never used again.
        var released: Bool?

        var completed: Bool { finalizedAt != nil }

        /// The terms the server must have recorded for this sell, or nil when the kept ids can't be
        /// read.
        var sale: WithdrawSale? {
            guard let swap = ids.swap, let funding = ids.fundingIntent, let source = try? PublicKey(base58: source) else {
                return nil
            }
            return WithdrawSale(swapID: swap, fundingIntentID: funding, source: source, quarks: quarks)
        }
    }

    /// The send of Dollars out as USDC.
    nonisolated struct KeptSend: Codable, Equatable, Sendable {
        let ids: KeptIDs
        /// Whether a call for this send can still reach the server: one was made and not known to be
        /// refused. Only the server's own answer about the swap settles it, however long that takes.
        var mayLand: Bool = false
        /// Whether funding this send may have been signed, with the same meaning as
        /// ``KeptSell/fundingMaySign``.
        var fundingMaySign: Bool?
        /// Whether this send was let go because it never started. Its ids are never used again.
        var released: Bool?
    }

    /// The sells that finished, and what they were approved for. Balances count for a later sale or
    /// send only when they were read after each of these read back finalized.
    nonisolated struct Converted: Codable, Equatable, Sendable {
        /// The amount one review approved, in the currency it was shown in and in Dollars.
        nonisolated struct Approved: Codable, Equatable, Sendable {
            /// The display currency's code.
            let currency: String
            /// The amount entered, in display micros.
            let amountMicros: Int64
            /// The amount in Dollars quarks.
            let amountQuarks: UInt64
        }

        /// What the withdrawal that started selling was approved to send.
        let approved: Approved
        /// Every sell that read back finalized, oldest first.
        let sells: [KeptSell]
    }

    /// One swipe's attempt.
    nonisolated struct Attempt: Codable, Equatable, Sendable {
        /// Names this attempt in every conditional write.
        let id: UUID
        /// When the swipe committed. The 4.2 clock runs from here, in wall-clock time (Q48).
        let startedAt: Date
        /// The amount entered, in display micros.
        let amountMicros: Int64
        /// What the review said arrives, in display micros.
        let receiveMicros: Int64
        /// The display currency's code.
        let currency: String
        /// The USDC destination owner in base58. A swipe that finishes a kept approval for another wallet
        /// moves it, so the send it makes is read back under the wallet it went to.
        var destination: String
        /// The exact quantities, fee and rate the swipe authorized, and what each sale was signed at.
        var authorization: WithdrawAuthorization
        var sells: [KeptSell] = []
        var send: KeptSend?
        /// The finished sells of the attempts this one replaced, or nil when none finished.
        var earlier: Converted?
        /// Set once the attempt's Withdrawal event fired, so a resume or status check never fires
        /// it a second time (Q32).
        var reported: Bool = false
        /// Whether the attempt settled as a failure, or nil when nothing recorded it.
        var failed: Bool?
        /// What the review approved the withdrawal to take from other currencies, in Dollars quarks, or
        /// nil for an attempt kept before it was recorded. A later attempt of the same approval keeps it.
        var approvedConversionQuarks: UInt64?
        /// How many of ``earlier``'s sells earlier approvals made: a new review's swipe starts a new
        /// approval with no sales against it, and a retry of that swipe is held to what is left of
        /// that approval alone (B10). Nil is none, which is every attempt kept before this was recorded.
        var priorApprovalSells: Int?

        /// Whether no swap of this attempt can still move money because it settled as a failure. An
        /// attempt kept before ``failed`` was recorded fired its event only then. One that contradicts itself
        /// about being let go is never known to have failed.
        var isKnownFailure: Bool { letGo != .contradictory && (failed ?? reported) }

        /// The sells that read back finalized.
        var completedSells: [KeptSell] { sells.filter(\.completed) }

        /// Whether the highest fee `sell` may have been signed at is kept. Its payment arriving
        /// doesn't show what it was charged.
        func hasSignedFee(of sell: KeptSell) -> Bool {
            guard let authorized = authorization.sells.first(where: { $0.source == sell.source }) else { return false }
            return authorization.hasSignedFees(for: [authorized])
        }

        /// Whether no sell here landed or is known to have: the tag and amount entered the current rules write, recorded as
        /// failed, no send and no earlier conversion, and every sell unfinished with `mayLand` false.
        private var holdsNothingLanded: Bool {
            failed == true && authorization.terms == WithdrawAuthorization.amountIncludesFees && authorization.enteredQuarks != nil
                && send == nil && earlier == nil
                && sells.allSatisfy { !$0.mayLand && !$0.completed }
        }

        /// Whether this record shows no call was made under it, with nothing to settle: it holds nothing
        /// landed and every sell has `called` false. `called` is written before the call it guards and
        /// never cleared, so it tells a call that never went out from one the server refused (which
        /// restores `mayLand`, and may leave a swap in CREATED that a later swipe has to fund). An
        /// untagged record, one with another tag, one not marked failed, a sell kept before `called`
        /// existed, or one that doesn't decode proves nothing.
        var provesNoCallMade: Bool {
            holdsNothingLanded && sells.allSatisfy { $0.called == false }
        }

        /// Whether this record holds nothing landed but a sell a call was made for and the server
        /// refused, which can have left a swap in CREATED. It can't have moved money, so an unreadable
        /// pending list holds the swipe for the pending-transaction dialog, not 4.2.
        var holdsOnlyRefusedCalls: Bool {
            holdsNothingLanded && sells.contains { $0.called == true }
        }

        /// Whether a sell at `index` or later may still land without having read back finalized.
        func hasUncertainSell(from index: Int = 0) -> Bool {
            sells.dropFirst(index).contains { !$0.completed && $0.mayLand }
        }

        /// Every finished sell, earlier attempts included, or nil when none finished.
        var converted: Converted? {
            guard !completedSells.isEmpty else { return earlier }
            let approved = Converted.Approved(currency: currency, amountMicros: amountMicros, amountQuarks: authorization.amountQuarks)
            return Converted(approved: earlier?.approved ?? approved, sells: (earlier?.sells ?? []) + completedSells)
        }

        /// What arrives in USDC micros, for the receipt: the signed send less its fee.
        var usdcMicros: Int64 { Int64(clamping: authorization.netQuarks) }
    }

    private let defaults: UserDefaults
    private let key: String
    private let salesKey: String
    private let kept: WithdrawFundingRecord

    init(userID: UserID, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.key = "withdrawV2.attempt.\(userID.uuidString)"
        self.salesKey = "withdrawV2.sales.\(userID.uuidString)"
        self.kept = WithdrawFundingRecord(defaults: defaults, key: key)
    }

    // MARK: - Attempt -

    /// Whether something is kept that can't be read. Its swaps may still move money, so nothing
    /// replaces it.
    var isUnreadable: Bool { kept.isUnreadable }

    /// The attempt this account kept, or nil.
    var attempt: Attempt? { kept.attempt }

    /// Keeps `attempt` in place of the attempt named `replaced`, where nil means none is kept, and
    /// returns false when a different one is or the kept one can't be read.
    func begin(_ attempt: Attempt, replacing replaced: UUID?) -> Bool {
        guard !isUnreadable, self.attempt?.id == replaced else { return false }
        _ = materializeSales()
        return kept.begin(attempt, replacing: replaced)
    }

    /// Updates the kept attempt, and returns false when a different one is kept.
    /// Callers write before each call that can move money, so the ids survive the app being
    /// killed mid-call. What the gate or a let-go recorded since `attempt` was read stays.
    func save(_ attempt: Attempt) -> Bool {
        kept.update(id: attempt.id) { _ in attempt }
    }

    /// Forgets the attempt named `id` and returns it, or returns nil when it isn't the one kept or it can't
    /// be cleared, which keeps it.
    @discardableResult
    func remove(id: UUID) -> Attempt? {
        guard attempt?.id == id else { return nil }
        _ = materializeSales()
        return kept.remove(id: id)
    }

    /// Marks the attempt's Withdrawal event as fired, and returns true only to the first caller.
    func markReported(id: UUID) -> Bool {
        kept.update(id: id) { kept in
            guard !kept.reported else { return nil }
            var kept = kept
            kept.reported = true
            return kept
        }
    }

    /// Records that the attempt named `id` settled as a failure. Does nothing when another is kept.
    func markFailed(id: UUID) {
        _ = kept.update(id: id) { kept in
            guard kept.failed != true else { return nil }
            var kept = kept
            kept.failed = true
            return kept
        }
    }

    // MARK: - Funding -

    /// Decides whether funding the swap named `ids` may be signed, from the record as it is at each call: it
    /// may while that attempt is kept and the swap wasn't let go, and the record says so before it returns.
    /// Safe to call off the main actor, and more than once for one funding.
    func fundingGate(attemptID: UUID, ids: KeptIDs) -> @Sendable () -> Bool {
        { [kept] in kept.allowFunding(attemptID: attemptID, ids: ids) }
    }

    /// Lets go of the attempt named `id`, whose swaps named `lost` never started, and returns it, or returns
    /// nil and keeps it when one of them may have been funded or it waits on another. Its finished sales
    /// stay counted.
    func letGo(id: UUID, of lost: [KeptIDs]) -> Attempt? {
        guard attempt?.id == id, materializeSales() else { return nil }
        return kept.letGo(id: id, of: lost)
    }

    // MARK: - Sales -

    /// A sale as the credit-lag hold reads it.
    typealias Sale = WithdrawCreditLagHold.Sale

    private var hasSales: Bool { defaults.object(forKey: salesKey) != nil }

    /// Whether the sales are kept and can't be read. A hold can't be decided without them, so nothing
    /// is signed, sold or sent (B9).
    var isSalesUnreadable: Bool { hasSales && keptSales == nil }

    private var keptSales: [Sale]? {
        guard let data = defaults.data(forKey: salesKey) else { return nil }
        do {
            return try JSONDecoder().decode([Sale].self, from: data)
        } catch {
            logger.error("Failed to decode the kept sales", metadata: ["bytes": "\(data.count)", "error": "\(error)"])
            return nil
        }
    }

    /// Every sale this account finalized that the credit-lag hold may still count, oldest first.
    ///
    /// They are kept apart from the attempt, which a send or a new swipe replaces. An account whose
    /// sales were never kept this way, one that last ran the build before them, reads them from the
    /// sells its attempt finished: the finalized time floored to whole milliseconds, the Dollars it held
    /// before the swipe (missing for a sell kept without them, which then holds by time), and the net
    /// the sell was priced to deliver. The sells' token balances aren't read.
    func sales() -> [Sale] {
        if let kept = keptSales { return kept }
        guard !hasSales else { return [] }
        return (attempt?.converted?.sells ?? []).compactMap { sell in
            guard let finalizedAt = sell.finalizedAt else { return nil }
            return Sale(
                id: Self.saleID(of: sell),
                finalizedAtMs: Self.milliseconds(finalizedAt),
                dollarsBefore: sell.dollarsBefore,
                expectedDelivered: sell.netQuarks
            )
        }
    }

    /// Keeps the sales an account that never kept them reads from its attempt, before that attempt is
    /// replaced or removed, so they outlive it.
    private func materializeSales() -> Bool {
        guard !hasSales, attempt != nil else { return true }
        return write(sales())
    }

    /// Replaces the kept sales, and returns false without writing when they can't be read.
    func saveSales(_ sales: [Sale]) -> Bool {
        guard !isSalesUnreadable else { return false }
        return write(sales)
    }

    /// Keeps `sale` once, the first time its sell is read back finalized, and returns false when
    /// the sales can't be kept.
    func record(_ sale: Sale) -> Bool {
        guard !isSalesUnreadable else { return false }
        var all = sales()
        if !all.contains(where: { $0.id == sale.id }) { all.append(sale) }
        return write(all)
    }

    /// The name a sell's sale is kept under.
    static func saleID(of sell: KeptSell) -> String { sell.ids.swapID.base64EncodedString() }

    /// `date` in whole milliseconds since 1970, floored, or nil when it has none.
    static func milliseconds(_ date: Date) -> Int64? {
        Int64(exactly: (date.timeIntervalSince1970 * 1000).rounded(.down))
    }

    private func write(_ sales: [Sale]) -> Bool {
        do {
            let data = try JSONEncoder().encode(sales)
            defaults.set(data, forKey: salesKey)
            // A write that didn't stick loses the sale, and with it the hold on its Dollars.
            return defaults.data(forKey: salesKey) == data
        } catch {
            logger.error("Failed to encode the sales to keep", metadata: ["error": "\(error)"])
            return false
        }
    }

    // MARK: - Exclusivity -

    /// Accounts with a withdrawal running, across every store in the process.
    private static var busy: Set<String> = []
    private static var waiters: [String: [CheckedContinuation<Void, Never>]] = [:]

    /// Whether a withdrawal is running for this account, from any coordinator.
    var isBusy: Bool { Self.busy.contains(key) }

    /// Runs `body` while no other withdrawal runs for this account; later callers wait in order.
    ///
    /// The turn is held per account, not per store, so two coordinators can't both read the same
    /// balances and each start a sell or a send.
    func exclusively<T>(_ body: () async -> T) async -> T {
        if Self.busy.contains(key) {
            await withCheckedContinuation { Self.waiters[key, default: []].append($0) }
        } else {
            Self.busy.insert(key)
        }
        defer {
            // The turn passes straight to the next waiter, so no new caller slips in between.
            if var waiting = Self.waiters[key], !waiting.isEmpty {
                let next = waiting.removeFirst()
                Self.waiters[key] = waiting.isEmpty ? nil : waiting
                next.resume()
            } else {
                Self.busy.remove(key)
            }
        }
        return await body()
    }
}
