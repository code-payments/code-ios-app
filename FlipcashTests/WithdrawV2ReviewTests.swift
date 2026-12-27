//
//  WithdrawV2ReviewTests.swift
//  FlipcashTests
//

import Foundation
import SwiftUI
import Testing
import FlipcashCore
@testable import FlipcashCore
@testable import Flipcash

// MARK: - Fixtures -

private enum ReviewFunds {

    static let jeffy = PublicKey.usdc.base58
    static let speck = PublicKey.mock.base58

    /// `dollars` and `others` in USD micros at the 1% default sell fee, with the shared cases'
    /// $0.25 fee unless given.
    static func usd(
        dollars: Int64,
        others: [(String, Int64)] = [],
        feeMicros: Int64 = 250_000,
        names: [String: String] = [jeffy: "Jeffy", speck: "Speck"],
        imageURLs: [String: URL] = [:]
    ) -> WithdrawEntryFunds {
        WithdrawEntryFunds(
            currency: .usd,
            rate: .oneToOne,
            dollarsQuarks: UInt64(dollars),
            sources: others.map { .worth($0.0, $0.1) },
            feeMicros: feeMicros,
            fee: TokenAmount(quarks: UInt64(feeMicros), mint: .usdf),
            names: names,
            imageURLs: imageURLs
        )
    }

    /// `dollars` and `jeffy` in CAD micros, held as what they are worth in USD at `fx` CAD per USD.
    static func cad(fx: Decimal, dollars: Int64, jeffy: Int64, feeMicros: Int64, feeQuarks: UInt64 = 250_000) -> WithdrawEntryFunds {
        let rate = Rate(fx: fx, currency: .cad)
        return WithdrawEntryFunds(
            currency: .cad,
            rate: rate,
            dollarsQuarks: usdQuarks(dollars, at: rate),
            sources: [.worth(Self.jeffy, Int64(usdQuarks(jeffy, at: rate)))],
            feeMicros: feeMicros,
            fee: TokenAmount(quarks: feeQuarks, mint: .usdf),
            names: [Self.jeffy: "Jeffy"]
        )
    }

    private static func usdQuarks(_ micros: Int64, at rate: Rate) -> UInt64 {
        ExchangedFiat(
            nativeAmount: FiatAmount(value: Decimal(micros) / 1_000_000, currency: rate.currency),
            rate: rate
        ).onChainAmount.quarks
    }

    /// exec-mixed-dollars-then-partial: $4.00 of Dollars, then $6.060606 of a $20.00 balance.
    static let mixed = usd(dollars: 4_000_000, others: [(jeffy, 20_000_000)])

    /// $20.00 of Dollars alone.
    static let dollarsOnly = usd(dollars: 20_000_000)

    /// No Dollars and $20.00 of Jeffy, so every amount converts and the estimate is
    /// amount less `feeMicros`.
    static func jeffyOnly(feeMicros: Int64) -> WithdrawEntryFunds {
        usd(dollars: 0, others: [(jeffy, 20_000_000)], feeMicros: feeMicros)
    }
}

/// Records what reaches the submit callback.
@MainActor
private final class Submissions {
    private(set) var plans: [WithdrawPricedPlan] = []
    private(set) var reviews: [UUID] = []

    func record(_ terms: WithdrawReviewedTerms, _: PublicKey) {
        plans.append(terms.plan)
        reviews.append(terms.reviewID)
    }
}

/// A quote load that waits until the test releases it.
@MainActor
private final class GatedLoad {
    private var continuation: CheckedContinuation<WithdrawEntryFunds, any Error>?
    private(set) var calls = 0

    var isWaiting: Bool { continuation != nil }

    func load() async throws -> WithdrawEntryFunds {
        calls += 1
        return try await withCheckedThrowingContinuation { continuation = $0 }
    }

    func release(_ funds: WithdrawEntryFunds) {
        continuation?.resume(returning: funds)
        continuation = nil
    }
}

private struct LoadFailed: Error {}

@MainActor
private func reviewModel(
    amount: Int64,
    funds: WithdrawEntryFunds,
    clock: any Clock<Duration> = ContinuousClock(),
    submissions: Submissions = Submissions(),
    onRefused: @escaping @MainActor (WithdrawFailureRoute) -> Void = { _ in }
) -> WithdrawReviewModel {
    WithdrawReviewModel(
        amountMicros: amount,
        address: .mock,
        funds: funds,
        clock: clock,
        onRefused: onRefused,
        onSubmit: { terms, address in submissions.record(terms, address) }
    )
}

/// Withdraw v2 review, Breakdown and quote refresh (§7 R, C and D1), with the production plan
/// against the shared executable cases.
@MainActor
@Suite("Withdraw v2 review")
struct WithdrawV2ReviewTests {}

// MARK: - R · Review cards -

extension WithdrawV2ReviewTests {

@MainActor
@Suite("R · Review cards")
struct Cards {

    @Test("R1: the address shows in full")
    func fullAddress() {
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.mixed)
        #expect(model.addressText == PublicKey.mock.base58)
        #expect(model.addressText.count >= 32)
    }

