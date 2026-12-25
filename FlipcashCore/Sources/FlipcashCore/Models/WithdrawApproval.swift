//
//  WithdrawApproval.swift
//  FlipcashCore
//

import Foundation

/// What a Withdraw v2 review approved, and B7's decision on a swipe against what the wallet and the
/// flat fee read now. Whether a swipe goes ahead is always measured against the review, never against
/// an earlier swipe: the base of the 1% is worked once from the review's figures and never moves.
///
/// Everything is whole USDF quarks, micros or minor units. The only fractions are the display rate
/// (a `Decimal`, as everywhere else in the withdrawal) and the 1%, which is `net × 100 ≥ 99 × base`.
public struct WithdrawApproval: Equatable, Sendable {

    /// One leg of the approved plan.
    public struct Leg: Equatable, Sendable {
        public let source: String
        /// Whether the leg sells a currency. The Dollars leg doesn't.
        public let conversion: Bool
        /// The approved token quantity. Ignored for the Dollars leg.
        public let tokenQuarks: UInt64
        /// What the leg delivered, in USDF quarks. For the Dollars leg that is the Dollars it takes.
        public let deliveredQuarks: UInt64
        /// The pool's sell fee in the review, in basis points.
        public let sellFeeBps: Int64

        public init(source: String, conversion: Bool, tokenQuarks: UInt64, deliveredQuarks: UInt64, sellFeeBps: Int64) {
            self.source = source
            self.conversion = conversion
            self.tokenQuarks = tokenQuarks
            self.deliveredQuarks = deliveredQuarks
            self.sellFeeBps = sellFeeBps
        }
    }

    /// The amount entered, in micros of the display currency, and in USDF quarks.
    public let amountMicros: Int64
    public let amountQuarks: UInt64
    /// What the review signed to send, the flat fee it took off, and the net it showed.
    public let sendQuarks: UInt64
    public let withdrawalFeeQuarks: UInt64
    public let signedNetQuarks: UInt64
    /// The estimate Review showed, in whole US cents.
    public let signedNetCents: Int64
    /// The display rate and the currency's minor digits.
    public let fx: Decimal
    public let minorDigits: Int
    /// In the order they are sold.
    public let legs: [Leg]

    public init(
        amountMicros: Int64, amountQuarks: UInt64, sendQuarks: UInt64, withdrawalFeeQuarks: UInt64,
        signedNetQuarks: UInt64, signedNetCents: Int64, fx: Decimal, minorDigits: Int, legs: [Leg]
    ) {
        self.amountMicros = amountMicros
        self.amountQuarks = amountQuarks
        self.sendQuarks = sendQuarks
        self.withdrawalFeeQuarks = withdrawalFeeQuarks
        self.signedNetQuarks = signedNetQuarks
        self.signedNetCents = signedNetCents
        self.fx = fx
        self.minorDigits = minorDigits
        self.legs = legs
    }
}

/// B7's verdict on one swipe.
public struct WithdrawApprovalDecision: Equatable, Sendable {

    public enum Verdict: String, Equatable, Sendable {
        case sendApproved = "send_approved"
        /// A sale has finished and the swipe cannot go ahead: Partially converted (4.3d).
        case partiallyConverted = "partially_converted"
        /// No sale has finished, so fresh terms may be asked for.
        case freshApproval = "fresh_approval"
        case waitForDollars = "wait_for_dollars"
    }

    public enum Route: String, Equatable, Sendable {
        case partiallyConverted = "4.3d"
        case requote
    }

    /// Why a swipe stops, in the order they are reported.
    public enum Cause: String, Equatable, Sendable, CaseIterable {
        case holdingShort = "holding_short"
        case feeRateHigher = "fee_rate_higher"
        case saleBelowMinimum = "sale_below_minimum"
        case withdrawalFeeChanged = "withdrawal_fee_changed"
        case sendBelowMinimum = "send_below_minimum"
        case estimateTooLow = "estimate_too_low"
    }

    /// One approved sale, as the swipe finds it.
    public struct Row: Equatable, Sendable {
        public enum State: String, Equatable, Sendable { case toSell = "to_sell", completed }

