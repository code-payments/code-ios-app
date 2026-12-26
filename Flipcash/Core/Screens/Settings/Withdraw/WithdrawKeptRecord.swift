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
        approvalEarlierSells.map { ($0, .finished) }
            + sells.compactMap { sell in
                if sell.completed { return (sell, .finished) }
                return sell.mayLand ? (sell, .uncertain) : nil
            }
    }

    /// The finished sells of this attempt's own approval that earlier attempts made. The sells of the
    /// approvals before it are not sales against this one.
    private var approvalEarlierSells: ArraySlice<WithdrawSubmissionStore.KeptSell> {
        (earlier?.sells ?? []).dropFirst(priorApprovalSells ?? 0)
    }

    /// The record the swipe decides on.
    ///
    /// The record is passed on as it is stored, figures and all, so ``WithdrawInterruptedSwipe`` reads
    /// what the swipe may do with it and fails closed on the rest: a tag nothing reads, a tagged record
    /// that lacks a figure, an untagged one that carries one (B9, B10). Nothing here repairs a record
    /// into one that reads. A record from an installed build has no tag and none of those figures.
    var interruptedRecord: WithdrawInterruptedSwipe.Record {
        func sale(_ entry: (sell: WithdrawSubmissionStore.KeptSell, state: WithdrawInterruptedSwipe.Sale.State)) -> WithdrawInterruptedSwipe.Sale {
            WithdrawInterruptedSwipe.Sale(
                source: entry.sell.source,
                state: entry.state,
                approvedQuarks: entry.sell.approvedQuarks,
                soldQuarks: entry.sell.soldQuarks,
                expectedDeliveredQuarks: entry.state == .finished ? entry.sell.netQuarks : nil
            )
        }
        let sales = interruptedSales.map(sale)

        if let tag = authorization.terms {
            let entered = authorization.enteredQuarks
            let (net, underflow) = authorization.amountQuarks.subtractingReportingOverflow(authorization.feeQuarks)
            return WithdrawInterruptedSwipe.Record(
                tag: tag,
                attemptID: id.uuidString,
                currency: currency,
                amountMicros: amountMicros,
                amountQuarks: entered ?? authorization.amountQuarks,
                // A tagged record without the amount entered has no send to read.
                sendQuarks: entered == nil ? nil : authorization.amountQuarks,
                feeQuarks: authorization.feeQuarks,
                signedNetQuarks: underflow ? nil : net,
                approvedConversionQuarks: approvedConversionQuarks,
                // The Dollars held before this approval's first sale.
                dollarsBeforeQuarks: (approvalEarlierSells.first ?? sells.first)?.dollarsBefore,
                sales: sales,
                destination: destination
            )
        }
        // What the first approval of this conversion stored.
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
            approvedConversionQuarks: approvedConversionQuarks,
            sales: sales,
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