    @Test("R2: Dollars only reads \"You receive\", the amount less the fee, in USDC")
    func dollarsOnlyCard() {
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.dollarsOnly)
        #expect(model.card == .dollarsOnly)
        #expect(model.amountText == "$10.00")
        #expect(model.feeText == "$0.25")
        #expect(model.receiveLabel == "You receive")
        #expect(model.receiveText == "$9.75 USDC")
        #expect(!model.isRefreshable)
        #expect(!model.requiresAccept)
        #expect(model.canSwipe)
    }

    @Test("R3, R5: a mixed card takes conversion fees out of the amount and the estimate")
    func mixedCard() {
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.mixed)
        #expect(model.card == .mixed)
        #expect(model.amountText == "$10.00")
        #expect(model.conversionFeesText == "$0.06")
        #expect(model.feeText == "$0.25")
        #expect(model.receiveLabel == "Estimated to receive")
        // $10.00 less the $0.06 conversion fee less the $0.25 fee.
        #expect(model.displayedEstimateMicros == 9_690_000)
        #expect(model.receiveText == "$9.69 USDC")
        #expect(model.isRefreshable)
        #expect(!model.requiresAccept)
        #expect(model.canSwipe)
    }

    @Test("R3: Conversion fees reads as one button with its value, and still opens its tray")
    func conversionFeesButton() async throws {
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.mixed)
        let host = HostedWindow(NavigationStack {
            WithdrawV2ReviewScreen(
                model: model,
                submission: WithdrawSubmissionModel(coordinator: nil),
                refresh: nil,
                onBreakdown: {}
            )
        })
        defer { host.close() }
        let fees = { host.elements.first { $0.accessibilityLabel?.hasPrefix("Conversion fees") == true } }
        try await waitUntil { fees() != nil }

        let button = try #require(fees())
        #expect(button.accessibilityTraits.contains(.button))
        #expect(button.accessibilityValue == "$0.06")
        // Read once: not again as a text of its own beside the button.
        #expect(host.element("$0.06") == nil)
        #expect(button.accessibilityActivate())
        try await waitUntil { host.element("Conversion Fees") != nil }
    }

    @Test("R2: a non-USD amount reads in USDC at the current rate")
    func nonUSDEstimate() {
        let funds = ReviewFunds.cad(fx: 2, dollars: 0, jeffy: 40_000_000, feeMicros: 500_000)
        let model = reviewModel(amount: 10_500_000, funds: funds)
        #expect(model.card == .mixed)
        // CA$10.50 is 5,250,000 USDF quarks; less the 1% conversion fee and the $0.25 fee.
        #expect(model.displayedEstimateMicros == 4_947_500)
        #expect(model.receiveText == "$4.95 USDC")
    }

    @Test("A Dollars-only review never refreshes its quote")
    func dollarsOnlyNeverRefreshes() async {
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.dollarsOnly)
        var loads = 0
        await model.refresh {
            loads += 1
            return ReviewFunds.dollarsOnly
        }
        #expect(loads == 0)
        #expect(model.phase == .ready)
        #expect(model.pill == nil)
    }

    @Test("A finished swipe hands the plan to submit once, and only a new quote makes it another review")
    func swipeSubmits() async throws {
        let submissions = Submissions()
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.mixed, submissions: submissions)
        try await model.commitSwipe(arm: model.swipeArm)
        #expect(submissions.plans.count == 1)
        #expect(submissions.plans.first?.receiveMicros == 9_690_000)
        try await model.commitSwipe(arm: model.swipeArm)
        await model.requote { ReviewFunds.mixed }
        try await model.commitSwipe(arm: model.swipeArm)
        #expect(submissions.reviews.count == 3 && submissions.reviews[0] == submissions.reviews[1])
        #expect(submissions.reviews.last != submissions.reviews.first)
    }
}
}

// MARK: - C · Breakdown -

extension WithdrawV2ReviewTests {

@MainActor
@Suite("C · Breakdown")
struct Breakdown {

