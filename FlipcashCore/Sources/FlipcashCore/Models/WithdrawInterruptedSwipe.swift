import Foundation

/// What a swipe does with the attempt an earlier swipe kept after its sales started and its send did
/// not go out (B10). The cases are `interrupted_cases` in `test-vectors/withdraw_v2.json`.
///
/// The decision reads the kept record and the plan from the balances now. Nothing here prices or
/// signs: the caller sells and sends only on ``Decision/sellAndSend``.
public enum WithdrawInterruptedSwipe {

    /// How a kept record states its amount.
    public enum Terms: Equatable, Sendable {
        /// The amount stored is what was entered; the send and the signed net are stored apart.
        case amountIncludesFees
        /// A record from an installed build: the amount stored is what the attempt sends.
        case amountIsTheSend
    }

    /// One kept sale.
    public struct Sale: Equatable, Sendable {
        public enum State: Equatable, Sendable { case finished, uncertain }

        public let source: String
        public let state: State
        /// The share of the approved conversion this sale was approved for, or nil on an untagged record.
        public let approvedQuarks: UInt64?
        /// What the sale was priced to sell for when signed, or nil while uncertain or on an untagged record.
        public let soldQuarks: UInt64?
        /// The net the sale was priced at when signed, or nil while uncertain.
        public let expectedDeliveredQuarks: UInt64?

        public init(source: String, state: State, approvedQuarks: UInt64?, soldQuarks: UInt64?, expectedDeliveredQuarks: UInt64?) {
            self.source = source
            self.state = state
            self.approvedQuarks = approvedQuarks
            self.soldQuarks = soldQuarks
            self.expectedDeliveredQuarks = expectedDeliveredQuarks
        }
    }

    /// The kept record as the swipe finds it.
    public struct Record: Equatable, Sendable {
        /// The record's terms tag, or nil on a record from an installed build.
        public let tag: String?
        public let attemptID: String?
        public let currency: String
        public let amountMicros: Int64
        public let amountQuarks: UInt64
        public let sendQuarks: UInt64?
        public let feeQuarks: UInt64
        public let signedNetQuarks: UInt64?
        public let approvedConversionQuarks: UInt64?
        /// The Dollars held when the approval's first swipe was planned, or nil on a record that doesn't carry it.
        public let dollarsBeforeQuarks: UInt64?
        public let sales: [Sale]
        public let destination: String?

        public init(
            tag: String?,
            attemptID: String?,
            currency: String,
            amountMicros: Int64,
            amountQuarks: UInt64,
            sendQuarks: UInt64?,
            feeQuarks: UInt64,
            signedNetQuarks: UInt64?,
            approvedConversionQuarks: UInt64?,
            dollarsBeforeQuarks: UInt64? = nil,
            sales: [Sale],
            destination: String? = nil
        ) {
            self.tag = tag
            self.attemptID = attemptID
            self.currency = currency
            self.amountMicros = amountMicros
            self.amountQuarks = amountQuarks
            self.sendQuarks = sendQuarks
            self.feeQuarks = feeQuarks
            self.signedNetQuarks = signedNetQuarks
            self.approvedConversionQuarks = approvedConversionQuarks
            self.dollarsBeforeQuarks = dollarsBeforeQuarks
            self.sales = sales
            self.destination = destination
        }
    }

    /// What a review noted about the kept record when it was made, before it read any balance.
    public struct Noted: Equatable, Sendable {
        public struct Sale: Equatable, Sendable {
            public let source: String
            public let state: WithdrawInterruptedSwipe.Sale.State

            public init(source: String, state: WithdrawInterruptedSwipe.Sale.State) {
                self.source = source
                self.state = state
            }
        }

        public let attemptID: String?
        public let sales: [Sale]

        public init(attemptID: String?, sales: [Sale]) {
            self.attemptID = attemptID
            self.sales = sales
        }
    }

    public enum Decision: Equatable, Sendable {
        case failClosed, waitForSale, sendFromDollars, partiallyConverted, sellAndSend
    }

    public enum Refusal: Equatable, Sendable {
        case unreadableRecord, saleUncertain, creditMayLag, overTheApproval
    }