        public let source: String
        public let state: State
        public let sellFeeBps: Int64?
        public let holdingShort: Bool
        public let feeRateHigher: Bool
        public let saleBelowMinimum: Bool
        /// The approved quantity at the supply and fee now.
        public let nowPrice: WithdrawSalePrice?
        /// What the sale brings in: the net it was priced at, once finished, or the net now.
        public let expectedDeliveredQuarks: UInt64?
        /// The quantity to sell and the amount to sign, when the swipe goes ahead.
        public let sellTokenQuarks: UInt64?
        public let signedSaleQuarks: UInt64?
    }

    public let verdict: Verdict
    public let route: Route?
    public let rows: [Row]
    public let causes: [Cause]
    /// The base of the 1%, and the least net that goes ahead on it.
    public let baseQuarks: UInt64
    public let leastNetQuarks: UInt64
    public let dollarsHeldQuarks: UInt64?
    public let waitTargetQuarks: UInt64?
    public let waitSlackQuarks: UInt64?
    public let nowSendQuarks: UInt64?
    public let nowNetQuarks: UInt64?
    public let nowCents: Int64?
    /// The send and net to sign, and what stays in Dollars, when the swipe goes ahead.
    public let sendQuarks: UInt64?
    public let netQuarks: UInt64?
    public let leftInDollarsQuarks: UInt64?
}

public extension WithdrawApproval {

    /// The Dollars balance once every approved sale has finished: before the first sale (nil when it
    /// was not read, as after a relaunch), now, and whether the balance wait has ended.
    struct DollarsRead: Equatable, Sendable {
        public let beforeQuarks: UInt64?
        public let nowQuarks: UInt64
        public let waitEnded: Bool

        public init(beforeQuarks: UInt64?, nowQuarks: UInt64, waitEnded: Bool) {
            self.beforeQuarks = beforeQuarks
            self.nowQuarks = nowQuarks
            self.waitEnded = waitEnded
        }
    }

    /// Whether the swipe goes ahead.
    ///
    /// Each approved sale sells its approved token quantity, never another. The send is the Dollars the
    /// wallet holds once every sale has finished, up to the approved send, and a price that rose is
    /// never asked about. The minimum is read before the net, and the 1% is measured only on a net.
    ///
    /// - Parameters:
    ///   - completed: the sales of this swipe that have finished, with the net each was priced at.
    ///   - dollars: the Dollars balance, read once every approved sale has finished and only then.
    ///   - flatFeeQuarks: the flat withdrawal fee as it reads now.
    ///   - sources: the wallet as it reads now, each with its pool's sell fee (the house rate when the
    ///     pool names none).
    func decide(
        completed: [(source: String, expectedDeliveredQuarks: UInt64)],
        dollars: DollarsRead?,
        flatFeeQuarks flat: UInt64,
        sources: [WithdrawSource]
    ) -> WithdrawApprovalDecision {
        typealias Decision = WithdrawApprovalDecision
        let done = Dictionary(completed.map { ($0.source, $0.expectedDeliveredQuarks) }, uniquingKeysWith: { first, _ in first })
        let wallet = Dictionary(sources.map { ($0.id, $0) }, uniquingKeysWith: { first, _ in first })
        let conversions = legs.filter(\.conversion)
        var rows = conversions.map { priced($0, finishedAt: done[$0.source], in: wallet[$0.source]) }

        let dollarsRow = legs.filter { !$0.conversion }.reduce(0) { Self.add($0, $1.deliveredQuarks) }
        let allSold = !conversions.isEmpty && conversions.allSatisfy { done[$0.source] != nil }
        let feeChanged = flat != withdrawalFeeQuarks
        let (base, least) = tolerance
        var level: Level?
        var funds: UInt64?
        var heldRead: Held?
        var waits = false
        if allSold {
            // The balance is read after every sale, and a changed flat fee stops the swipe before it is.
            if !feeChanged {
                guard let dollars else { return waiting(rows, base, least) }
                let read = held(dollars, dollarsRow: dollarsRow, expected: Array(done.values), flat: flat)
                heldRead = read
                waits = !read.reached && !dollars.waitEnded
                if !waits {
                    level = levelAt(funds: read.held, flat: flat)
                    funds = dollars.nowQuarks
                }
            }
        } else if !rows.contains(where: \.holdingShort) {
            // A sale is still to run, or the plan has none: Dollars and what the sales are priced to deliver.
            let total = rows.reduce(dollarsRow) { Self.add($0, $1.expectedDeliveredQuarks ?? 0) }
            level = levelAt(funds: total, flat: flat)
            funds = total
        }

        var causes = [Decision.Cause.holdingShort, .feeRateHigher, .saleBelowMinimum].filter { cause in
            rows.contains { $0.has(cause) }
        }
        if feeChanged { causes.append(.withdrawalFeeChanged) }
        if level?.below == true { causes.append(.sendBelowMinimum) }
        if level?.low == true { causes.append(.estimateTooLow) }

        let verdict: Decision.Verdict = waits ? .waitForDollars : causes.isEmpty ? .sendApproved
            : done.isEmpty ? .freshApproval : .partiallyConverted
        let go = verdict == .sendApproved
        let left = funds.flatMap { funds in level.map { funds - $0.send } }
        if go {
            rows = zip(rows, conversions).map { $1.signing($0) }
        }
        let requote: Set<Decision.Cause> = [.estimateTooLow, .withdrawalFeeChanged, .feeRateHigher]
        let route: Decision.Route? = verdict == .partiallyConverted ? .partiallyConverted
            : verdict == .freshApproval && Set(causes).isSubset(of: requote) ? .requote : nil
        return Decision(
            verdict: verdict, route: route, rows: rows, causes: causes, baseQuarks: base, leastNetQuarks: least,
            dollarsHeldQuarks: heldRead?.held, waitTargetQuarks: heldRead?.target, waitSlackQuarks: heldRead?.slack,
            nowSendQuarks: level?.send, nowNetQuarks: level?.net, nowCents: level?.cents,
            sendQuarks: go ? level?.send : nil, netQuarks: go ? level?.net : nil,
            leftInDollarsQuarks: go ? left : nil
        )
    }
}

