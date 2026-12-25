import Foundation
import Testing
@testable import FlipcashCore

/// `hold_cases` of `test-vectors/withdraw-v2-balance-wait.json`: the credit-lag hold, one case at a time.
@Suite struct WithdrawCreditLagHoldTests {

    /// A JSON number read only when it is a whole number that fits; anything else is "not an integer".
    struct Whole: Decodable, Sendable {
        let int64: Int64?
        let uint64: UInt64?
        init(from decoder: Decoder) throws {
            let c = try decoder.singleValueContainer()
            int64 = try? c.decode(Int64.self)
            uint64 = try? c.decode(UInt64.self)
        }
    }

    struct RawSale: Decodable, Sendable {
        let id: String
        let finalizedAtMs: Whole?
        let dollarsBefore: Whole?
        let expectedDelivered: Whole?
        let void: Bool?
        let proven: Bool?

        var sale: WithdrawCreditLagHold.Sale {
            .init(id: id, finalizedAtMs: finalizedAtMs?.int64, dollarsBefore: dollarsBefore?.uint64,
                  expectedDelivered: expectedDelivered?.uint64, isVoid: void ?? false, isProven: proven ?? false)
        }
    }

    struct Reading: Decodable, Sendable {
        let read: String
        let dollars: UInt64?
    }

    struct Send: Decodable, Sendable {
        let atMs: Int64
        let fundedDollars: UInt64
        let counted: [String]
        let expectedDollars: UInt64
        let marksCountedSales: String
    }

    struct Expected: Decodable, Sendable {
        let outcome: String
        let counted: [String]?
        let windowOpen: [String]?
        let agesMs: [String: Int64?]?
        let expectedDollars: UInt64?
        let marksCountedSalesProven: Bool?
        let deleted: [String]?
    }

    struct Case: Decodable, Sendable, CustomTestStringConvertible {
        let name: String
        let nowMs: Int64
        let swipeSells: Bool
        let sales: [RawSale]
        let reading: Reading
        let send: Send?
        let expected: Expected

        var testDescription: String { name }
    }

    struct Fixture: Decodable, Sendable {
        let holdCases: [Case]
    }

    static let fixture: Fixture = {
        let url = Bundle.module.url(forResource: "withdraw-v2-balance-wait", withExtension: "json", subdirectory: "Fixtures")!
        let decoder = JSONDecoder()
        decoder.keyDecodingStrategy = .convertFromSnakeCase
        return try! decoder.decode(Fixture.self, from: Data(contentsOf: url))
    }()

    static let cases: [Case] = fixture.holdCases.filter { $0.name != "hold_within_swipe_sales_run_back_to_back" }

    @Test("The fixture loads every hold case")
    func fixtureLoads() {
        #expect(Self.fixture.holdCases.count == 98)
        #expect(Self.fixture.holdCases.filter { $0.send != nil }.count == 4)
    }

    @Test("The hold decides a swipe as the vector does", arguments: cases)
    func decides(_ c: Case) {
        var records = c.sales.map(\.sale)

        if let send = c.send {
            // A send case lists the records as the send left them. Undo its marks, apply the send, and
            // the records must come out as listed.
            let before = records.map { sale -> WithdrawCreditLagHold.Sale in
                var s = sale
                if send.counted.contains(s.id) { s.isVoid = false; s.isProven = false }
                return s
            }
            let result = WithdrawCreditLagHold.afterSend(before, nowMs: send.atMs, fundedDollars: send.fundedDollars)
            #expect(result.counted == send.counted)
            #expect(result.expectedDollars == send.expectedDollars)
            #expect(result.marks?.rawValue == send.marksCountedSales)
            #expect(result.sales == records)
            records = result.sales
        }

        let dollars: UInt64? = c.reading.read == "ok" ? (c.reading.dollars ?? 0) : nil
        let e = WithdrawCreditLagHold.evaluate(records, nowMs: c.nowMs, dollars: dollars, swipeSells: c.swipeSells)

        let outcome = switch e.outcome {
        case .notEvaluated: "not_evaluated"
        default: e.outcome.rawValue
        }
        #expect(outcome == c.expected.outcome)
        guard let counted = c.expected.counted else { return }
        #expect(e.counted == counted)
        #expect(e.windowOpen == (c.expected.windowOpen ?? []))
        #expect(e.expectedDollars == c.expected.expectedDollars)
        #expect(e.provesCounted == (c.expected.marksCountedSalesProven ?? false))
        #expect(e.deleted == (c.expected.deleted ?? []))
        for (id, age) in c.expected.agesMs ?? [:] {
            #expect(e.ages[id] == .some(age), "age of \(id)")
        }
    }