    public struct Outcome: Equatable, Sendable {
        public let termsRead: Terms?
        public let isNewReview: Bool?
        public let sellsMore: Bool?
        public let newConversionQuarks: UInt64?
        public let leftOfApprovalQuarks: UInt64?
        public let feesAlreadyPaidQuarks: UInt64?
        public let decision: Decision?
        public let refusal: Refusal?
        public let approvalAfterQuarks: UInt64?

        init(
            termsRead: Terms? = nil,
            isNewReview: Bool? = nil,
            sellsMore: Bool? = nil,
            newConversionQuarks: UInt64? = nil,
            leftOfApprovalQuarks: UInt64? = nil,
            feesAlreadyPaidQuarks: UInt64? = nil,
            decision: Decision? = nil,
            refusal: Refusal? = nil,
            approvalAfterQuarks: UInt64? = nil
        ) {
            self.termsRead = termsRead
            self.isNewReview = isNewReview
            self.sellsMore = sellsMore
            self.newConversionQuarks = newConversionQuarks
            self.leftOfApprovalQuarks = leftOfApprovalQuarks
            self.feesAlreadyPaidQuarks = feesAlreadyPaidQuarks
            self.decision = decision
            self.refusal = refusal
            self.approvalAfterQuarks = approvalAfterQuarks
        }
    }

    /// Decides what the swipe does.
    ///
    /// - Parameters:
    ///   - record: The kept record.
    ///   - noted: What the review noted, or nil when it noted no record.
    ///   - plan: The swipe planned from the balances now.
    ///   - currency: The currency the swipe's amount is entered in.
    ///   - creditMayLag: The credit-lag hold's answer for this swipe.
    public static func decide(record: Record, noted: Noted?, plan: WithdrawPricedPlan, currency: String, creditMayLag: Bool) -> Outcome {
        guard let terms = terms(of: record), carriesItsFigures(record, terms: terms) else {
            // Nothing replaces a record that cannot be read, a new review included.
            return Outcome(decision: .failClosed, refusal: .unreadableRecord)
        }
        guard plan.status == .ok else {
            // The amount screen refuses the amount; the record still reads, and nothing is decided.
            return Outcome(termsRead: terms)
        }

        let isNew = isNewReview(record: record, noted: noted)
        let conversions = plan.legs.filter(\.conversion)
        let sellsMore = !conversions.isEmpty
        guard let newConversion = total(conversions.map(\.takenQuarks)) else {
            return Outcome(decision: .failClosed, refusal: .unreadableRecord)
        }

        var left: UInt64?
        var feesAlreadyPaid: UInt64?
        if terms == .amountIncludesFees {
            let fees = record.sales.map { sale -> UInt64 in
                guard sale.state == .finished, let sold = sale.soldQuarks, let delivered = sale.expectedDeliveredQuarks else { return 0 }
                return sold > delivered ? sold - delivered : 0
            }
            guard let used = total(record.sales.map { $0.approvedQuarks ?? 0 }), let paid = total(fees) else {
                // A record whose figures do not add up cannot be read.
                return Outcome(decision: .failClosed, refusal: .unreadableRecord)
            }
            let approved = record.approvedConversionQuarks ?? 0
            left = approved > used ? approved - used : 0
            feesAlreadyPaid = paid
        }

        func outcome(_ decision: Decision, _ refusal: Refusal? = nil, approvalAfter: UInt64? = nil) -> Outcome {
            Outcome(
                termsRead: terms,
                isNewReview: isNew,
                sellsMore: sellsMore,
                newConversionQuarks: newConversion,
                leftOfApprovalQuarks: left,
                feesAlreadyPaidQuarks: feesAlreadyPaid,
                decision: decision,
                refusal: refusal,
                approvalAfterQuarks: approvalAfter
            )
        }

        if record.sales.contains(where: { $0.state == .uncertain }) {
            return outcome(.waitForSale, .saleUncertain)
        }
        guard sellsMore else { return outcome(.sendFromDollars) }
        if creditMayLag { return outcome(.partiallyConverted, .creditMayLag) }
        if isNew { return outcome(.sellAndSend, approvalAfter: newConversion) }

        switch terms {
        case .amountIncludesFees:
            // One approval never takes more from other currencies than its review showed.
            guard let left, newConversion <= left else { return outcome(.partiallyConverted, .overTheApproval) }
            return outcome(.sellAndSend, approvalAfter: record.approvedConversionQuarks)
        case .amountIsTheSend:
            // The check an installed build makes, on the send its review approved.
            let sameCurrency = currency == record.currency && (plan.sendMicros.map { $0 <= record.amountMicros } ?? false)
            let allowed = plan.sendQuarks <= record.amountQuarks || sameCurrency
            return allowed ? outcome(.sellAndSend) : outcome(.partiallyConverted, .overTheApproval)
        }
    }

