//
//  StoreUnit.swift
//  FlipcashStore
//

import Foundation

/// A group of store tables that is versioned, migrated or rebuilt as one; every table belongs to exactly one unit.
nonisolated public enum StoreUnit: String, CaseIterable, Sendable {

    // Durable
    case chat
    case groupKeys
    case contacts

    // Cache
    case activity
    case rates
    case balance
    case mint
    case limits
    case verifiedReserve
    case profile
    case userProfile
    case userFlags
    case blocklist
    case flipcashContact
    case paymentRequest

    /// Whether a unit keeps its rows across a version change or is dropped and refilled from sync.
    public enum Kind: Sendable {
        /// Migrated in place; a version change never drops its rows.
        case durable
        /// Dropped and recreated when its version changes; sync refills it.
        case cache
    }

    /// Whether this unit's rows survive a version change.
    public var kind: Kind {
        switch self {
        case .chat, .groupKeys, .contacts:
            return .durable
        case .activity, .rates, .balance, .mint, .limits, .verifiedReserve, .profile, .userProfile,
             .userFlags, .blocklist, .flipcashContact, .paymentRequest:
            return .cache
        }
    }

    /// The SQL names of the tables this unit owns.
    public var tables: [String] {
        switch self {
        case .chat:
            return [
                ConversationTable.name,
                ConversationMessageTable.name,
                ConversationMemberTable.name,
                ConversationHistoryGapTable.name,
                GroupMembershipTable.name,
            ]
        case .groupKeys:
            return [GroupKeyEnvelopeTable.name]
        case .contacts:
            return [ContactSyncStateTable.name, LocalContactsSnapshotTable.name]
        case .activity:
            return [
                ActivityTable.name,
                CashLinkMetadataTable.name,
                SwapMetadataTable.name,
                BoostedReactionTable.name,
                RequestedPaymentTable.name,
                ReturnedPaymentTable.name,
            ]
        case .rates:
            return [RateTable.name, VerifiedRateTable.name]
        case .balance:
            return [BalanceTable.name]
        case .mint:
            return [MintTable.name]
        case .limits:
            return [LimitsTable.name]
        case .verifiedReserve:
            return [VerifiedReserveTable.name]
        case .profile:
            return [ProfileTable.name]
        case .userProfile:
            return [UserProfileTable.name]
        case .userFlags:
            return [UserFlagsTable.name]
        case .blocklist:
            return [BlocklistTable.name]
        case .flipcashContact:
            return [FlipcashContactTable.name]
        case .paymentRequest:
            return [PaymentRequestTable.name]
        }
    }

    /// Returns the unit that owns `table`, or `nil` when no unit claims it.
    public static func owning(table: String) -> StoreUnit? {
        allCases.first { $0.tables.contains(table) }
    }
}
