//
//  WithdrawSettlement.swift
//  Flipcash
//

import Foundation
import FlipcashCore

/// Whether a withdrawal may convert other currencies into Dollars.
nonisolated enum WithdrawConversions: Equatable, Sendable {
    /// Only Dollars already held can be withdrawn. No sale starts or is funded, and nothing a sale
    /// paid for is sent.
    case paused
    case available
}

/// The terms one sale into Dollars started under.
nonisolated struct WithdrawSale: Equatable, Sendable {
    let swapID: SwapId
    let fundingIntentID: PublicKey
    let source: PublicKey
    /// The exact token quarks the sale takes from `source`.
    let quarks: UInt64

    /// Whether the server recorded exactly these terms: a reserve sale into Dollars with no fee,
    /// funded by this sale's own intent.
    func matches(_ swap: PendingWithdrawSwap) -> Bool {
        swap.swapID == swapID
            && swap.fundingIntentID == fundingIntentID
            && swap.fromMint == source
            && swap.toMint == .usdf
            && swap.destinationOwner == nil
            && swap.amountQuarks == quarks
            && swap.feeQuarks == 0
    }
}

/// The primary accounts whose balances the server tracks itself, Dollars and every source sold.
///
/// The server credits a sale's Dollars before it calls the sale finalized only when it tracks the
/// Dollars account, so a balance proves nothing about a sale unless these accounts pass.
nonisolated struct WithdrawTrackedAccounts {
    let owner: PublicKey
    /// The token account expected for each mint.
    let vaults: [PublicKey: PublicKey]

    /// Throws ``WithdrawTransportError/accountsUntracked`` unless each mint in `vaults` is listed as
    /// a locked, tracked account at its own address, and every account listed is the owner's, has a
    /// known balance and is the only one of its mint.
    func check(_ accounts: [AccountInfo]) throws {
        let byMint = Dictionary(grouping: accounts, by: \.mint)
        guard byMint.allSatisfy({ $0.value.count == 1 }),
              accounts.allSatisfy({ $0.owner == owner && $0.authority == owner && $0.balanceSource != .unknown }) else {
            throw WithdrawTransportError.accountsUntracked
        }
        for (mint, vault) in vaults {
            guard let account = byMint[mint]?.first,
                  account.address == vault,
                  account.balanceSource == .cache,
                  account.managementState == .locked else {
                throw WithdrawTransportError.accountsUntracked
            }
        }
    }
}