    /// The kept approval a swipe finishes, with the sales it holds.
    public struct Finishing: Equatable, Sendable {
        public let approval: WithdrawApproval
        public let completed: [(source: String, expectedDeliveredQuarks: UInt64)]

        public static func == (lhs: Finishing, rhs: Finishing) -> Bool {
            lhs.approval == rhs.approval
                && lhs.completed.map(\.source) == rhs.completed.map(\.source)
                && lhs.completed.map(\.expectedDeliveredQuarks) == rhs.completed.map(\.expectedDeliveredQuarks)
        }
    }

    /// The withdrawal a swipe is for, read at the rate now.
    public struct Withdrawal: Equatable, Sendable {
        public let currency: String
        public let amountMicros: Int64
        public let amountQuarks: UInt64
        public let fx: Decimal
        public let minorDigits: Int

        public init(currency: String, amountMicros: Int64, amountQuarks: UInt64, fx: Decimal, minorDigits: Int) {
            self.currency = currency
            self.amountMicros = amountMicros
            self.amountQuarks = amountQuarks
            self.fx = fx
            self.minorDigits = minorDigits
        }
    }

    /// The kept approval `withdrawal` finishes, or nil when the swipe is planned from the balances as before.
    ///
    /// A swipe finishes it when it is not on a new review, the record is tagged and has sales, every sale
    /// is finished, nothing is left of its approval, and the swipe is for the withdrawal that review
    /// approved: the same currency, amount entered and amount in USDF quarks. Nothing is planned or sold
    /// then, whatever the wallet holds, and the send is measured from the Dollars balance.
    ///
    /// - Returns: the approval the record's review showed, rebuilt from the record, and the sales it holds.
    public static func finishing(record: Record, noted: Noted?, withdrawal: Withdrawal) -> Finishing? {
        guard terms(of: record) == .amountIncludesFees, carriesItsFigures(record, terms: .amountIncludesFees),
              !isNewReview(record: record, noted: noted),
              let send = record.sendQuarks, let approved = record.approvedConversionQuarks,
              !record.sales.isEmpty,
              record.currency == withdrawal.currency,
              record.amountMicros == withdrawal.amountMicros,
              record.amountQuarks == withdrawal.amountQuarks,
              approved <= record.amountQuarks,
              let used = total(record.sales.map { $0.approvedQuarks ?? 0 }), used >= approved,
              Set(record.sales.map(\.source)).count == record.sales.count
        else { return nil }

        var completed: [(source: String, expectedDeliveredQuarks: UInt64)] = []
        for sale in record.sales {
            guard sale.state == .finished, let delivered = sale.expectedDeliveredQuarks else { return nil }
            completed.append((sale.source, delivered))
        }

        let net = record.signedNetQuarks ?? send - record.feeQuarks
        var legs: [WithdrawApproval.Leg] = []
        let dollarsRow = record.amountQuarks - approved
        if dollarsRow > 0 {
            legs.append(.init(source: "dollars", conversion: false, tokenQuarks: 0, deliveredQuarks: dollarsRow, sellFeeBps: 0))
        }
        legs += completed.map {
            .init(source: $0.source, conversion: true, tokenQuarks: 0, deliveredQuarks: $0.expectedDeliveredQuarks, sellFeeBps: 0)
        }
        let approval = WithdrawApproval(
            amountMicros: record.amountMicros,
            amountQuarks: record.amountQuarks,
            sendQuarks: send,
            withdrawalFeeQuarks: record.feeQuarks,
            signedNetQuarks: net,
            // The estimate the record's review showed: the net rounded half-up to a cent.
            signedNetCents: Int64((net + 5_000) / 10_000),
            fx: withdrawal.fx,
            minorDigits: withdrawal.minorDigits,
            legs: legs
        )
        return Finishing(approval: approval, completed: completed)
    }