// MARK: - Figures -

private extension WithdrawApproval {

    /// The send and net B7 reads at `funds` of Dollars, as the review's figures measure them.
    struct Level {
        let send: UInt64
        let net: UInt64?
        let cents: Int64?
        let below: Bool
        let low: Bool
    }

    /// The Dollars balance at one read, against the wait's target.
    struct Held {
        let held: UInt64
        let target: UInt64
        let slack: UInt64
        let reached: Bool
    }

    /// A sale that brought in this much or less leaves no slack for a credit that small to go missing in.
    static let smallSaleQuarks: UInt64 = 10_000
    static let waitSlackQuarks: UInt64 = 5_000
    /// One US cent in USDF quarks, the unit of the estimate Review shows.
    static let centQuarks: UInt64 = 10_000

    static func add(_ a: UInt64, _ b: UInt64) -> UInt64 {
        let (sum, overflow) = a.addingReportingOverflow(b)
        return overflow ? .max : sum
    }

    /// One minor unit of the display currency, in micros.
    var unitMicrosInt: Int64 { (0..<max(6 - minorDigits, 0)).reduce(1) { value, _ in value * 10 } }
    var unitMicros: Decimal { Decimal(unitMicrosInt) }

    /// The base of the 1% and the least net that goes ahead on it. The base is the lower of the estimate
    /// Review showed, as quarks, and the net it approved. A net exactly 1% under the base goes ahead.
    var tolerance: (base: UInt64, least: UInt64) {
        let (shown, overflow) = UInt64(max(signedNetCents, 0)).multipliedReportingOverflow(by: Self.centQuarks)
        let base = min(overflow ? .max : shown, signedNetQuarks)
        return (base, base - base / 100)
    }

    /// B7's checks on the plan as a whole at `funds` of Dollars. The minimum is read first: a send that
    /// does not clear the flat fee is under it whatever the display figures say, and has no net.
    func levelAt(funds: UInt64, flat: UInt64) -> Level {
        let send = min(sendQuarks, funds)
        let fees = Decimal(flat) + Decimal(amountQuarks) - Decimal(send)
        if send <= flat || Decimal(amountMicros) < fees * fx + unitMicros {
            return Level(send: send, net: nil, cents: nil, below: true, low: false)
        }
        let net = send - flat
        return Level(send: send, net: net, cents: Int64((net + Self.centQuarks / 2) / Self.centQuarks),
                     below: false, low: net < tolerance.least)
    }

