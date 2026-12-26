//
//  WithdrawFundingRecord.swift
//  Flipcash
//

import Foundation
import os
import FlipcashCore

nonisolated private let logger = Logger(label: "flipcash.withdraw-v2")

/// The kept withdrawal of one account, and the only place that reads it and writes it back.
///
/// Every change holds one lock, so the gate that allows a payment to be signed, which runs off the main
/// actor, and the let-go of a payment that never started can't both succeed for the same swap.
nonisolated struct WithdrawFundingRecord: Sendable {

    typealias Attempt = WithdrawSubmissionStore.Attempt
    typealias KeptIDs = WithdrawSubmissionStore.KeptIDs

    /// One lock for the process: two stores of one account share the record.
    private static let lock = OSAllocatedUnfairLock()

    /// Unsafe only to the compiler: `UserDefaults` is documented as thread-safe.
    nonisolated(unsafe) private let defaults: UserDefaults
    private let key: String

    init(defaults: UserDefaults, key: String) {
        self.defaults = defaults
        self.key = key
    }

    /// Whether something is kept, readable or not.
    var exists: Bool { defaults.object(forKey: key) != nil }

    /// Whether something is kept that can't be read, both looked at under the lock.
    var isUnreadable: Bool { Self.lock.withLock { exists && attempt == nil } }

    /// The kept attempt, or nil when none is kept or it can't be read.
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

    /// Keeps `attempt` in place of the one named `replaced`, where nil means none is kept.
    func begin(_ attempt: Attempt, replacing replaced: UUID?) -> Bool {
        Self.lock.withLock {
            let kept = self.attempt
            guard kept != nil || !exists, kept?.id == replaced else { return false }
            if let kept, kept.letGo != .none { return false }
            return write(attempt)
        }
    }

    /// Keeps the kept attempt as `change` leaves it, and returns false when it isn't the one named `id` or
    /// `change` returns nil. What the kept legs say about funding and letting go outlives the change.
    func update(id: UUID, _ change: @Sendable (Attempt) -> Attempt?) -> Bool {
        Self.lock.withLock {
            guard let kept = attempt, kept.id == id, let merged = change(kept)?.keepingFunding(of: kept) else { return false }
            return write(merged)
        }
    }

    /// Records that funding the swap named `ids` may be signed, and returns whether it may.
    func allowFunding(attemptID: UUID, ids: KeptIDs) -> Bool {
        Self.lock.withLock {
            guard var kept = attempt, kept.id == attemptID, kept.allowFunding(of: ids) else { return false }
            return write(kept)
        }
    }

    /// Lets go of the attempt named `id` when the swaps named `lost` are all it still waits on and no funding
    /// of them may have been signed, and returns it. An attempt already marked let go is cleared whatever
    /// `lost` holds. One that can't be cleared stays kept and marked, and nil is returned.
    func letGo(id: UUID, of lost: [KeptIDs]) -> Attempt? {
        Self.lock.withLock {
            guard var kept = attempt, kept.id == id else { return nil }
            switch kept.letGo {
            case .contradictory:
                return nil
            case .marked:
                break
            case .none:
                guard kept.markLetGo(lost), write(kept) else { return nil }
            }
            // A marked attempt that couldn't be cleared is finished by the next check, without a read.
            guard clear() else {
                logger.warning("Failed to clear a withdrawal that was let go")
                return nil
            }
            return kept
        }
    }

    /// Forgets the attempt named `id` and returns it, or returns nil when it isn't the one kept or it
    /// can't be cleared, which keeps it.
    func remove(id: UUID) -> Attempt? {
        Self.lock.withLock {
            guard let kept = attempt, kept.id == id else { return nil }
            guard clear() else {
                logger.warning("Failed to clear a finished withdrawal")
                return nil
            }
            return kept
        }
    }

    /// Keeps `attempt`, or leaves what was kept as it was and returns false.
    private func write(_ attempt: Attempt) -> Bool {
        do {
            let data = try JSONEncoder().encode(attempt)
            let prior = defaults.object(forKey: key)
            defaults.set(data, forKey: key)
            // A payment is signed on the strength of this write, so one that reports a failure refuses it.
            guard defaults.synchronize(), defaults.data(forKey: key) == data else {
                logger.error("Failed to keep the withdrawal", metadata: ["bytes": "\(data.count)"])
                restore(prior)
                return false
            }
            return true
        } catch {
            logger.error("Failed to encode the withdrawal to keep", metadata: ["error": "\(error)"])
            return false
        }
    }

    /// Clears what is kept, or leaves it as it was and returns false.
    private func clear() -> Bool {
        let prior = defaults.object(forKey: key)
        defaults.removeObject(forKey: key)
        guard defaults.synchronize(), !exists else {
            restore(prior)
            return false
        }
        return true
    }

    /// Puts back what was kept before a write or a clear that failed, so nothing reads the refused value.
    private func restore(_ prior: Any?) {
        if let prior {
            defaults.set(prior, forKey: key)
        } else {
            defaults.removeObject(forKey: key)
        }
        _ = defaults.synchronize()
    }
}

