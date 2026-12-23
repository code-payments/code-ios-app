//
//  WithdrawQuoteLanding.swift
//  FlipcashCore
//

import Foundation

/// Where a refreshed Withdraw v2 estimate lands on review, measured against the estimate on screen
/// before the refresh. The shared cases are `quote_landings` in `test-vectors/withdraw_v2.json`.
public enum WithdrawQuoteLanding: Equatable, Sendable {

    /// The estimate went up, stayed, or dropped by no more than the threshold (3.5b): it updates in
    /// place and the swipe re-enables.
    case updated

    /// The estimate dropped by more than the threshold, at any size (3.5c): the user has to accept
    /// the new amount before anything can be submitted.
    case dropped

    /// The drop that still lands as ``updated``, in basis points of the previous estimate: 1%.
    public static let dropThresholdBps: Int64 = 100

    /// The landing for an estimate that moved from `previousMicros` to `newMicros`. A drop lands as
    /// ``dropped`` only when it is more than `dropThresholdBps` of `previousMicros`, compared on
    /// integer micros so an exact 1% drop stays ``updated``.
    public init(previousMicros: Int64, newMicros: Int64, dropThresholdBps: Int64 = Self.dropThresholdBps) {
        let drop = previousMicros - newMicros
        self = drop * 10_000 > previousMicros * dropThresholdBps ? .dropped : .updated
    }

    /// Whether "Accept New Amount" stands in place of the swipe.
    public var requiresAccept: Bool { self == .dropped }

    /// Whether the "Updated" pill shows.
    public var showsUpdatedPill: Bool { self == .updated }
}