    /// The sum of `values`, or nil when it does not fit.
    static func total(_ values: [UInt64]) -> UInt64? {
        var sum: UInt64 = 0
        for value in values {
            let (next, overflow) = sum.addingReportingOverflow(value)
            if overflow { return nil }
            sum = next
        }
        return sum
    }

    /// The withdrawal a swipe is for, as the record is compared with it.
    public struct Swipe: Equatable, Sendable {
        public let currency: String
        public let amountMicros: Int64
        public let sendQuarks: UInt64
        public let feeQuarks: UInt64
        public let destination: String?

        public init(currency: String, amountMicros: Int64, sendQuarks: UInt64, feeQuarks: UInt64, destination: String?) {
            self.currency = currency
            self.amountMicros = amountMicros
            self.sendQuarks = sendQuarks
            self.feeQuarks = feeQuarks
            self.destination = destination
        }
    }

    /// What is sent by the record, or nil when it cannot be read.
    public static func keptSend(of record: Record) -> UInt64? {
        switch terms(of: record) {
        case .amountIncludesFees: record.sendQuarks
        case .amountIsTheSend: record.amountQuarks
        case nil: nil
        }
    }

    /// The signed net the record stands on, or nil when it cannot be read: the send less the flat fee.
    public static func keptSignedNet(of record: Record) -> UInt64? {
        keptSend(of: record).flatMap { $0 >= record.feeQuarks ? $0 - record.feeQuarks : nil }
    }

    /// Whether `swipe` is the withdrawal `record` kept, or nil when the record fails closed. The
    /// amount entered is compared with the amount entered and the send with the send; the amount
    /// in USDF quarks moves with the rate and is not compared.
    public static func isSameWithdrawal(record: Record, swipe: Swipe) -> Bool? {
        guard let send = keptSend(of: record) else { return nil }
        return record.currency == swipe.currency
            && record.amountMicros == swipe.amountMicros
            && send == swipe.sendQuarks
            && record.feeQuarks == swipe.feeQuarks
            && record.destination == swipe.destination
    }

    /// Whether a record carries the figures its terms need to be continued: a tagged record has the
    /// approved conversion, every sale's share and every finished sale's `sold`; an untagged record
    /// has none of the three.
    static func carriesItsFigures(_ record: Record, terms: Terms) -> Bool {
        switch terms {
        case .amountIsTheSend:
            record.approvedConversionQuarks == nil
                && record.sales.allSatisfy { $0.approvedQuarks == nil && $0.soldQuarks == nil }
        case .amountIncludesFees:
            record.approvedConversionQuarks != nil
                && record.sales.allSatisfy { $0.approvedQuarks != nil && ($0.state != .finished || $0.soldQuarks != nil) }
        }
    }

    /// How the record reads, or nil when it reads as neither terms (`attempts_scope`: the tag, the
    /// send, the flat fee and the stored net).
    public static func terms(of record: Record) -> Terms? {
        let fee = record.feeQuarks
        switch record.tag {
        case nil:
            // Installed builds stored the send as the amount, and none of what follows.
            guard record.sendQuarks == nil,
                  record.amountQuarks > fee,
                  record.signedNetQuarks.map({ $0 == record.amountQuarks - fee }) ?? true
            else { return nil }
            return .amountIsTheSend
        case "amount_includes_fees":
            guard let send = record.sendQuarks,
                  send <= record.amountQuarks,
                  send > fee,
                  record.signedNetQuarks.map({ $0 == send - fee }) ?? true
            else { return nil }
            return .amountIncludesFees
        default:
            return nil
        }
    }

    /// Whether the review this swipe is on is the one that wrote the record in its present state.
    static func isNewReview(record: Record, noted: Noted?) -> Bool {
        guard let noted,
              noted.attemptID == record.attemptID,
              !record.sales.contains(where: { $0.state == .uncertain }),
              noted.sales.count == record.sales.count
        else { return false }
        return zip(noted.sales, record.sales).allSatisfy { $0.source == $1.source && $0.state == $1.state }
    }
}
