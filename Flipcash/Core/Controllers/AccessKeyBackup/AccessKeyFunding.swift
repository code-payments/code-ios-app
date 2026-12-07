//
//  AccessKeyFunding.swift
//  Flipcash
//

import Foundation
import FlipcashCore

/// The Access Key prompt's funded rule and presentation gate (spec A2), as pure functions so both
/// apps run the shared `access_key_funding.json` vectors through them.
nonisolated enum AccessKeyFunding {

    /// One settled holding: a mint and its raw quarks.
    struct Holding: Sendable, Equatable {
        let mint: PublicKey
        let quarks: UInt64
    }

    /// One cent in raw quarks of a dollar-pegged token with `decimals` decimals.
    static func oneCent(decimals: Int) -> UInt64 {
        (0..<max(0, decimals - 2)).reduce(1) { value, _ in value * 10 }
    }

    /// The smallest USDF balance that counts as funded: one cent.
    static let usdfMinQuarks: UInt64 = oneCent(decimals: MintMetadata.usdf.decimals)

    /// Whether any holding meets the minimum: USDF at least ``usdfMinQuarks``, any other token above zero.
    static func funded(_ holdings: [Holding]) -> Bool {
        holdings.contains { $0.mint == PublicKey.usdf ? $0.quarks >= usdfMinQuarks : $0.quarks > 0 }
    }

    /// Everything the prompt reads when it asks whether it may present.
    struct Presentation: Sendable {
        var backedUp: Bool
        /// The first server balance load has finished; a cached balance never counts.
        var firstLoadDone: Bool
        /// The Groups root with nothing presented, or an app foreground that no payment or sheet holds.
        var atPresentationPoint: Bool
        /// An Apple Pay request payment is in flight: Pay was tapped and no result has come back.
        var paymentInFlight: Bool
        /// A pending top-up record counts as in flight; after a relaunch only while its request is open.
        var pendingTopUpRecord: Bool
        /// A payment result came back and the balance refresh that follows it hasn't.
        var balanceRefreshOwed: Bool
        var holdings: [Holding]
        /// The debug flag counts the account as funded whatever it holds.
        var treatsAsFunded = false
    }

    /// Whether the prompt presents now.
    static func shouldPresent(_ presentation: Presentation) -> Bool {
        guard !presentation.backedUp,
              presentation.firstLoadDone,
              presentation.atPresentationPoint,
              !presentation.paymentInFlight,
              !presentation.pendingTopUpRecord,
              !presentation.balanceRefreshOwed
        else { return false }
        return presentation.treatsAsFunded || funded(presentation.holdings)
    }
}
