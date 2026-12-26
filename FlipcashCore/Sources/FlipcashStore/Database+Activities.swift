//
//  Database+Activities.swift
//  Code
//
//  Created by Dima Bart on 2025-04-11.
//

import Foundation
import FlipcashCore
import SQLite

nonisolated extension Database {
    
    // MARK: - Get -
    
    /// The newest settled activity, completed or failed, which the next sync pages from.
    public func getLatestActivityID() throws -> PublicKey? {
        let statement = try reader.prepareRowIterator("""
        SELECT
            a.id
        FROM activity a
        WHERE a.state IN (2, 3)
        ORDER BY a.date DESC
        LIMIT 1;
        """)
        
        let aTable = ActivityTable()
        
        let ids = try statement.map { row in
            row[aTable.id]
        }
        
        return ids.first
    }
    
    /// The activities to ask the server about again: every pending entry, and a withdrawal whose own
    /// entry completed while its swap is still pending.
    public func getPendingActivityIDs() throws -> [PublicKey] {
        let statement = try reader.prepareRowIterator("""
        SELECT
            a.id
        FROM activity a
        LEFT JOIN swapMetadata s ON s.id = a.id
        WHERE a.state = 1 OR (a.kind = 3 AND s.state = 1)
        ORDER BY a.date DESC;
        """)
        
        let aTable = ActivityTable()
        
        let ids = try statement.map { row in
            row[aTable.id]
        }
        
        return ids
    }
    
    /// Async wrapper that runs the synchronous ``getActivities(mint:)`` off
    /// the main thread. The underlying SQLite.swift `Connection` already
    /// serialises access through its own dispatch queue; this wrapper only
    /// hops off main so the caller's actor isn't blocked on up-to-1024
    /// `NSDateFormatter.dateFromString(_:)` calls.
    public func getActivities(mint: PublicKey) async throws -> [Activity] {
        try await withCheckedThrowingContinuation { continuation in
            DispatchQueue.global(qos: .userInitiated).async {
                do {
                    let activities = try self.getActivities(mint: mint)
                    continuation.resume(returning: activities)
                } catch {
                    continuation.resume(throwing: error)
                }
            }
        }
    }

    public func getActivities(mint: PublicKey) throws -> [Activity] {
        let statement = try reader.prepareRowIterator("""
        SELECT
            a.id,
            a.kind,
            a.state,
            a.title,
            a.quarks,
            a.nativeAmount,
            a.currency,
            a.mint,
            a.date,
            a.counterpartyUserID,
            a.counterpartyPhone,

            c.vault,
            c.canCancel,

            s.fromMint,
            s.fromQuarks,
            s.fromNativeAmount,
            s.fromCurrency,
            s.toMint,
            s.toQuarks,
            s.toNativeAmount,
            s.toCurrency,
            s.feeNativeAmount,
            s.feeCurrency,
            s.state AS swapState,

            b.conversationID AS boostConversationID,
            b.messageID AS boostMessageID,
            b.emoji AS boostEmoji,

            r.conversationID AS requestConversationID,
            r.paymentRequestID AS requestPaymentRequestID,

            rp.conversationID AS returnConversationID,
            rp.messageID AS returnMessageID

        FROM activity a

        LEFT JOIN cashLinkMetadata c ON c.id = a.id
        LEFT JOIN swapMetadata s ON s.id = a.id
        LEFT JOIN boostedReaction b ON b.id = a.id
        LEFT JOIN requestedPayment r ON r.id = a.id
        LEFT JOIN returnedPayment rp ON rp.id = a.id

        WHERE a.mint = ?

        ORDER BY a.date DESC
        LIMIT 1024;
        """, bindings: Blob(bytes: mint.bytes))
        
        return try statement.map(makeActivity)
    }

    /// The unified, cross-mint recent activity for the wallet preview: the newest
    /// `limit` activities regardless of token. `getActivities(mint:)` is the
    /// per-token slice; this is the "everything" feed.
    public func getRecentActivities(limit: Int) throws -> [Activity] {
        let statement = try reader.prepareRowIterator("""
        SELECT
            a.id,
            a.kind,
            a.state,
            a.title,
            a.quarks,
            a.nativeAmount,
            a.currency,
            a.mint,
            a.date,
            a.counterpartyUserID,
            a.counterpartyPhone,

            c.vault,
            c.canCancel,

            s.fromMint,
            s.fromQuarks,
            s.fromNativeAmount,
            s.fromCurrency,
            s.toMint,
            s.toQuarks,
            s.toNativeAmount,
            s.toCurrency,
            s.feeNativeAmount,
            s.feeCurrency,
            s.state AS swapState,

            b.conversationID AS boostConversationID,
            b.messageID AS boostMessageID,
            b.emoji AS boostEmoji,

            r.conversationID AS requestConversationID,
            r.paymentRequestID AS requestPaymentRequestID,

            rp.conversationID AS returnConversationID,
            rp.messageID AS returnMessageID

        FROM activity a

        LEFT JOIN cashLinkMetadata c ON c.id = a.id
        LEFT JOIN swapMetadata s ON s.id = a.id
        LEFT JOIN boostedReaction b ON b.id = a.id
        LEFT JOIN requestedPayment r ON r.id = a.id
        LEFT JOIN returnedPayment rp ON rp.id = a.id

        ORDER BY a.date DESC
        LIMIT ?;
        """, bindings: limit)

        return try statement.map(makeActivity)
    }

    /// The stored activity with this `id`, or `nil` when the store has none. An open details screen
    /// re-reads its entry through this as the feed settles it.
    public func getActivity(id: PublicKey) throws -> Activity? {
        let statement = try reader.prepareRowIterator("""
        SELECT
            a.id,
            a.kind,
            a.state,
            a.title,
            a.quarks,
            a.nativeAmount,
            a.currency,
            a.mint,
            a.date,
            a.counterpartyUserID,
            a.counterpartyPhone,

            c.vault,
            c.canCancel,

            s.fromMint,
            s.fromQuarks,
            s.fromNativeAmount,
            s.fromCurrency,
            s.toMint,
            s.toQuarks,
            s.toNativeAmount,
            s.toCurrency,
            s.feeNativeAmount,
            s.feeCurrency,
            s.state AS swapState,

            b.conversationID AS boostConversationID,
            b.messageID AS boostMessageID,
            b.emoji AS boostEmoji,

            r.conversationID AS requestConversationID,
            r.paymentRequestID AS requestPaymentRequestID,

            rp.conversationID AS returnConversationID,
            rp.messageID AS returnMessageID

        FROM activity a

        LEFT JOIN cashLinkMetadata c ON c.id = a.id
        LEFT JOIN swapMetadata s ON s.id = a.id
        LEFT JOIN boostedReaction b ON b.id = a.id
        LEFT JOIN requestedPayment r ON r.id = a.id
        LEFT JOIN returnedPayment rp ON rp.id = a.id

        WHERE a.id = ?

        LIMIT 1;
        """, bindings: Blob(bytes: id.bytes))

        return try statement.map(makeActivity).first
    }

    /// Maps a joined activity row into an ``Activity``. Shared by the per-mint,
    /// cross-mint and by-id queries, which select the same columns.
    private func makeActivity(_ row: RowIterator.Element) -> Activity {
        let a = ActivityTable()
        let kind = Activity.Kind(rawValue: row[a.kind])!
        let mint = row[a.mint]
        let currency = row[a.currency]
        let onChain = TokenAmount(quarks: row[a.quarks], mint: mint)
        let nativeAmount = FiatAmount(
            value: Decimal(row[a.nativeAmount]),
            currency: currency,
        )
        // Synthesize the FX rate from the stored amounts. For USDF this is
        // the correct native-per-USD FX; for bonded mints it is a per-token
        // rate (the proto doesn't carry an exchange rate on this surface,
        // and storing one is out of scope for this fix).
        let fx: Decimal = onChain.decimalValue > 0
            ? nativeAmount.value / onChain.decimalValue
            : 1
        return Activity(
            id: row[a.id],
            state: .init(rawValue: row[a.state]) ?? .unknown,
            kind: kind,
            title: row[a.title],
            exchangedFiat: ExchangedFiat(
                onChainAmount: onChain,
                nativeAmount: nativeAmount,
                currencyRate: Rate(fx: fx, currency: currency),
            ),
            date: row[a.date],
            metadata: metadata(for: kind, row: row),
            counterparty: Activity.Counterparty(userID: row[a.counterpartyUserID], phone: row[a.counterpartyPhone]),
            boostedReaction: boostedReaction(from: row),
            requestedPayment: requestedPayment(from: row),
            returnedPayment: returnedPayment(from: row)
        )
    }

    /// Reads the joined `returnedPayment` columns, aliased in the SELECT. Both are NULL for a payment
    /// that returned nothing.
    private func returnedPayment(from row: RowIterator.Element) -> Activity.ReturnedPayment? {
        guard
            let conversationID = row[Expression<Data?>("returnConversationID")],
            let messageID      = row[Expression<UInt64?>("returnMessageID")]
        else {
            return nil
        }

        return Activity.ReturnedPayment(
            conversationID: ConversationID(data: conversationID),
            messageID: MessageID(value: messageID)
        )
    }

    /// Reads the joined `requestedPayment` columns, aliased in the SELECT. Both are NULL for a payment
    /// that paid no request.
    private func requestedPayment(from row: RowIterator.Element) -> Activity.RequestedPayment? {
        guard
            let conversationID   = row[Expression<Data?>("requestConversationID")],
            let paymentRequestID = row[Expression<Data?>("requestPaymentRequestID")]
        else {
            return nil
        }

        return Activity.RequestedPayment(
            conversationID: ConversationID(data: conversationID),
            paymentRequestID: PaymentRequestID(data: paymentRequestID)
        )
    }

    /// Reads the joined `boostedReaction` columns, aliased in the SELECT to stay clear of the
    /// activity and swap columns. All three are NULL for a payment that boosted nothing.
    private func boostedReaction(from row: RowIterator.Element) -> Activity.BoostedReaction? {
        guard
            let conversationID = row[Expression<Data?>("boostConversationID")],
            let messageID      = row[Expression<UInt64?>("boostMessageID")],
            let emoji          = row[Expression<String?>("boostEmoji")]
        else {
            return nil
        }

        return Activity.BoostedReaction(
            conversationID: ConversationID(data: conversationID),
            messageID: MessageID(value: messageID),
            emoji: emoji
        )
    }

    private func metadata(for kind: Activity.Kind, row: RowIterator.Element) -> Activity.Metadata? {
        switch kind {
        case .gave, .received, .deposited, .paid, .distributed, .bought, .sold, .unknown:
            return nil
        case .cashLink:
            let table = CashLinkMetadataTable()
            return .cashLink(
                Activity.CashLinkMetadata(
                    vault:     row[table.vault],
                    canCancel: row[table.canCancel]
                )
            )
        case .swapped, .withdrew:
            return swapMetadata(from: row)
        }
    }

    /// Reads the joined `swapMetadata` columns. A `.swapped` row should always
    /// have a match, but the reads are optional so a withdrawal the server sent
    /// without a swap, or a legacy/un-persisted swap, degrades to no metadata
    /// instead of trapping on a NULL column. `s.state` is
    /// aliased to `swapState` in the SELECT to avoid colliding with `a.state`.
    private func swapMetadata(from row: RowIterator.Element) -> Activity.Metadata? {
        guard
            let fromMint   = row[Expression<PublicKey?>("fromMint")],
            let fromQuarks = row[Expression<UInt64?>("fromQuarks")],
            let fromNative = row[Expression<Double?>("fromNativeAmount")],
            let fromCurr   = row[Expression<CurrencyCode?>("fromCurrency")],
            let toMint     = row[Expression<PublicKey?>("toMint")],
            let feeNative  = row[Expression<Double?>("feeNativeAmount")],
            let feeCurr    = row[Expression<CurrencyCode?>("feeCurrency")]
        else {
            return nil
        }

        let toFiat: FiatAmount?
        if let toNative = row[Expression<Double?>("toNativeAmount")],
           let toCurr = row[Expression<CurrencyCode?>("toCurrency")] {
            toFiat = FiatAmount(value: Decimal(toNative), currency: toCurr)
        } else {
            toFiat = nil
        }

        return .swap(
            Activity.SwapMetadata(
                fromMint: fromMint,
                fromQuarks: fromQuarks,
                fromFiat: FiatAmount(value: Decimal(fromNative), currency: fromCurr),
                toMint: toMint,
                toQuarks: row[Expression<UInt64?>("toQuarks")],
                toFiat: toFiat,
                fee: FiatAmount(value: Decimal(feeNative), currency: feeCurr),
                state: Activity.SwapMetadata.State(rawValue: row[Expression<Int?>("swapState")] ?? 0) ?? .unknown
            )
        )
    }
    
    // MARK: - Insert -
    
    public func insertActivities(activities: [Activity]) throws {
        try activities.forEach {
            try insertActivity(activity: $0)
        }
    }
    
    private func insertActivity(activity: Activity) throws {
        try write { writer in
            let table = ActivityTable()
            try writer.run(
                table.table.upsert(
                    table.id           <- activity.id,
                    table.kind         <- activity.kind.rawValue,
                    table.state        <- activity.state.rawValue,
                    table.title        <- activity.title,
                    table.quarks       <- activity.exchangedFiat.onChainAmount.quarks,
                    table.nativeAmount <- activity.exchangedFiat.nativeAmount.doubleValue,
                    table.currency     <- activity.exchangedFiat.nativeAmount.currency,
                    table.mint         <- activity.exchangedFiat.mint,
                    table.date         <- activity.date,
                    table.counterpartyUserID <- activity.counterparty?.userID,
                    table.counterpartyPhone  <- activity.counterparty?.phone,

                    onConflictOf: table.id,
                )
            )
        
            switch activity.kind {
            case .gave, .received, .deposited, .paid, .distributed, .bought, .sold, .unknown:
                break
            case .cashLink:
                if case .cashLink(let metadata) = activity.metadata {
                    try insertCashLinkMetaData(id: activity.id, metadata: metadata)
                }
            case .swapped:
                if case .swap(let metadata) = activity.metadata {
                    try insertSwapMetadata(id: activity.id, metadata: metadata)
                }
            case .withdrew:
                if case .swap(let metadata) = activity.metadata {
                    try insertSwapMetadata(id: activity.id, metadata: metadata)
                } else {
                    // A re-sync whose withdrawal no longer carries a swap must not keep the old fee or state.
                    let swapTable = SwapMetadataTable()
                    try writer.run(swapTable.table.filter(swapTable.id == activity.id).delete())
                }
            }

            // A re-sync of the same activity replaces the row, so a boost the server no longer
            // reports is removed rather than left behind.
            let boostTable = BoostedReactionTable()
            if let boost = activity.boostedReaction {
                try writer.run(
                    boostTable.table.upsert(
                        boostTable.id             <- activity.id,
                        boostTable.conversationID <- boost.conversationID.data,
                        boostTable.messageID      <- boost.messageID.value,
                        boostTable.emoji          <- boost.emoji,

                        onConflictOf: boostTable.id,
                    )
                )
            } else {
                try writer.run(boostTable.table.filter(boostTable.id == activity.id).delete())
            }

            let requestTable = RequestedPaymentTable()
            if let payment = activity.requestedPayment {
                try writer.run(
                    requestTable.table.upsert(
                        requestTable.id               <- activity.id,
                        requestTable.conversationID   <- payment.conversationID.data,
                        requestTable.paymentRequestID <- payment.paymentRequestID.data,

                        onConflictOf: requestTable.id,
                    )
                )
            } else {
                try writer.run(requestTable.table.filter(requestTable.id == activity.id).delete())
            }

            let returnTable = ReturnedPaymentTable()
            if let payment = activity.returnedPayment {
                try writer.run(
                    returnTable.table.upsert(
                        returnTable.id             <- activity.id,
                        returnTable.conversationID <- payment.conversationID.data,
                        returnTable.messageID      <- payment.messageID.value,

                        onConflictOf: returnTable.id,
                    )
                )
            } else {
                try writer.run(returnTable.table.filter(returnTable.id == activity.id).delete())
            }
        }
    }

    private func insertCashLinkMetaData(id: PublicKey, metadata: Activity.CashLinkMetadata) throws {
        try write { writer in
            let table = CashLinkMetadataTable()
            try writer.run(
                table.table.upsert(
                    table.id        <- id,
                    table.vault     <- metadata.vault,
                    table.canCancel <- metadata.canCancel,

                    onConflictOf: table.id,
                )
            )
        }
    }

    private func insertSwapMetadata(id: PublicKey, metadata: Activity.SwapMetadata) throws {
        try write { writer in
            let table = SwapMetadataTable()
            try writer.run(
                table.table.upsert(
                    table.id               <- id,
                    table.fromMint         <- metadata.fromMint,
                    table.fromQuarks       <- metadata.fromQuarks,
                    table.fromNativeAmount <- metadata.fromFiat.doubleValue,
                    table.fromCurrency     <- metadata.fromFiat.currency,
                    table.toMint           <- metadata.toMint,
                    table.toQuarks         <- metadata.toQuarks,
                    table.toNativeAmount   <- metadata.toFiat?.doubleValue,
                    table.toCurrency       <- metadata.toFiat?.currency,
                    table.feeNativeAmount  <- metadata.fee.doubleValue,
                    table.feeCurrency      <- metadata.fee.currency,
                    table.state            <- metadata.state.rawValue,

                    onConflictOf: table.id,
                )
            )
        }
    }
}
