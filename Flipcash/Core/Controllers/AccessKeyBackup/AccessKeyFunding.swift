//
//  AccessKeyFunding.swift
//  Flipcash
//

import Foundation

/// The pass-through payment rules for Access Key funding (spec "Pass-through payments"), as pure
/// functions so both apps run the shared `access_key_funding.json` vectors through them.
nonisolated enum AccessKeyFunding {

    /// Seconds after the anchor before an unresolved hold with no pending top-up times out.
    static let holdTimeout: TimeInterval = 600

    /// Seconds after the anchor before an unresolved hold times out even with a pending top-up.
    static let holdCap: TimeInterval = 3600

    /// Seconds before the hold start that still count when the feed cursor is lost.
    static let cursorGrace: TimeInterval = 60

    /// Seconds after the account's last open hold resolves before the end-of-hold check runs.
    static let endOfHoldDelay: TimeInterval = 10

    // MARK: - Funded -

    /// Whether any holding is above zero raw quarks.
    static func funded(_ holdings: [UInt64]) -> Bool {
        holdings.contains { $0 > 0 }
    }

    // MARK: - Resolve -

    /// What `GetPaymentIntentId` answered; nil when the call failed or was not made.
    enum IntentStatus: Sendable {
        case alreadyPaid
        case ok
    }

    /// What became of the Apple Pay charge for the hold's top-up.
    enum Charge: String, Codable, Sendable {
        /// Authorized, or not refused yet.
        case authorized
        case declined
        case cancelled
        case topUpFailed
    }

    /// The request's state as the server last answered it.
    enum RequestState: Sendable {
        case open
        case closed
        case expired
        case completed
        /// The server no longer returns the request.
        case missing
        /// The server gave no usable answer.
        case unknown
    }

    /// How a hold resolves; ``unknown`` keeps holding.
    enum Resolution: String, Codable, Sendable {
        case paid
        case notCharged
        case notPaid
        case timedOut
        case unknown
    }

    /// Resolves a hold from the server's answers and the time since its anchor; first match wins.
    static func resolve(
        intentStatus: IntentStatus?,
        payerRecordPaid: Bool,
        charge: Charge,
        requestState: RequestState,
        topUpPending: Bool,
        sinceAnchor: TimeInterval
    ) -> Resolution {
        if intentStatus == .alreadyPaid || payerRecordPaid {
            return .paid
        }
        switch charge {
        case .declined, .cancelled, .topUpFailed:
            return .notCharged
        case .authorized:
            break
        }
        switch requestState {
        case .closed, .expired, .completed, .missing:
            return .notPaid
        case .open, .unknown:
            break
        }
        if sinceAnchor >= holdCap || (!topUpPending && sinceAnchor >= holdTimeout) {
            return .timedOut
        }
        return .unknown
    }

    // MARK: - End-of-hold check -

    /// The kind of an activity feed entry, as far as funding goes.
    enum FeedKind: Sendable {
        case received
        case deposited
        case bought
        case other
    }

    /// One activity feed entry fetched for the end-of-hold check.
    struct FeedItem: Sendable {
        /// The entry's kind.
        let kind: FeedKind
        /// Whether the entry's state is COMPLETED.
        let isCompleted: Bool
        /// When the entry happened.
        let date: Date
        /// Whether the entry came after the hold's cursor; ignored when the cursor is lost.
        let isAfterCursor: Bool
    }

    /// The end-of-hold check's result.
    enum Check: Sendable {
        case eligible
        case notEligible
        /// A fetch failed; the check runs again on the next foreground.
        case owed
    }

    /// One holding read for the end-of-hold check.
    struct Balance: Sendable, Equatable {
        /// The holding's raw quarks.
        let quarks: UInt64
        /// Whether the holding is in the token a pass-through top-up lands in.
        let isTopUpToken: Bool
    }

    /// One cent in raw quarks of a dollar-pegged token with `decimals` decimals.
    static func oneCent(decimals: Int) -> UInt64 {
        (0..<max(0, decimals - 2)).reduce(1) { value, _ in value * 10 }
    }

    /// Decides the end-of-hold check from the feed and the balances; nil means that fetch failed.
    /// After a paid outcome, a top-up token balance under `dustFloor` quarks is rounding and
    /// doesn't count.
    static func endOfHold(
        holdStart: Date,
        cursorKnown: Bool,
        feed: [FeedItem]?,
        balances: [Balance]?,
        afterPaid: Bool,
        dustFloor: UInt64
    ) -> Check {
        guard let feed, let balances else { return .owed }
        let earliest = holdStart.addingTimeInterval(-cursorGrace)
        let received = feed.contains { item in
            switch item.kind {
            case .received:
                guard item.isCompleted else { return false }
                return cursorKnown ? item.isAfterCursor : item.date >= earliest
            case .deposited, .bought, .other:
                return false
            }
        }
        let counted = balances.filter { !(afterPaid && $0.isTopUpToken && $0.quarks < dustFloor) }
        return received || funded(counted.map(\.quarks)) ? .eligible : .notEligible
    }
}
