//
//  IntentLogID.swift
//  FlipcashCore
//

import Foundation

/// How an intent ID appears in logs: in full, or masked to its last six base58 characters when sensitive.
struct IntentLogID: Sendable, Equatable {

    /// Characters of the base58 ID kept when masked.
    static let suffixLength = 6

    let id: PublicKey

    /// Whether the ID is a server-issued secret (such as a payment request's `payment_intent_id`)
    /// that must never be logged in full during submission or settlement.
    let isSensitive: Bool

    /// The ID to log before the intent settles or after it fails.
    var pending: String {
        masked
    }

    /// The ID to log once the intent has succeeded.
    var settled: String {
        masked
    }

    private var masked: String {
        isSensitive ? "…" + String(id.base58.suffix(Self.suffixLength)) : id.base58
    }
}