    @Test("C2, C3: Dollars first, then the partial last row as \"$6.00 of $20.00\"")
    func rows() {
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.mixed)
        #expect(model.breakdownRows == [
            .init(id: WithdrawEntryFunds.dollarsID, name: "Dollars", amount: "$4.00"),
            .init(id: ReviewFunds.jeffy, name: "Jeffy", amount: "$6.00", partialDetail: "$6.00 of $20.00"),
        ])
    }

    // MARK: 3.7 layout (node 16596:2399)

    private func identifier(of element: NSObject) -> String? {
        guard element.responds(to: NSSelectorFromString("accessibilityIdentifier")) else { return nil }
        return element.value(forKey: "accessibilityIdentifier") as? String
    }

    private func screen(_ model: WithdrawReviewModel, size: DynamicTypeSize? = nil) -> HostedWindow {
        let view = NavigationStack { WithdrawV2BreakdownScreen(model: model) }
        return size.map { HostedWindow(view.environment(\.dynamicTypeSize, $0)) } ?? HostedWindow(view)
    }

    @Test("3.7: the amount entered shows as the total above the rows")
    func totalShown() async throws {
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.mixed)
        let host = screen(model)
        defer { host.close() }
        try await waitUntil { host.elements.contains { identifier(of: $0) == "withdraw-breakdown-total" } }

        let total = try #require(host.elements.first { identifier(of: $0) == "withdraw-breakdown-total" })
        #expect(total.accessibilityLabel == model.amountText)
        #expect(total.accessibilityLabel == "$10.00")
        let firstRow = try #require(host.elements.first { identifier(of: $0) == "withdraw-breakdown-row-0" })
        #expect(total.accessibilityFrame.maxY <= firstRow.accessibilityFrame.minY)
    }

    @Test("3.7: one row per currency, the partly used row reading \"$6.00 of $20.00\" with \"$6.00\" beside it")
    func rowsRendered() async throws {
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.mixed)
        let host = screen(model)
        defer { host.close() }
        try await waitUntil { host.elements.contains { identifier(of: $0) == "withdraw-breakdown-row-1" } }

        let rows = host.elements
            .filter { identifier(of: $0)?.hasPrefix("withdraw-breakdown-row-") == true }
            .sorted { $0.accessibilityFrame.minY < $1.accessibilityFrame.minY }
        #expect(rows.count == model.breakdownRows.count)

        let dollars = try #require(rows.first?.accessibilityLabel)
        #expect(dollars.contains("Dollars"))
        #expect(dollars.contains("$4.00"))
        #expect(!dollars.contains(" of "))

        let partial = try #require(rows.last?.accessibilityLabel)
        #expect(partial.contains("Jeffy"))
        #expect(partial.contains("$6.00 of $20.00"))
        #expect(partial.hasSuffix("$6.00") || partial.contains(", $6.00"))
    }

    @Test("3.7: a one-line row is 62 pt high and a partly used row within 4 pt of the frame's 81")
    func rowHeights() {
        func height(_ row: WithdrawReviewModel.BreakdownRow) -> CGFloat {
            UIHostingController(rootView: WithdrawV2BreakdownRow(row: row))
                .sizeThatFits(in: CGSize(width: 402, height: CGFloat.greatestFiniteMagnitude)).height
        }
        let single = height(.init(id: "a", name: "Dollars", amount: "$4.00"))
        let partial = height(.init(id: "b", name: "Jeffy", amount: "$1.10", partialDetail: "$1.10 of $4.50"))
        #expect(single == 62)
        // Text-driven, so it follows the system line heights: 83.7 pt against the frame's 81.
        #expect(abs(partial - 81) <= 4)
    }

    @Test("3.7: row content sits on the 20 pt margins, the partly used row taller for its subtitle")
    func rowGeometry() async throws {
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.mixed)
        let host = screen(model)
        defer { host.close() }
        try await waitUntil { host.elements.contains { identifier(of: $0) == "withdraw-breakdown-row-1" } }

        // A combined element reports the union of its children, so the frame is the content box
        // inside each row's padding, which is the 20 pt margin on both sides.
        let row = { (index: Int) in host.elements.first { identifier(of: $0) == "withdraw-breakdown-row-\(index)" } }
        let single = try #require(row(0)).accessibilityFrame
        let partial = try #require(row(1)).accessibilityFrame
        #expect(single.minX == 20)
        #expect(single.maxX == 382)
        #expect(partial.minX == 20)
        #expect(partial.maxX == 382)
        #expect(partial.height > single.height)
        #expect(partial.minY > single.maxY)
    }

    @Test("3.7: the largest text size and a long currency name stay inside the screen, the name clear of the amount")
    func largestTextLongName() async throws {
        let longName = "An Extraordinarily Long Currency Name Token"
        let funds = ReviewFunds.usd(
            dollars: 4_000_000,
            others: [(ReviewFunds.jeffy, 20_000_000)],
            names: [ReviewFunds.jeffy: longName]
        )
        let model = reviewModel(amount: 10_000_000, funds: funds)
        let host = screen(model, size: .accessibility5)
        defer { host.close() }
        try await waitUntil { host.elements.contains { identifier(of: $0) == "withdraw-breakdown-row-1" } }

        let total = try #require(host.elements.first { identifier(of: $0) == "withdraw-breakdown-total" })
        #expect(total.accessibilityFrame.minX >= 0)
        #expect(total.accessibilityFrame.maxX <= 402)
        for index in 0..<2 {
            let row = try #require(host.elements.first { identifier(of: $0) == "withdraw-breakdown-row-\(index)" })
            #expect(row.accessibilityFrame.minX >= 0)
            #expect(row.accessibilityFrame.maxX <= 402)
        }
        let long = try #require(host.elements.first { identifier(of: $0) == "withdraw-breakdown-row-1" })
        #expect(long.accessibilityLabel?.contains(longName) == true)
        #expect(long.accessibilityLabel?.contains("$6.00") == true)
    }

    @Test("3.7: every row carries its currency's icon, Dollars included, and a currency with none carries nil")
    func rowIcons() throws {
        let dollarsIcon = try #require(URL(string: "https://example.com/usdf.png"))
        let jeffyIcon = try #require(URL(string: "https://example.com/jeffy.png"))
        let funds = ReviewFunds.usd(
            dollars: 4_000_000,
            others: [(ReviewFunds.jeffy, 20_000_000), (ReviewFunds.speck, 5_000_000)],
            imageURLs: [WithdrawEntryFunds.dollarsID: dollarsIcon, ReviewFunds.jeffy: jeffyIcon]
        )
        let model = reviewModel(amount: 28_000_000, funds: funds)
        let rows = model.breakdownRows
        #expect(rows.map(\.id) == [WithdrawEntryFunds.dollarsID, ReviewFunds.speck, ReviewFunds.jeffy])
        #expect(rows.map(\.imageURL) == [dollarsIcon, nil, jeffyIcon])
    }

    @Test("C4: the rows add up to the amount, conversion fees included")
    func rowsSum() throws {
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.mixed)
        let plan = try #require(model.displayPlan)
        let taken = plan.legs.reduce(Int64(0)) { $0 + $1.takenMicros }
        #expect(taken == 10_000_000)
        #expect(taken == model.amountMicros)
    }

    @Test("C2: a balance too small to sell has no row")
    func dustHasNoRow() {
        let funds = ReviewFunds.usd(dollars: 1_000_000, others: [(ReviewFunds.speck, 9_999), (ReviewFunds.jeffy, 5_000_000)])
        let model = reviewModel(amount: 2_000_000, funds: funds)
        #expect(model.breakdownRows.map(\.id) == [WithdrawEntryFunds.dollarsID, ReviewFunds.jeffy])
        #expect(model.breakdownRows.last?.amount == "$1.00")
        #expect(model.breakdownRows.last?.partialDetail == "$1.00 of $5.00")
    }

    @Test("C5: 54 currencies give 54 rows, smallest balance first, only the last partial")
    func fiftyFourRows() throws {
        var others: [(String, Int64)] = []
        var names: [String: String] = [:]
        for index in 1...53 {
            let id = String(format: "currency-%02d", index)
            // Listed largest first, so the order comes from the plan.
            others.insert((id, 1_000_000 + Int64(index) * 10_000), at: 0)
            names[id] = String(format: "Currency %02d", index)
        }
        let funds = ReviewFunds.usd(dollars: 1_000_000, others: others, feeMicros: 500_000, names: names)
        let model = reviewModel(amount: 67_000_000, funds: funds)
        let rows = model.breakdownRows
        #expect(rows.count == 54)
        #expect(rows.first?.name == "Dollars")
        #expect(rows.dropFirst().map(\.name) == (1...53).map { String(format: "Currency %02d", $0) })
        #expect(rows.dropLast().allSatisfy { $0.partialDetail == nil })
        #expect(rows.last?.partialDetail?.hasSuffix(" of $1.53") == true)
        let plan = try #require(model.displayPlan)
        #expect(plan.legs.reduce(Int64(0)) { $0 + $1.takenMicros } == 67_000_000)
    }

    @Test("C7: the tray names the 1% rate")
    func trayRate() {
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.mixed)
        #expect(model.conversionRateText == "1%")
        #expect(WithdrawReviewModel.percentText(bps: 250) == "2.5%")
        #expect(WithdrawReviewModel.percentText(bps: 125) == "1.25%")
    }
}
}