    /// Once every sale has finished, what the Dollars balance gives the send, at one read of it. No
    /// figure says what a sale credited, so delivery is read from the balance. The target is the
    /// approved send or, if lower, the Dollars row and what the sales were priced at. A read inside the
    /// slack ends the wait only when the send at that read passes the minimum and the 1%. Dollars under
    /// half a minor unit are left out of a plan and stay behind.
    func held(_ read: DollarsRead, dollarsRow: UInt64, expected: [UInt64], flat: UInt64) -> Held {
        let target = min(sendQuarks, expected.reduce(dollarsRow) { Self.add($0, $1) })
        let slack = expected.contains { $0 <= Self.smallSaleQuarks } ? 0 : Self.waitSlackQuarks
        // Under half a unit, as the plan counts it: halving the unit in integers makes it 0 at six digits.
        let leftOut = dollarsRow == 0 && read.beforeQuarks.map { Decimal($0) * fx * 2 < unitMicros } == true
        let before = leftOut ? read.beforeQuarks ?? 0 : 0
        let held = read.nowQuarks > before ? read.nowQuarks - before : 0
        var reached = held >= target
        if !reached, Self.add(held, slack) >= target {
            let at = levelAt(funds: held, flat: flat)
            reached = !at.below && !at.low
        }
        return Held(held: held, target: target, slack: slack, reached: reached)
    }

    /// An approved sale as the wallet and the finished sales show it.
    func priced(
        _ leg: Leg, finishedAt expected: UInt64?, in source: WithdrawSource?
    ) -> WithdrawApprovalDecision.Row {
        var short = false
        var bps: Int64?
        var higher = false
        var price: WithdrawSalePrice?
        var below = false
        if expected == nil {
            short = source.map { $0.tokenQuarks < leg.tokenQuarks } ?? true
            if let source {
                bps = source.sellFeeBps
                higher = source.sellFeeBps > leg.sellFeeBps
                if !short {
                    // The approved quantity, never another, at the supply and the fee now.
                    price = source.price(selling: leg.tokenQuarks)
                    short = price == nil
                    below = price.map { Decimal($0.soldQuarks) * fx < unitMicros } ?? false
                }
            }
        }
        return WithdrawApprovalDecision.Row(
            source: leg.source, state: expected == nil ? .toSell : .completed, sellFeeBps: bps,
            holdingShort: short, feeRateHigher: higher, saleBelowMinimum: below, nowPrice: price,
            expectedDeliveredQuarks: expected ?? price?.deliveredQuarks, sellTokenQuarks: nil, signedSaleQuarks: nil
        )
    }

    /// The verdict while the balance has not been read: nothing is worked out.
    func waiting(_ rows: [WithdrawApprovalDecision.Row], _ base: UInt64, _ least: UInt64) -> WithdrawApprovalDecision {
        WithdrawApprovalDecision(
            verdict: .waitForDollars, route: nil, rows: rows, causes: [], baseQuarks: base, leastNetQuarks: least,
            dollarsHeldQuarks: nil, waitTargetQuarks: nil, waitSlackQuarks: nil, nowSendQuarks: nil,
            nowNetQuarks: nil, nowCents: nil, sendQuarks: nil, netQuarks: nil, leftInDollarsQuarks: nil
        )
    }
}

private extension WithdrawApproval.Leg {

    /// `row` once the swipe goes ahead: a sale still to run sells the approved quantity, at what it is worth now.
    func signing(_ row: WithdrawApprovalDecision.Row) -> WithdrawApprovalDecision.Row {
        guard row.state == .toSell else { return row }
        return WithdrawApprovalDecision.Row(
            source: row.source, state: row.state, sellFeeBps: row.sellFeeBps, holdingShort: row.holdingShort,
            feeRateHigher: row.feeRateHigher, saleBelowMinimum: row.saleBelowMinimum, nowPrice: row.nowPrice,
            expectedDeliveredQuarks: row.expectedDeliveredQuarks, sellTokenQuarks: tokenQuarks,
            signedSaleQuarks: row.nowPrice?.soldQuarks
        )
    }
}

private extension WithdrawApprovalDecision.Row {

    func has(_ cause: WithdrawApprovalDecision.Cause) -> Bool {
        switch cause {
        case .holdingShort: holdingShort
        case .feeRateHigher: feeRateHigher
        case .saleBelowMinimum: saleBelowMinimum
        default: false
        }
    }
}
