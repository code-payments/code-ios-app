//
//  MoneyActivityRowContent.swift
//  Flipcash
//

import Foundation
import FlipcashCore

/// A Recent Activity row on the Money screen (node 13729:744): the group a payment
/// moved in when the server says which one, and who and when underneath.
enum MoneyActivityRowContent {

    /// The conversation an activity happened in. Only boosts, requested payments
    /// and returned payments carry one; nothing else says.
    static func conversationID(
        boostedReaction: Activity.BoostedReaction?,
        requestedPayment: Activity.RequestedPayment?,
        returnedPayment: Activity.ReturnedPayment?
    ) -> ConversationID? {
        boostedReaction?.conversationID
            ?? requestedPayment?.conversationID
            ?? returnedPayment?.conversationID
    }

    /// The group's name when there is one, otherwise today's row title.
    static func title(groupName: String?, fallback: String) -> String {
        guard let groupName, !groupName.isEmpty else { return fallback }
        return groupName
    }

    /// "Joe Payne · Today", or the day alone when there is no name.
    static func subtitle(name: String?, day: String) -> String {
        guard let name, !name.isEmpty else { return day }
        return "\(name) · \(day)"
    }

    /// The day an activity happened: "Today", "Yesterday", then a weekday or date.
    static func dayText(for date: Date) -> String {
        date.formattedRelatively()
    }

    /// The amount as today's row shows it: signed for money in or out.
    static func amountText(_ amount: FiatAmount, signPrefix: String?) -> String {
        amount.formatted(signPrefix: signPrefix)
    }
}

/// How a withdrawal reads in an activity row: titled by whether it went through, over where the
/// money went, or that it is still on its way, and when.
enum WithdrawalRowContent {

    /// How long after it was sent a withdrawal reads "Just now".
    private static let justNowDuration: TimeInterval = 60

    /// "Withdrawal", or "Withdrawal failed" once its swap has.
    static func title(for activity: Activity) -> String {
        switch TransactionStatus(activity: activity) {
        case .failed:
            "Withdrawal failed"
        case .pending, .completed, .unknown:
            "Withdrawal"
        }
    }

    /// "Processing · Today" until it settles, then "USDC on Solana · Today", or "USDC on Solana · Just now"
    /// in the first minute. `time` alone when it failed or left as another currency.
    static func subtitle(for activity: Activity, time: String, now: Date) -> String {
        switch TransactionStatus(activity: activity) {
        case .pending:
            "Processing · \(time)"
        case .completed, .unknown:
            if leavesAsUSDC(activity) {
                "USDC on Solana · \(now < justNowEnd(for: activity.date) ? "Just now" : time)"
            } else {
                time
            }
        case .failed:
            time
        }
    }

    /// When a withdrawal sent at `date` stops reading "Just now".
    static func justNowEnd(for date: Date) -> Date {
        date.addingTimeInterval(justNowDuration)
    }

    /// Whether the money arrives as USDC: by the swap when the feed carries it, else because Dollars
    /// always leave as USDC. Currency Info can send any other currency out as itself.
    static func leavesAsUSDC(_ activity: Activity) -> Bool {
        if let swap = activity.swapMetadata {
            return swap.toMint == .usdc
        }
        return activity.exchangedFiat.mint == .usdf || activity.exchangedFiat.mint == .usdc
    }
}

extension WithdrawSubmissionCoordinator.Processing {

    /// One id for the row, since only one withdrawal runs at a time.
    private static let rowID = PublicKey.generate()!

    /// How far the server's clock may run behind the phone's.
    private static let clockSlack: TimeInterval = 5 * 60

    /// Whether the feed already has this withdrawal's row. The feed names it by its own id, so it is
    /// matched by what it is and when it was sent. A settled row counts only from the swipe on, so
    /// an earlier withdrawal never stands in for this one.
    func isListed(in activities: [Activity]) -> Bool {
        activities.contains { activity in
            guard activity.kind == .withdrew, WithdrawalRowContent.leavesAsUSDC(activity) else { return false }
            let earliest = TransactionStatus(activity: activity) == .pending ? startedAt.addingTimeInterval(-Self.clockSlack) : startedAt
            return activity.date >= earliest
        }
    }

    /// The row Money draws until the feed has one.
    func activity(at rate: Rate) -> Activity {
        Activity(
            id: Self.rowID,
            state: .pending,
            kind: .withdrew,
            title: "Withdrawal",
            exchangedFiat: .compute(onChainAmount: TokenAmount(quarks: amountQuarks, mint: .usdf), rate: rate, supplyQuarks: nil),
            date: startedAt,
            metadata: nil
        )
    }
}