// MARK: - D1 · Quote refresh -

extension WithdrawV2ReviewTests {

@MainActor
@Suite("D1 · Quote refresh")
struct QuoteRefresh {

    @Test("D1-1: while refreshing the pill shows, the estimate stays and the swipe is disabled")
    func refreshing() async throws {
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.jeffyOnly(feeMicros: 250_000))
        let gate = GatedLoad()
        let refresh = Task { await model.refresh(load: gate.load) }
        try await waitUntil { gate.isWaiting }

        #expect(model.phase == .refreshing)
        #expect(model.pill == .updating)
        #expect(model.receiveText == "$9.65 USDC")
        #expect(model.amountText == "$10.00")
        #expect(!model.requiresAccept)
        #expect(!model.canSwipe)
        await #expect(throws: WithdrawReviewModel.SwipeRefused.self) {
            try await model.commitSwipe(arm: model.swipeArm)
        }

        gate.release(ReviewFunds.jeffyOnly(feeMicros: 200_000))
        await refresh.value
        #expect(model.phase == .updated)
        #expect(model.receiveText == "$9.70 USDC")
    }

    @Test("D1-2: a move up lands as 3.5b with no Accept")
    func up() async {
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.jeffyOnly(feeMicros: 250_000))
        await model.refresh { ReviewFunds.jeffyOnly(feeMicros: 200_000) }
        #expect(model.phase == .updated)
        #expect(model.pill == .updated)
        #expect(!model.requiresAccept)
        #expect(model.canSwipe)
        #expect(model.receiveText == "$9.70 USDC")
    }

    @Test("D1-3: down by exactly 1% of the cents shown lands as 3.5b, one cent more as 3.5c")
    func onePercentEdge() async {
        // $10,353,535 less its 1% conversion fee is $10.25, so $10.00 after the $0.25 fee,
        // and $10.00 less 1% is $9.90.
        let exact = reviewModel(amount: 10_353_535, funds: ReviewFunds.jeffyOnly(feeMicros: 250_000))
        await exact.refresh { ReviewFunds.jeffyOnly(feeMicros: 350_000) }
        #expect(exact.phase == .updated)
        #expect(exact.receiveText == "$9.90 USDC")

        let over = reviewModel(amount: 10_353_535, funds: ReviewFunds.jeffyOnly(feeMicros: 250_000))
        await over.refresh { ReviewFunds.jeffyOnly(feeMicros: 360_000) }
        #expect(over.phase == .dropped(previousMicros: 10_000_000, newMicros: 9_890_000))
    }

    @Test("Q45: a sub-cent move that leaves the cents shown unchanged lands as 3.5b")
    func subCentMove() async {
        // $9.7549 and $9.7451 both read "$9.75 USDC": $9.90 less the fee.
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.jeffyOnly(feeMicros: 145_100))
        #expect(model.receiveText == "$9.75 USDC")
        await model.refresh { ReviewFunds.jeffyOnly(feeMicros: 154_900) }
        #expect(model.phase == .updated)
        #expect(model.receiveText == "$9.75 USDC")
        #expect(!model.requiresAccept)
        #expect(model.canSwipe)
    }

    @Test("Q45: a raw drop past 1% that shows as exactly 1% lands as 3.5b")
    func rawDropShownAsOnePercent() async {
        // $1.004999 to $0.994 is 1.09% raw, but reads $1.00 to $0.99, exactly 1%.
        let model = reviewModel(amount: 1_250_000, funds: ReviewFunds.jeffyOnly(feeMicros: 232_501))
        #expect(model.displayedEstimateMicros == 1_004_999)
        #expect(model.receiveText == "$1.00 USDC")
        await model.refresh { ReviewFunds.jeffyOnly(feeMicros: 243_500) }
        #expect(model.displayedEstimateMicros == 994_000)
        #expect(model.phase == .updated)
        #expect(model.receiveText == "$0.99 USDC")
    }

    @Test("D1-4, D1-7: $1.00 to $0.98 lands as 3.5c with the callout, and nothing submits")
    func smallDropNeedsAccept() async {
        let submissions = Submissions()
        // 1,262,626 less its 1% conversion fee is $1.25, so $1.00 after the $0.25 fee.
        let model = reviewModel(amount: 1_262_626, funds: ReviewFunds.jeffyOnly(feeMicros: 250_000), submissions: submissions)
        #expect(model.receiveText == "$1.00 USDC")

        await model.refresh { ReviewFunds.jeffyOnly(feeMicros: 270_000) }
        #expect(model.phase == .dropped(previousMicros: 1_000_000, newMicros: 980_000))
        #expect(model.requiresAccept)
        #expect(model.pill == nil)
        #expect(model.dropMessage == "Updated from $1.00 to $0.98 USDC (-$0.02). Accept the new amount to continue.")
        // The card already shows the new estimate and fee; the old amount is only in the callout.
        #expect(model.receiveText == "$0.98 USDC")
        #expect(model.feeText == "$0.27")
        #expect(!model.canSwipe)
        await #expect(throws: WithdrawReviewModel.SwipeRefused.self) {
            try await model.commitSwipe(arm: model.swipeArm)
        }
        #expect(submissions.plans.isEmpty)
    }

    @Test("D1-7: the callout carries the frame's example amounts")
    func calloutExample() async {
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.jeffyOnly(feeMicros: 270_000))
        #expect(model.receiveText == "$9.63 USDC")
        await model.refresh { ReviewFunds.jeffyOnly(feeMicros: 500_000) }
        #expect(model.dropMessage == "Updated from $9.63 to $9.40 USDC (-$0.23). Accept the new amount to continue.")
    }

    @Test("3.5c at CA$300.00: the card, fees and Breakdown show the new quote before Accept")
    func cadDropShowsNewQuote() async throws {
        let submissions = Submissions()
        // $200.00 of Dollars and $54.65 of Jeffy with a $0.50 fee, at 1.40.
        let start = ReviewFunds.cad(fx: 1.40, dollars: 280_000_000, jeffy: 76_510_000, feeMicros: 700_000, feeQuarks: 500_000)
        let model = reviewModel(amount: 300_000_000, funds: start, submissions: submissions)
        #expect(model.amountText == "CA$300.00")
        #expect(model.feeText == "CA$0.70")
        #expect(model.conversionFeesText == "CA$0.20")
        // CA$300.00 less CA$0.20 and CA$0.70 at 1.40 CAD per USD.
        #expect(model.receiveText == "$213.64 USDC")
        #expect(model.breakdownRows.map(\.amount) == ["CA$280.00", "CA$20.00"])
        #expect(model.breakdownRows.map(\.partialDetail) == [nil, "CA$20.00 of CA$76.51"])

        // At 1.43 the same balances restate higher and the fee rounds to CA$0.72.
        await model.refresh {
            ReviewFunds.cad(fx: 1.43, dollars: 286_000_000, jeffy: 78_149_500, feeMicros: 720_000, feeQuarks: 500_000)
        }
        #expect(model.phase == .dropped(previousMicros: 213_640_000, newMicros: 209_190_000))
        #expect(model.dropMessage == "Updated from $213.64 to $209.19 USDC (-$4.45). Accept the new amount to continue.")
        #expect(model.amountText == "CA$300.00")
        #expect(model.feeText == "CA$0.72")
        #expect(model.conversionFeesText == "CA$0.14")
        #expect(model.receiveText == "$209.19 USDC")
        #expect(model.breakdownRows.map(\.amount) == ["CA$286.00", "CA$14.00"])
        #expect(model.breakdownRows.map(\.partialDetail) == [nil, "CA$14.00 of CA$78.15"])
        let card = [model.amountText, model.feeText, model.conversionFeesText, model.receiveText]
            + model.breakdownRows.flatMap { [$0.amount, $0.partialDetail ?? ""] }
        #expect(!card.contains { $0.contains("213.64") })

        // Nothing submits until Accept, and Accept needs a fresh drag.
        #expect(!model.canSwipe)
        let droppedArm = model.swipeArm
        await #expect(throws: WithdrawReviewModel.SwipeRefused.self) {
            try await model.commitSwipe(arm: droppedArm)
        }
        #expect(submissions.plans.isEmpty)

        model.acceptNewAmount()
        #expect(model.receiveText == "$209.19 USDC")
        await #expect(throws: WithdrawReviewModel.SwipeRefused.self) {
            try await model.commitSwipe(arm: droppedArm)
        }
        try await model.commitSwipe(arm: model.swipeArm)
        #expect(submissions.plans.count == 1)
        // The exact fee, $0.50 at 1.43, comes off once, after the CA$0.14 conversion fee: not the CA$0.72 shown.
        #expect(submissions.plans.first?.receiveMicros == 299_144_999)
    }

    @Test("D1-8: Accept lands the new estimate with a fresh swipe at rest")
    func accept() async throws {
        let submissions = Submissions()
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.jeffyOnly(feeMicros: 270_000), submissions: submissions)
        await model.refresh { ReviewFunds.jeffyOnly(feeMicros: 500_000) }
        let droppedArm = model.swipeArm

        model.acceptNewAmount()
        #expect(model.phase == .ready)
        #expect(model.receiveText == "$9.40 USDC")
        #expect(model.swipeArm != droppedArm)
        #expect(model.canSwipe)
        #expect(!model.requiresAccept)
        await #expect(throws: WithdrawReviewModel.SwipeRefused.self) {
            try await model.commitSwipe(arm: droppedArm)
        }
        try await model.commitSwipe(arm: model.swipeArm)
        #expect(submissions.plans.count == 1)
        #expect(submissions.plans.first?.receiveMicros == 9_400_000)
    }

    @Test("Q45: a drag begun before the quote changed can't submit")
    func dragCancelled() async throws {
        let submissions = Submissions()
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.jeffyOnly(feeMicros: 250_000), submissions: submissions)
        let armAtDragStart = model.swipeArm

        await model.refresh { ReviewFunds.jeffyOnly(feeMicros: 200_000) }
        #expect(model.swipeArm != armAtDragStart)
        await #expect(throws: WithdrawReviewModel.SwipeRefused.self) {
            try await model.commitSwipe(arm: armAtDragStart)
        }
        #expect(submissions.plans.isEmpty)

        try await model.commitSwipe(arm: model.swipeArm)
        #expect(submissions.plans.count == 1)
    }

    @Test("D1-5, D1-6: the Updated pill goes after 2 s")
    func pillGoesAfterTwoSeconds() async throws {
        let clock = SteppedClock()
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.jeffyOnly(feeMicros: 250_000), clock: clock)
        await model.refresh { ReviewFunds.jeffyOnly(feeMicros: 200_000) }
        #expect(model.pill == .updated)
        try await waitUntil { clock.sleeperCount == 1 }

        clock.advance(by: .milliseconds(1_999))
        for _ in 0..<20 { await Task.yield() }
        #expect(model.pill == .updated)

        clock.advance(by: .milliseconds(1))
        try await waitUntil { model.pill == nil }
        #expect(model.phase == .ready)
        #expect(model.canSwipe)
        #expect(WithdrawReviewModel.updatedPillDuration == .seconds(2))
        #expect(WithdrawReviewModel.digitRollDuration == .milliseconds(180))
    }

    @Test("D1-6: Reduce Motion swaps figures at once; otherwise they roll over 180 ms")
    func reduceMotion() {
        #expect(WithdrawV2ReviewScreen.digitTransition(reduceMotion: true) == .identity)
        #expect(WithdrawV2ReviewScreen.valueAnimation(reduceMotion: true) == nil)
        #expect(WithdrawV2ReviewScreen.digitTransition(reduceMotion: false) == .numericText())
        #expect(WithdrawV2ReviewScreen.valueAnimation(reduceMotion: false) == .easeOut(duration: 0.18))
    }

    @Test("D1-7: the callout keeps the ASCII copy and never breaks inside a figure")
    func calloutBody() {
        let message = "Updated from $9.73 to $9.50 USDC (-$0.23). Accept the new amount to continue."
        let body = WithdrawV2ReviewScreen.calloutBody(message)
        #expect(body == "Updated from $9.73 to $9.50\u{00A0}USDC (-\u{2060}$0.23). Accept the new amount to\u{00A0}continue.")
        #expect(body.replacingOccurrences(of: "\u{2060}", with: "").replacingOccurrences(of: "\u{00A0}", with: " ") == message)
    }

    @Test("A real rate move replans in USDC: up 3.5b, down past 1% 3.5c")
    func rateMove() async {
        let start = ReviewFunds.cad(fx: 2, dollars: 0, jeffy: 40_000_000, feeMicros: 500_000)
        let up = reviewModel(amount: 10_500_000, funds: start)
        await up.refresh { ReviewFunds.cad(fx: 1.99, dollars: 0, jeffy: 40_000_000, feeMicros: 500_000) }
        #expect(up.phase == .updated)
        #expect(up.displayedEstimateMicros == 4_973_618)

        let down = reviewModel(amount: 10_500_000, funds: start)
        await down.refresh { ReviewFunds.cad(fx: 2.5, dollars: 0, jeffy: 40_000_000, feeMicros: 630_000) }
        #expect(down.phase == .dropped(previousMicros: 4_950_000, newMicros: 3_910_000))
    }

    @Test("Terms marked stale lock the swipe through a failed load, until valid ones land")
    func requireFreshTerms_locksUntilLanded() async {
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.dollarsOnly)
        model.requireFreshTerms()
        #expect(!model.canSwipe)
        #expect(model.pill == nil)

        await model.refresh { throw LoadFailed() }
        #expect(!model.canSwipe)

        let gate = GatedLoad()
        let refresh = Task { await model.refresh { try await gate.load() } }
        while !gate.isWaiting { await Task.yield() }
        #expect(!model.canSwipe)
        #expect(model.pill == nil)

        gate.release(ReviewFunds.usd(dollars: 25_000_000, others: [], feeMicros: 500_000))
        await refresh.value
        #expect(model.canSwipe)
        #expect(model.phase == .ready)
        #expect(model.pill == nil)
        #expect(model.receiveText == "$9.50 USDC")
    }

    @Test("A failed load keeps the estimate on screen and says why, and a swipe on it sends nothing")
    func loadFails() async {
        let submissions = Submissions()
        var refusals: [WithdrawFailureRoute] = []
        let model = reviewModel(
            amount: 10_000_000,
            funds: ReviewFunds.jeffyOnly(feeMicros: 250_000),
            submissions: submissions,
            onRefused: { refusals.append($0) }
        )
        await model.refresh { throw LoadFailed() }
        #expect(model.phase == .ready)
        #expect(model.receiveText == "$9.65 USDC")
        #expect(model.refusal == .rateUnavailable)
        #expect(refusals == [.rateUnavailable])

        // The next failed refresh doesn't open the tray again; a swipe does.
        await model.refresh { throw LoadFailed() }
        #expect(refusals.count == 1)
        #expect(model.canSwipe)
        await #expect(throws: WithdrawReviewModel.SwipeRefused.self) {
            try await model.commitSwipe(arm: model.swipeArm)
        }
        #expect(refusals == [.rateUnavailable, .rateUnavailable])
        #expect(submissions.plans.isEmpty)

        await model.refresh { ReviewFunds.jeffyOnly(feeMicros: 250_000) }
        #expect(model.refusal == nil)
        try? await model.commitSwipe(arm: model.swipeArm)
        #expect(submissions.plans.count == 1)
    }

    @Test("A refreshed balance too small for the amount says so, and a swipe sends nothing")
    func refreshedOverCeiling() async {
        let submissions = Submissions()
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.jeffyOnly(feeMicros: 250_000), submissions: submissions)
        await model.refresh { ReviewFunds.usd(dollars: 0, others: [(ReviewFunds.jeffy, 5_000_000)]) }
        #expect(model.refusal == .balanceChanged)
        #expect(model.receiveText == "$9.65 USDC")
        await #expect(throws: WithdrawReviewModel.SwipeRefused.self) {
            try await model.commitSwipe(arm: model.swipeArm)
        }
        #expect(submissions.plans.isEmpty)
    }

    @Test("A quote landing during a drag cancels it: the swipe begun before can't submit")
    func gestureCancelledByQuote() async {
        let submissions = Submissions()
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.jeffyOnly(feeMicros: 250_000), submissions: submissions)
        let begun = model.swipeArm
        await model.refresh { ReviewFunds.jeffyOnly(feeMicros: 250_000) }
        #expect(model.swipeArm != begun)
        await #expect(throws: WithdrawReviewModel.SwipeRefused.self) {
            try await model.commitSwipe(arm: begun)
        }
        #expect(submissions.plans.isEmpty)
    }

    @Test("No refresh starts while 3.5c waits for Accept")
    func noRefreshWhileDropped() async {
        let model = reviewModel(amount: 10_000_000, funds: ReviewFunds.jeffyOnly(feeMicros: 270_000))
        await model.refresh { ReviewFunds.jeffyOnly(feeMicros: 500_000) }
        var loads = 0
        await model.refresh {
            loads += 1
            return ReviewFunds.jeffyOnly(feeMicros: 270_000)
        }
        #expect(loads == 0)
        #expect(model.requiresAccept)
    }
}
}

