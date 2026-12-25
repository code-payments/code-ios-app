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
        /// The Dollars quarks the sell was priced to deliver, after its fee.
        let netQuarks: UInt64
        let ids: KeptIDs
        /// Whether a call for this sell can still reach the server: one was made and not known to be
        /// refused. Only the server's own answer about the swap settles it, however long that takes.
        var mayLand: Bool = false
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

        /// Whether a later swipe for this amount may sell more. An interrupted conversion is only
        /// ever finished, never grown past what its review approved.
        func allowsSales(currency: String, amountMicros: Int64, amountQuarks: UInt64) -> Bool {
            amountQuarks <= approved.amountQuarks
                || (currency == approved.currency && amountMicros <= approved.amountMicros)
        }

        /// How long after the last sell finalized a balance that still shows none of its credit is
        /// taken for a credit that is late rather than one that never comes. Past it a new review is
        /// believed. There is no other bound: a credit that never shows is not detectable from here.
        static let creditLagWindow: TimeInterval = 60

        /// Whether the last sells to finalize may have paid in Dollars that `dollars` doesn't show yet,
        /// so a balance read now can't tell a sold currency from one still held.
        ///
        /// True while the last sell finalized less than ``creditLagWindow`` ago and the balances still
        /// match what it left: the Dollars at least what they were and short of that plus the sells'
        /// net, and each sold token either untouched or debited by exactly what was sold. Any other
        /// holdings (the credit shown, Dollars spent, a token moved) end it. A sell kept without its
        /// readings can't show it, so it never holds.
        ///
        /// - Parameter held: The token quarks held for a mint's base58.
        func creditMayLag(dollars: UInt64, held: (String) -> UInt64, at date: Date) -> Bool {
            guard let last = sells.compactMap({ sell in sell.finalizedAt.map { (sell, $0) } }).max(by: { $0.1 < $1.1 }),
                  let before = last.0.dollarsBefore else { return false }
            // A clock that moved back keeps the refusal only as far as the window, so a wrong clock
            // can't hold it for hours.
            let age = date.timeIntervalSince(last.1)
            guard age >= -Self.creditLagWindow, age < Self.creditLagWindow else { return false }
            // Held while the sells of the swipe that made the last one still show the state they left,
            // or while the sells of every attempt that started from the same Dollars do. The second
            // only adds to the first: attempts that sold from one reading can't tell whose credit is
            // the one showing, so Dollars that show only one sale's net may be the other's credit
            // still to come. A sell stamped with other Dollars began after an earlier credit had
            // landed and isn't counted. A sell kept without an attempt id stands alone.
            let ownSwipe = last.0.attemptID.map { id in sells.filter { $0.completed && $0.attemptID == id } } ?? [last.0]
            if Self.mayLag(ownSwipe, latestOnly: false, before: before, dollars: dollars, held: held) { return true }
            guard last.0.attemptID != nil else { return false }
            return Self.mayLag(sells.filter { $0.completed && $0.dollarsBefore == before }, latestOnly: true, before: before, dollars: dollars, held: held)
        }

        /// Whether `made`, all started from `before` Dollars, still owe Dollars that `dollars` doesn't show.
        private static func mayLag(_ made: [KeptSell], latestOnly: Bool, before: UInt64, dollars: UInt64, held: (String) -> UInt64) -> Bool {
            // Net quarks that can't be summed can't be compared with the Dollars, so nothing is refused.
            var expected = before
            for sell in made {
                let (sum, overflow) = expected.addingReportingOverflow(sell.netQuarks)
                if overflow { return false }
                expected = sum
            }
            guard dollars >= before, dollars < expected else { return false }
            // Across attempts a token sold twice has been debited by both sells, so only its latest
            // sell's reading says where its balance should stand.
            let checked = latestOnly
                ? Dictionary(grouping: made, by: \.source).compactMap { $0.value.max { ($0.finalizedAt ?? .distantPast) < ($1.finalizedAt ?? .distantPast) } }
                : made
            return checked.allSatisfy { sell in
                guard let heldBefore = sell.heldBefore else { return false }
                let now = held(sell.source)
                return now == heldBefore || now == heldBefore - min(heldBefore, sell.quarks)
            }
        }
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
        /// The USDC destination owner in base58.
        let destination: String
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

        /// Whether no swap of this attempt can still move money because it settled as a failure. An
        /// attempt kept before ``failed`` was recorded fired its event only then.
        var isKnownFailure: Bool { failed ?? reported }

        /// The sells that read back finalized.
        var completedSells: [KeptSell] { sells.filter(\.completed) }

        /// Whether the highest fee `sell` may have been signed at is kept. Its payment arriving
        /// doesn't show what it was charged.
        func hasSignedFee(of sell: KeptSell) -> Bool {
            guard let authorized = authorization.sells.first(where: { $0.source == sell.source }) else { return false }
            return authorization.hasSignedFees(for: [authorized])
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

    init(userID: UserID, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.key = "withdrawV2.attempt.\(userID.uuidString)"
    }

    // MARK: - Attempt -

    /// Whether something is kept that can't be read. Its swaps may still move money, so nothing
    /// replaces it.
    var isUnreadable: Bool { defaults.object(forKey: key) != nil && attempt == nil }

    /// The attempt this account kept, or nil.
    var attempt: Attempt? {
        guard let data = defaults.data(forKey: key) else { return nil }
        do {
            return try JSONDecoder().decode(Attempt.self, from: data)
        } catch {
            logger.error("Failed to decode the kept withdrawal", metadata: [
                "bytes": "\(data.count)",
                "error": "\(error)",
            ])
            return nil
        }
    }

    /// Keeps `attempt` in place of the attempt named `replaced`, where nil means none is kept, and
    /// returns false without writing when a different one is or the kept one can't be read.
    func begin(_ attempt: Attempt, replacing replaced: UUID?) -> Bool {
        guard !isUnreadable, self.attempt?.id == replaced else { return false }
        return write(attempt)
    }

    /// Updates the kept attempt, and returns false without writing when a different one is kept.
    /// Callers write before each call that can move money, so the ids survive the app being
    /// killed mid-call.
    func save(_ attempt: Attempt) -> Bool {
        guard self.attempt?.id == attempt.id else { return false }
        return write(attempt)
    }

    /// Forgets the attempt named `id` and returns it, or returns nil when it isn't the one kept.
    @discardableResult
    func remove(id: UUID) -> Attempt? {
        guard let attempt, attempt.id == id else { return nil }
        defaults.removeObject(forKey: key)
        return attempt
    }

    /// Marks the attempt's Withdrawal event as fired, and returns true only to the first caller.
    func markReported(id: UUID) -> Bool {
        guard var attempt, attempt.id == id, !attempt.reported else { return false }
        attempt.reported = true
        return write(attempt)
    }

    /// Records that the attempt named `id` settled as a failure. Does nothing when another is kept.
    func markFailed(id: UUID) {
        guard var attempt, attempt.id == id, attempt.failed != true else { return }
        attempt.failed = true
        _ = write(attempt)
    }

    private func write(_ attempt: Attempt) -> Bool {
        do {
            defaults.set(try JSONEncoder().encode(attempt), forKey: key)
            return true
        } catch {
            logger.error("Failed to encode the withdrawal to keep", metadata: ["error": "\(error)"])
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