// MARK: - Funding and letting go -

nonisolated extension WithdrawSubmissionStore.Attempt {

    /// Whether this attempt was let go: its swaps never started and never will.
    enum LetGo: Equatable {
        /// Nothing here was let go.
        case none
        /// Everything it waited on was let go, and only the clearing of the record is left.
        case marked
        /// A swap marked let go may have been funded, or another one is still waited on. It stays kept.
        case contradictory
    }

    /// What one swap's kept leg says about its payment.
    private struct Leg {
        let ids: WithdrawSubmissionStore.KeptIDs
        let isWaitedOn: Bool
        let fundingMaySign: Bool?
        let released: Bool

        var isNeverFunded: Bool { fundingMaySign == false }
    }

    private var legs: [Leg] {
        sells.map {
            Leg(ids: $0.ids, isWaitedOn: $0.mayLand && !$0.completed, fundingMaySign: $0.fundingMaySign, released: $0.released == true)
        } + (send.map {
            [Leg(ids: $0.ids, isWaitedOn: $0.mayLand, fundingMaySign: $0.fundingMaySign, released: $0.released == true)]
        } ?? [])
    }

    var letGo: LetGo {
        let legs = legs
        guard legs.contains(where: \.released) else { return .none }
        let isWhole = legs.allSatisfy { $0.released ? $0.isNeverFunded : !$0.isWaitedOn }
        return isWhole ? .marked : .contradictory
    }

    /// Whether the swap named `ids` is still waited on, no funding of it may have been signed, and it wasn't
    /// let go. Nil in the record, one kept before funding was recorded, proves nothing.
    func isNeverFunded(_ ids: WithdrawSubmissionStore.KeptIDs) -> Bool {
        legs.contains { $0.ids == ids && $0.isWaitedOn && $0.isNeverFunded && !$0.released }
    }

    /// Whether funding the swap named `ids` may have been signed. A server that can't find a swap says
    /// nothing about a payment that was, so such a swap is waited on whatever its call answered.
    func mayBeFunded(_ ids: WithdrawSubmissionStore.KeptIDs) -> Bool {
        legs.contains { $0.ids == ids && $0.fundingMaySign == true }
    }

    /// Records that the swap named `ids` may be funded, and returns false when it was let go or isn't here.
    fileprivate mutating func allowFunding(of ids: WithdrawSubmissionStore.KeptIDs) -> Bool {
        guard letGo == .none, legs.contains(where: { $0.ids == ids }) else { return false }
        for index in sells.indices where sells[index].ids == ids { sells[index].fundingMaySign = true }
        if send?.ids == ids { send?.fundingMaySign = true }
        return true
    }

    /// Marks the swaps named `lost` let go, and returns false when they aren't all this attempt waits on or
    /// one may have been funded.
    fileprivate mutating func markLetGo(_ lost: [WithdrawSubmissionStore.KeptIDs]) -> Bool {
        let waitedOn = legs.filter(\.isWaitedOn)
        guard !waitedOn.isEmpty, waitedOn.allSatisfy({ $0.isNeverFunded && lost.contains($0.ids) }) else { return false }
        for index in sells.indices where lost.contains(sells[index].ids) { sells[index].released = true }
        if let ids = send?.ids, lost.contains(ids) { send?.released = true }
        return letGo == .marked
    }

    /// This attempt with what `kept` says about funding and letting go, for the swaps they share, or nil when
    /// it leaves out a swap that was let go. A caller's copy can be older than the gate's write.
    fileprivate func keepingFunding(of kept: Self) -> Self? {
        var merged = self
        for leg in kept.legs {
            var isHere = false
            for index in merged.sells.indices where merged.sells[index].ids == leg.ids {
                isHere = true
                if leg.fundingMaySign == true { merged.sells[index].fundingMaySign = true }
                if leg.released { merged.sells[index].released = true }
            }
            if merged.send?.ids == leg.ids {
                isHere = true
                if leg.fundingMaySign == true { merged.send?.fundingMaySign = true }
                if leg.released { merged.send?.released = true }
            }
            if leg.released, !isHere { return nil }
        }
        return merged
    }
}
