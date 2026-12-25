import Foundation

/// The credit-lag hold: whether a swipe that would sell must wait because an earlier finalized sale's
/// Dollars may not show in the balance yet. Amounts are USDF quarks and times are whole milliseconds
/// of the device's wall clock, as in `docs/specs/payments/withdraw-redesign-credit-lag-hold.md`.
/// Hotspot: a wrong answer here sells twice or strands a withdrawal.
public enum WithdrawCreditLagHold {

    public enum Outcome: String, Sendable {
        case hold, release, refused, notEvaluated
    }

    public struct Sale: Equatable, Sendable, Codable {
        public var id: String
        public var finalizedAtMs: Int64?
        public var dollarsBefore: UInt64?
        public var expectedDelivered: UInt64?
        public var isVoid: Bool
        public var isProven: Bool

        public init(id: String, finalizedAtMs: Int64?, dollarsBefore: UInt64?, expectedDelivered: UInt64?,
                    isVoid: Bool = false, isProven: Bool = false) {
            self.id = id
            self.finalizedAtMs = finalizedAtMs
            self.dollarsBefore = dollarsBefore
            self.expectedDelivered = expectedDelivered
            self.isVoid = isVoid
            self.isProven = isProven
        }
    }

    public struct Evaluation: Equatable, Sendable {
        public var outcome: Outcome
        public var counted: [String]
        public var windowOpen: [String]
        /// One entry per sale, proven ones included; `nil` when the age is unusable.
        public var ages: [String: Int64?]
        public var expectedDollars: UInt64?
        public var provesCounted: Bool
        public var deleted: [String]
        /// The records after this evaluation: proofs applied, deletions removed.
        public var sales: [Sale]
    }

    /// Steps 1 to 6 of the rule, on the balances read the swipe's plan was made from.
    /// - Parameters:
    ///   - dollars: the Dollars in that read, 0 when the read has no Dollars account; `nil` when the read failed.
    ///   - swipeSells: whether the plan sells. A swipe that sells nothing is never evaluated.
    public static func evaluate(_ sales: [Sale], nowMs: Int64, dollars: UInt64?, swipeSells: Bool) -> Evaluation {
        var evaluation = Evaluation(outcome: .release, counted: [], windowOpen: [], ages: [:], expectedDollars: nil,
                                    provesCounted: false, deleted: [], sales: sales)
        guard swipeSells else {
            evaluation.outcome = .notEvaluated
            return evaluation
        }
        guard let dollars else {
            evaluation.outcome = .refused
            return evaluation
        }

        for sale in sales { evaluation.ages[sale.id] = .some(age(of: sale, nowMs: nowMs)) }

        let counted = countedIndices(sales, nowMs: nowMs)
        let expected = expectedDollars(sales, counted: counted)
        evaluation.counted = counted.map { sales[$0].id }
        evaluation.expectedDollars = expected

        var records = sales
        if let expected, !counted.isEmpty, dollars >= expected {
            evaluation.provesCounted = true
            for index in counted { records[index].isProven = true }
        }

        let isCounted = Set(counted)
        // `windowOpen` is read before step 4's proof; the swipe is held only by a window that is still unproven.
        var open: [String] = []
        var holds = false
        var deleted = Set<Int>()
        for (index, sale) in records.enumerated() {
            let age = age(of: sale, nowMs: nowMs)
            if isCounted.contains(index) {
                if let age, age >= -windowMs, age < windowMs {
                    open.append(sale.id)
                    if !sale.isProven { holds = true }
                }
            } else if !sale.isProven, sale.isVoid || age == nil || age! >= countedForMs {
                deleted.insert(index)
            }
        }
        evaluation.windowOpen = open
        evaluation.outcome = holds ? .hold : .release
        evaluation.deleted = deleted.sorted().map { records[$0].id }
        evaluation.sales = records.enumerated().filter { !deleted.contains($0.offset) }.map(\.element)
        return evaluation
    }

    public enum Mark: String, Sendable {
        case proven, void
    }

    public struct SendResult: Equatable, Sendable {
        public var counted: [String]
        public var expectedDollars: UInt64?
        public var marks: Mark?
        public var sales: [Sale]
    }

    /// What a submitted send does to the records, whatever becomes of it. `fundedDollars` is the Dollars
    /// of the read that funded it. Counted sales are proven when that read met the figure and void
    /// otherwise; every other unproven sale is deleted.
    public static func afterSend(_ sales: [Sale], nowMs: Int64, fundedDollars: UInt64) -> SendResult {
        let counted = countedIndices(sales, nowMs: nowMs)
        let expected = expectedDollars(sales, counted: counted)
        let proven = expected.map { !counted.isEmpty && fundedDollars >= $0 } ?? false

        var records = sales
        for index in counted {
            records[index].isProven = proven
            records[index].isVoid = !proven
        }
        let kept = Set(counted)
        let after = records.enumerated().filter { kept.contains($0.offset) || $0.element.isProven }.map(\.element)
        return SendResult(counted: counted.map { sales[$0].id }, expectedDollars: expected,
                          marks: counted.isEmpty ? nil : (proven ? .proven : .void), sales: after)
    }

    // MARK: - The rule's steps

    static let windowMs: Int64 = 60_000
    static let countedForMs: Int64 = 120_000
    static let amountMax: UInt64 = UInt64(Int64.max)

    /// Step 1. `nil` when the time is missing or the subtraction overflows.
    static func age(of sale: Sale, nowMs: Int64) -> Int64? {
        guard let finalized = sale.finalizedAtMs else { return nil }
        let (age, overflow) = nowMs.subtractingReportingOverflow(finalized)
        return overflow ? nil : age
    }

    /// Step 2, in the order the sales were made. A sale is counted by its own age, and a sale that is
    /// not void also by a later counted sale that is not void and was finalized within 120 s of it.
    static func countedIndices(_ sales: [Sale], nowMs: Int64) -> [Int] {
        var counted: [Int] = []
        var laterTimes: [Int64] = []
        for index in sales.indices.reversed() {
            let sale = sales[index]
            guard !sale.isProven, let age = age(of: sale, nowMs: nowMs), let time = sale.finalizedAtMs else { continue }
            var isCounted = age >= -windowMs && age < countedForMs
            if !isCounted, !sale.isVoid {
                isCounted = laterTimes.contains { later in
                    let (gap, overflow) = later.subtractingReportingOverflow(time)
                    return !overflow && gap >= -windowMs && gap < countedForMs
                }
            }
            guard isCounted else { continue }
            counted.append(index)
            if !sale.isVoid { laterTimes.append(time) }
        }
        return counted.reversed()
    }

    /// Step 3. `nil` when unknown: a counted sale is void or lacks a valid figure, or the sum passes `amountMax`.
    static func expectedDollars(_ sales: [Sale], counted: [Int]) -> UInt64? {
        var base: UInt64 = 0
        var total: UInt64 = 0
        for (position, index) in counted.enumerated() {
            let sale = sales[index]
            guard !sale.isVoid, let before = sale.dollarsBefore, let delivered = sale.expectedDelivered,
                  before <= amountMax, delivered <= amountMax else { return nil }
            let (reached, reachedOverflow) = base.addingReportingOverflow(total)
            if position == 0 || (!reachedOverflow && before >= reached) {
                base = before
                total = delivered
            } else {
                base = max(base, before)
                let (sum, overflow) = total.addingReportingOverflow(delivered)
                guard !overflow else { return nil }
                total = sum
            }
        }
        let (expected, overflow) = base.addingReportingOverflow(total)
        guard !counted.isEmpty, !overflow, expected <= amountMax else { return nil }
        return expected
    }
}
