//
//  GroupPaymentRequest+Lifecycle.swift
//  FlipcashCore
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation

extension GroupPaymentRequest {

    /// The status as of `now`: an OPEN request whose deadline has passed reads as EXPIRED. One with
    /// no deadline stays OPEN.
    public func effectiveStatus(at now: Date) -> Status {
        switch status {
        case .open:
            if let endsAt, endsAt <= now {
                return .expired
            }
            return .open
        case .completed, .closed, .expired, .unknown:
            return status
        }
    }

    /// When the request ended as of `now`, taking the deadline for a request that expired on the clock.
    public func effectiveClosedAt(at now: Date) -> Date? {
        switch status {
        case .open:
            guard let endsAt, endsAt <= now else { return nil }
            return endsAt
        case .completed, .closed, .expired, .unknown:
            return closedAt ?? endsAt
        }
    }

    /// Whether the request has stopped taking payments as of `now`.
    public func isEnded(at now: Date) -> Bool {
        switch effectiveStatus(at: now) {
        case .open:                                    false
        case .completed, .closed, .expired, .unknown:  true
        }
    }

    /// The sum of every share's amount, in the split's currency.
    public var requestedNative: Decimal {
        (split?.shares ?? []).reduce(Decimal.zero) { $0 + Decimal($1.nativeAmount) }
    }

    /// The sum of the paid shares' amounts, in the split's currency.
    public var paidNative: Decimal {
        (split?.shares ?? []).filter(\.isPaid).reduce(Decimal.zero) { $0 + Decimal($1.nativeAmount) }
    }

    /// The paid share of the total, from 0 to 1; a COMPLETED request is always 1.
    public var paidFraction: Double {
        if status == .completed { return 1 }
        let requested = requestedNative
        guard requested > 0 else { return 0 }
        return min(1, (paidNative / requested).doubleValue)
    }

    /// The paid share of the total as of `date`, from 0 to 1: the creator's own share, which is paid
    /// from creation, plus every share paid at or before `date`. `counting` is a member whose share
    /// counts whatever its `paidAt`, for a payment this copy of the request doesn't show yet.
    ///
    /// Unlike ``paidFraction`` a COMPLETED request gets no shortcut to 1: this reads a moment in
    /// the request's past.
    public func paidFraction(asOf date: Date, counting payer: UserID? = nil) -> Double {
        let requested = requestedNative
        guard requested > 0 else { return 0 }
        let paid = (split?.shares ?? []).filter { share in
            if share.settlement == .creator { return true }
            if let payer, share.userID == payer { return true }
            guard share.isPaid, let paidAt = share.paidAt else { return false }
            return paidAt <= date
        }.reduce(Decimal.zero) { $0 + Decimal($1.nativeAmount) }
        return min(1, (paid / requested).doubleValue)
    }

    /// The share owed by `userID`, if any.
    public func share(for userID: UserID) -> Share? {
        split?.shares.first { $0.userID == userID }
    }

    /// The copy of a request to keep when `incoming` arrives for one already held as `existing`.
    ///
    /// The greater version wins whole; at an equal version EXPIRED beats OPEN, since expiry can land
    /// without a version bump.
    public static func merged(existing: GroupPaymentRequest, incoming: GroupPaymentRequest) -> GroupPaymentRequest {
        if incoming.version != existing.version {
            return incoming.version > existing.version ? incoming : existing
        }
        if existing.status == .expired && incoming.status == .open {
            return existing
        }
        return incoming
    }
}

// MARK: - Live updates -

extension GroupPaymentRequest {

    /// What a batch of live updates did to a held copy.
    public enum UpdateOutcome: Hashable, Sendable {
        /// The batch is at or below the held version; the copy is unchanged.
        case ignored
        /// The batch applied; this is the new copy, at the batch's version.
        case applied(GroupPaymentRequest)
        /// The batch can't be trusted against this copy (a missed version, or an update it can't apply);
        /// nothing was applied and the request needs a refetch.
        case refetch
    }

