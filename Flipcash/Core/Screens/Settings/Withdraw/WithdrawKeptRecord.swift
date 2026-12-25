//
//  WithdrawKeptRecord.swift
//  Flipcash
//

import Foundation
import FlipcashCore

/// How a kept attempt reads to ``WithdrawInterruptedSwipe`` (B10).
extension WithdrawSubmissionStore.Attempt {

    /// A sale a swipe sees: every finished sell, earlier attempts' included, and every sell that may
    /// still land. A sell that never reached the server is not a sale.
    private var interruptedSales: [(sell: WithdrawSubmissionStore.KeptSell, state: WithdrawInterruptedSwipe.Sale.State)] {
        (earlier?.sells ?? []).map { ($0, .finished) }
            + sells.compactMap { sell in
                if sell.completed { return (sell, .finished) }
                return sell.mayLand ? (sell, .uncertain) : nil
            }
    }

    /// The record the swipe decides on.
    ///
    /// A record reads as tagged only when it carries every figure that reading needs: its tag, the
    /// approved conversion, each sale's share, and each finished sale's `sold`. Anything less (an
    /// attempt from an installed build, or one that carried its finished sells) reads as it did
    /// before B10: the amount the first approval stored, against the send a swipe plans.
    var interruptedRecord: WithdrawInterruptedSwipe.Record {
        let sales = interruptedSales
        let isTagged = authorization.terms == WithdrawAuthorization.amountIncludesFees
            && authorization.enteredQuarks != nil
            && approvedConversionQuarks != nil
            && sales.allSatisfy { $0.sell.approvedQuarks != nil && ($0.state == .uncertain || $0.sell.soldQuarks != nil) }

        func sale(_ entry: (sell: WithdrawSubmissionStore.KeptSell, state: WithdrawInterruptedSwipe.Sale.State)) -> WithdrawInterruptedSwipe.Sale {
            let isFinished = entry.state == .finished
            return WithdrawInterruptedSwipe.Sale(
                source: entry.sell.source,
                state: entry.state,
                approvedQuarks: isTagged ? entry.sell.approvedQuarks : nil,
                soldQuarks: isTagged && isFinished ? entry.sell.soldQuarks : nil,
                expectedDeliveredQuarks: isTagged && isFinished ? entry.sell.netQuarks : nil
            )
        }

        if isTagged, let entered = authorization.enteredQuarks {
            return WithdrawInterruptedSwipe.Record(
                tag: WithdrawAuthorization.amountIncludesFees,
                attemptID: id.uuidString,
                currency: currency,
                amountMicros: amountMicros,
                amountQuarks: entered,
                sendQuarks: authorization.amountQuarks,
                feeQuarks: authorization.feeQuarks,
                signedNetQuarks: authorization.approvedNetQuarks,
                approvedConversionQuarks: approvedConversionQuarks,
                // Only an attempt that made the withdrawal's first sale read the Dollars before it.
                dollarsBeforeQuarks: earlier == nil ? sells.first?.dollarsBefore : nil,
                sales: sales.map(sale),
                destination: destination
            )
        }
        // What the first approval of this conversion stored, as ``Converted/allowsSales`` read it.
        let approved = converted?.approved
        return WithdrawInterruptedSwipe.Record(
            tag: nil,
            attemptID: id.uuidString,
            currency: approved?.currency ?? currency,
            amountMicros: approved?.amountMicros ?? amountMicros,
            amountQuarks: approved?.amountQuarks ?? authorization.amountQuarks,
            sendQuarks: nil,
            feeQuarks: authorization.feeQuarks,
            signedNetQuarks: nil,
            approvedConversionQuarks: nil,
            sales: sales.map(sale),
            destination: destination
        )
    }

    /// What a review notes of this attempt: its id and its sales as they stand.
    var interruptedNote: WithdrawInterruptedSwipe.Noted {
        WithdrawInterruptedSwipe.Noted(
            attemptID: id.uuidString,
            sales: interruptedSales.map { .init(source: $0.sell.source, state: $0.state) }
        )
    }
}