// MARK: - Production plan -

extension WithdrawV2ReviewTests {

/// The production entry path against the shared executable cases, by name.
@MainActor
@Suite("Production plan")
struct ProductionPlan {

    private let validator = AmountValidator(separator: ".")

    @Test("exec-source-9999-excluded: a 9,999-micro balance is out of the ceiling and the rows")
    func source9999() throws {
        let funds = ReviewFunds.usd(dollars: 1_000_000, others: [(ReviewFunds.speck, 9_999), (ReviewFunds.jeffy, 5_000_000)])
        let entry = WithdrawAmountEntryModel(funds: funds, amountValidator: validator) { _ in }
        entry.enteredAmount = "2.00"
        let plan = try #require(entry.plan)
        #expect(plan.ceilingMicros == 6_000_000)
        #expect(entry.hint == "Enter up to $6.00")
        #expect(plan.excludedSources == [ReviewFunds.speck])
        #expect(plan.legs.map(\.soldMicros) == [1_000_000, 1_000_000])
        #expect(plan.receiveMicros == 1_740_000)
        #expect(entry.canProceed)
    }

    @Test("exec-dollars-4999-excluded: Dollars under the dust floor have no row")
    func dollars4999() throws {
        let funds = ReviewFunds.usd(dollars: 4_999, others: [(ReviewFunds.jeffy, 5_000_000)])
        let plan = try #require(funds.plan(amountMicros: 1_000_000))
        #expect(plan.ceilingMicros == 5_000_000)
        #expect(plan.excludedSources == [WithdrawEntryFunds.dollarsID])
        #expect(plan.legs.map(\.source) == [ReviewFunds.jeffy])
        #expect(plan.receiveMicros == 740_000)
    }