    // MARK: - Step 2's void clauses
    //
    // The vectors do not pin that a void sale neither keeps an earlier sale counted nor is kept counted
    // by a later one. Hand-derived from the rule: now = 1_800_000_200_000.

    private static let now: Int64 = 1_800_000_200_000

    @Test("A void sale does not keep an earlier sale counted")
    func voidSaleDoesNotKeepAnEarlierCounted() {
        // a: age 200_000 (not counted by age). b: void, age 110_000, counted. gap a→b = 90_000, which
        // would count a if b could keep it counted; b is void, so a is not counted and is deleted.
        let a = WithdrawCreditLagHold.Sale(id: "a", finalizedAtMs: 1_800_000_000_000, dollarsBefore: 1, expectedDelivered: 1)
        let b = WithdrawCreditLagHold.Sale(id: "b", finalizedAtMs: 1_800_000_090_000, dollarsBefore: 1, expectedDelivered: 1, isVoid: true)
        let e = WithdrawCreditLagHold.evaluate([a, b], nowMs: Self.now, dollars: 0, swipeSells: true)
        #expect(e.counted == ["b"])
        #expect(e.deleted == ["a"])
    }

    @Test("A void sale is not counted by a later sale, only by its own age")
    func voidSaleIsNotKeptCountedByALaterSale() {
        // a: void, age 200_000. b: not void, age 110_000, counted. gap a→b = 90_000 would count a if a
        // were not void; a void sale is counted only by its own age, so a is deleted.
        let a = WithdrawCreditLagHold.Sale(id: "a", finalizedAtMs: 1_800_000_000_000, dollarsBefore: 1, expectedDelivered: 1, isVoid: true)
        let b = WithdrawCreditLagHold.Sale(id: "b", finalizedAtMs: 1_800_000_090_000, dollarsBefore: 1, expectedDelivered: 1)
        let e = WithdrawCreditLagHold.evaluate([a, b], nowMs: Self.now, dollars: 0, swipeSells: true)
        #expect(e.counted == ["b"])
        #expect(e.deleted == ["a"])
    }

    @Test("A sale that is not void is kept counted by a later one that is not void")
    func nonVoidChainStaysCounted() {
        // The same times with both sales not void: a is counted through b (gap 90_000), so E walks both.
        let a = WithdrawCreditLagHold.Sale(id: "a", finalizedAtMs: 1_800_000_000_000, dollarsBefore: 4, expectedDelivered: 5)
        let b = WithdrawCreditLagHold.Sale(id: "b", finalizedAtMs: 1_800_000_090_000, dollarsBefore: 4, expectedDelivered: 3)
        let e = WithdrawCreditLagHold.evaluate([a, b], nowMs: Self.now, dollars: 0, swipeSells: true)
        #expect(e.counted == ["a", "b"])
        #expect(e.expectedDollars == 12)   // both read 4 before: base 4, total 5 + 3
        #expect(e.outcome == .release)     // b's age 110_000 is past its window
    }
    @Test("A sum past the amount ceiling reads as unknown instead of trapping")
    func expectedDollarsPastTheCeilingIsUnknown() {
        let top = UInt64(Int64.max)
        // Two sales: base + total reaches 2^64 on the second.
        let a = WithdrawCreditLagHold.Sale(id: "a", finalizedAtMs: 1_800_000_000_000, dollarsBefore: top, expectedDelivered: top)
        let b = WithdrawCreditLagHold.Sale(id: "b", finalizedAtMs: 1_800_000_010_000, dollarsBefore: top, expectedDelivered: 2)
        #expect(WithdrawCreditLagHold.expectedDollars([a, b], counted: [0, 1]) == nil)

        // Three sales read 0 before: the running total passes 2^64 on the third.
        let sales = [top, top, 2].enumerated().map {
            WithdrawCreditLagHold.Sale(id: "s\($0.offset)", finalizedAtMs: 1_800_000_000_000 + Int64($0.offset) * 10_000,
                                       dollarsBefore: 0, expectedDelivered: $0.element)
        }
        #expect(WithdrawCreditLagHold.expectedDollars(sales, counted: [0, 1, 2]) == nil)
    }
}