    /// Applies one `updates` batch at `version` to this copy, by `PaymentRequestUpdate`'s rules.
    ///
    /// V <= L is ignored; V == L + 1 applies every update in order and sets the version to V; V > L + 1
    /// asks for a refetch. A batch holding an update this copy can't apply (an unknown kind, a share
    /// without a user or that the copy doesn't have, a status other than COMPLETED or CLOSED) applies
    /// none of it and asks for a refetch, as does any batch for a copy of a kind this build doesn't know.
    ///
    /// A payer update changes nothing here: the copy holds no payer list, and what a payment changes
    /// on it comes in the same batch, as the share update (a split) and the summary update.
    public func applying(version: UInt64, updates: [DecodedPaymentRequestUpdate.Change.Update]) -> UpdateOutcome {
        guard version > self.version else { return .ignored }
        guard version == self.version + 1, split != nil || collection != nil else { return .refetch }

        var shares = split?.shares
        var status = self.status
        var closedAt = self.closedAt
        var payerSummary = self.payerSummary
        for update in updates {
            switch update {
            case .sharePaid(let share):
                guard
                    let userID = share.userID,
                    let index = shares?.firstIndex(where: { $0.userID == userID })
                else {
                    return .refetch
                }
                shares?[index] = share
            case .statusChanged(let newStatus, let newClosedAt):
                switch newStatus {
                case .completed, .closed:
                    status = newStatus
                    // An update that leaves closedAt unset keeps the held copy's.
                    closedAt = newClosedAt ?? closedAt
                case .open, .expired, .unknown:
                    return .refetch
                }
            case .payerChanged:
                break
            case .payerSummaryChanged(let summary):
                payerSummary = summary
            case .unknown:
                return .refetch
            }
        }

        return .applied(GroupPaymentRequest(
            id: id,
            creator: creator,
            createdAt: createdAt,
            status: status,
            closedAt: closedAt,
            version: version,
            kind: kind,
            chatID: chatID,
            split: split.map { Split(text: $0.text, currency: $0.currency, endsAt: $0.endsAt, shares: shares ?? $0.shares) },
            collection: collection,
            payerSummary: payerSummary
        ))
    }
}

// MARK: - Deadline -

extension GroupPaymentRequest {

    /// What the status line says, before it is put into words.
    public enum Deadline: Hashable, Sendable {
        case daysLeft(Int)
        case hoursLeft(Int)
        case minutesLeft(Int)
        /// Open with no deadline: the request stays open until its creator closes it.
        case noDeadline
        case paidInFull
        case closed
        case expired
    }

    /// The status line's state as of `now`. More than 24 hours left reads in days rounded up, so
    /// "1 day" never appears; 1–24 hours in hours rounded up; under an hour in minutes rounded up.
    /// The days and hours bands forgive a 5-minute grace before rounding up: `endsAt` is the creator's
    /// device clock plus the preset, so a viewer whose clock runs behind (or a screen that is a minute
    /// stale) would otherwise read a fresh 7-day request as "8 days". Minutes get no grace.
    public func deadline(at now: Date) -> Deadline {
        switch effectiveStatus(at: now) {
        case .completed:          return .paidInFull
        case .closed:             return .closed
        case .expired, .unknown:  return .expired
        case .open:
            guard let endsAt else { return .noDeadline }
            let remaining = endsAt.timeIntervalSince(now)
            let hour: TimeInterval = 60 * 60
            let day: TimeInterval = 24 * hour
            let grace: TimeInterval = 5 * 60
            if remaining > day + grace {
                return .daysLeft(Int(((remaining - grace) / day).rounded(.up)))
            }
            if remaining >= hour {
                return .hoursLeft(min(24, max(1, Int(((remaining - grace) / hour).rounded(.up)))))
            }
            return .minutesLeft(max(1, Int((remaining / 60).rounded(.up))))
        }
    }
}

// MARK: - Deck -

extension GroupPaymentRequest {

    /// Whether `userID` has an unpaid share in this request while it is open as of `now`. The creator
    /// never owes on their own request.
    public func isOwed(by userID: UserID, at now: Date) -> Bool {
        guard userID != creator, effectiveStatus(at: now) == .open, let share = share(for: userID) else { return false }
        return !share.isPaid
    }

    /// The requests a chat's deck shows as of `now`, in deck order: open requests `viewer` owes on,
    /// then the other open requests, each by nearest deadline. A request that has ended is never in it.
    public static func deckOrder(_ requests: [GroupPaymentRequest], viewer: UserID? = nil, at now: Date) -> [GroupPaymentRequest] {
        requests
            .filter { $0.effectiveStatus(at: now) == .open }
            .sorted { lhs, rhs in
                if let viewer {
                    let lhsOwed = lhs.isOwed(by: viewer, at: now)
                    if lhsOwed != rhs.isOwed(by: viewer, at: now) { return lhsOwed }
                }
                return (lhs.endsAt ?? .distantFuture) < (rhs.endsAt ?? .distantFuture)
            }
    }

    /// The earliest deadline after `now` among `requests`, when the deck next loses a request on the clock.
    public static func nextExpiry(of requests: [GroupPaymentRequest], after now: Date) -> Date? {
        requests.compactMap(\.endsAt).filter { $0 > now }.min()
    }
}