    @Test("exec-raw-funds-executable-refuses: an unsellable balance can't lift the ceiling")
    func rawFundsRefused() throws {
        let funds = ReviewFunds.usd(dollars: 1_005_000, others: [(ReviewFunds.speck, 9_999)])
        let entry = WithdrawAmountEntryModel(funds: funds, amountValidator: validator) { _ in }
        entry.enteredAmount = "1.01"
        let plan = try #require(entry.plan)
        #expect(plan.status == .overCeiling)
        #expect(plan.ceilingMicros == 1_005_000)
        #expect(!entry.canProceed)
        #expect(entry.hint == "Enter up to $1.00")
    }

    @Test("exec-keypad-subminimum-partial-after-dollars: Next goes ahead and the swipe refuses")
    func keypadSubminimum() async throws {
        let funds = ReviewFunds.usd(dollars: 5_009_900, others: [(ReviewFunds.jeffy, 5_000_000)])
        var handed: [Int64] = []
        let entry = WithdrawAmountEntryModel(funds: funds, amountValidator: validator) { handed.append($0) }
        entry.enteredAmount = "5.01"
        let plan = try #require(entry.plan)
        #expect(plan.status == .preflightFailed)
        #expect(plan.ceilingMicros == 10_009_900)
        #expect(plan.failure == .legBelowMinimum(source: ReviewFunds.jeffy, soldMicros: 100, minimumMicros: 10_000))
        #expect(entry.canProceed)
        entry.next()
        #expect(handed == [5_010_000])

        let submissions = Submissions()
        let review = reviewModel(amount: 5_010_000, funds: funds, submissions: submissions)
        #expect(review.card == .mixed)
        #expect(review.receiveText == "$4.76 USDC")
        #expect(review.breakdownRows.map(\.id) == [WithdrawEntryFunds.dollarsID, ReviewFunds.jeffy])
        #expect(review.refusal == .balanceChanged)
        await #expect(throws: WithdrawReviewModel.SwipeRefused.self) {
            try await review.commitSwipe(arm: review.swipeArm)
        }
        #expect(submissions.plans.isEmpty)
    }

    @Test("exec-mixed-dollars-then-partial: the review shows the case's figures")
    func mixedCase() throws {
        let plan = try #require(ReviewFunds.mixed.plan(amountMicros: 10_000_000))
        #expect(plan.ceilingMicros == 24_000_000)
        #expect(plan.grossMicros == 10_000_000)
        #expect(plan.conversionFeeMicros == 60_000)
        #expect(plan.receiveMicros == 9_690_000)
    }
}
}
