//
//  WithdrawSubmissionStore.swift
//  Flipcash
//

import Foundation
import FlipcashCore

/// What a Withdraw v2 send remembers across launches, per user: the swap and funding intent ids
/// each sell and the send started under, written before each call, so a retry or a status check
/// finds those swaps instead of starting second ones (Q2, Q3).
///
/// Swaps are matched by the kept swap id only, never by currency pair, so a collection payment's
/// conversion from the same currency is never taken for a withdrawal's.
@MainActor
final class WithdrawSubmissionStore {

    /// The ids one swap started under.
    struct KeptIDs: Codable, Equatable, Sendable {
        let swapID: Data
        let fundingIntentID: Data

        var swap: SwapId? { SwapId(data: swapID) }
        var fundingIntent: PublicKey? { try? PublicKey(fundingIntentID) }

        static func generate() -> KeptIDs {
            KeptIDs(swapID: SwapId.generate().value, fundingIntentID: KeyPair.generate()!.publicKey.data)
        }
    }

    /// One planned sell of a currency into Dollars.
    struct KeptSell: Codable, Equatable, Sendable {
        /// The source's mint in base58, the planner id.
        let source: String
        /// What the sell takes from the source, fee included, in display micros.
        let soldMicros: Int64
        let ids: KeptIDs
        /// Set once the sell read back finalized. A completed sell is never sold again.
        var completed: Bool = false
    }

    /// The send of Dollars out as USDC.
    struct KeptSend: Codable, Equatable, Sendable {
        let ids: KeptIDs
        /// When the call started. A send whose call never returned can still land until its
        /// blockhash expires.
        let startedAt: Date
        /// Whether `withdrawAsUSDC` returned, with success or an error. A send whose call returned
        /// and that the server doesn't know can no longer land.
        var callReturned: Bool = false
    }

    /// One swipe's attempt.
    struct Attempt: Codable, Equatable, Sendable {
        /// When the swipe committed. The 4.2 clock runs from here, in wall-clock time (Q48).
        let startedAt: Date
        /// The amount entered, in display micros.
        let amountMicros: Int64
        /// What the review said arrives, in display micros.
        let receiveMicros: Int64
        /// What arrives in USDC micros, for the receipt.
        let usdcMicros: Int64
        /// The display currency's code.
        let currency: String
        /// The USDC destination owner in base58.
        let destination: String
        var sells: [KeptSell] = []
        var send: KeptSend?
        /// Set once the attempt's Withdrawal event fired, so a resume or status check never fires
        /// it a second time (Q32).
        var reported: Bool = false

        /// The sells that read back finalized.
        var completedSells: [KeptSell] { sells.filter(\.completed) }
    }

    private let defaults: UserDefaults
    private let key: String

    init(userID: UserID, defaults: UserDefaults = .standard) {
        self.defaults = defaults
        self.key = "withdrawV2.attempt.\(userID.uuidString)"
    }

    /// The attempt this account kept, or nil.
    var attempt: Attempt? {
        guard let data = defaults.data(forKey: key) else { return nil }
        return try? JSONDecoder().decode(Attempt.self, from: data)
    }

    /// Writes `attempt`, replacing any kept one. Callers write before each call that can move
    /// money, so the ids survive the app being killed mid-call.
    func save(_ attempt: Attempt) {
        guard let data = try? JSONEncoder().encode(attempt) else { return }
        defaults.set(data, forKey: key)
    }

    /// Changes the kept attempt in place. Does nothing when none is kept.
    func update(_ change: (inout Attempt) -> Void) {
        guard var attempt else { return }
        change(&attempt)
        save(attempt)
    }

    /// Forgets the kept attempt, once nothing it started can still move.
    func clear() {
        defaults.removeObject(forKey: key)
    }
}
