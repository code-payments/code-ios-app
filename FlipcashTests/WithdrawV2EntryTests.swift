//
//  WithdrawV2EntryTests.swift
//  FlipcashTests
//

import Foundation
import SwiftUI
import Testing
import FlipcashCore
import FlipcashUI
@testable import FlipcashCore
@testable import Flipcash

// MARK: - Fixtures -

private enum Funds {

    static let otherID = PublicKey.usdc.base58
    static let secondID = PublicKey.mock.base58

    /// `dollars` and `others` in USD micros, with a $0.50 fee unless given.
    static func usd(dollars: Int64, others: [(String, Int64)] = [], feeMicros: Int64 = 500_000) -> WithdrawEntryFunds {
        WithdrawEntryFunds(
            currency: .usd,
            rate: .oneToOne,
            dollarsQuarks: UInt64(dollars),
            sources: others.map { .worth($0.0, $0.1) },
            feeMicros: feeMicros,
            fee: TokenAmount(quarks: UInt64(feeMicros), mint: .usdf)
        )
    }
}

private let fixedSeparator = AmountValidator(separator: ".")

@MainActor
private func amountModel(_ funds: WithdrawEntryFunds, onNext: @escaping (Int64) -> Void = { _ in }) -> WithdrawAmountEntryModel {
    WithdrawAmountEntryModel(funds: funds, amountValidator: fixedSeparator, onNext: onNext)
}

/// Withdraw v2 amount and address entry (§7 A and B).
@MainActor
@Suite("Withdraw v2 entry")
struct WithdrawV2EntryTests {}

// MARK: - Amount entry -

extension WithdrawV2EntryTests {

@MainActor
@Suite("Amount entry")
struct AmountEntry {

    @Test("A2: an empty amount keeps Next disabled with a plain hint")
    func emptyAmount() {
        let model = amountModel(Funds.usd(dollars: 10_000_000))
        #expect(model.amountMicros == 0)
        #expect(!model.canProceed)
        #expect(!model.hintIsError)
        #expect(model.hint == "Enter up to $10.00")
    }

    @Test("Dollars use the display rate for the amount and deduct the fee in USDF", arguments: [
        (CurrencyCode.usd, 1.0, 500_000, "5.00", 4_500_000),
        (.cad, 1.4, 700_000, "7.00", 4_500_000),
    ] as [(CurrencyCode, Double, Int64, String, Int64)])
    func dollarsAfterFee(currency: CurrencyCode, rate: Double, fee: Int64, amount: String, net: Int64) {
        let funds = WithdrawEntryFunds(
            currency: currency, rate: Rate(exchangeRate: rate, currency: currency),
            dollarsQuarks: 10_000_000, sources: [], feeMicros: fee,
            fee: TokenAmount(quarks: 500_000, mint: .usdf)
        )
        let model = amountModel(funds)
        model.enteredAmount = amount
        #expect(funds.amountQuarks(model.amountMicros) == 5_000_000)
        #expect(funds.netUsdcMicros(amountMicros: model.amountMicros) == net)
    }

    @Test("A3: Dollars alone show the Dollars balance as the ceiling")
    func dollarsOnlyCeiling() {
        let model = amountModel(Funds.usd(dollars: 12_340_000))
        #expect(model.hint == "Enter up to $12.34")
    }

    @Test("B6: one other currency shows its whole balance, before the 1% conversion fee")
    func otherCurrencyCeiling() {
        let model = amountModel(Funds.usd(dollars: 0, others: [(Funds.otherID, 10_000_000)]))
        #expect(model.plan?.ceilingMicros == 10_000_000)
        #expect(model.hint == "Enter up to $10.00")
    }

    @Test("A3: a ceiling between units is floored, never rounded up")
    func ceilingFloored() {
        // The ceiling is the whole balance, 1,234,567, and the hint floors it to a cent.
        let model = amountModel(Funds.usd(dollars: 0, others: [(Funds.otherID, 1_234_567)]))
        #expect(model.plan?.ceilingMicros == 1_234_567)
        #expect(model.hint == "Enter up to $1.23")
    }

    @Test("A3: dust is left out of the ceiling")
    func dustLeftOut() {
        let model = amountModel(Funds.usd(dollars: 2_000_000, others: [(Funds.otherID, 4_999)]))
        #expect(model.plan?.ceilingMicros == 2_000_000)
    }

    @Test("A4: an amount within the ceiling enables Next and hands the amount on")
    func withinCeiling() {
        var handed: [Int64] = []
        let model = amountModel(Funds.usd(dollars: 10_000_000)) { handed.append($0) }
        model.enteredAmount = "5"
        #expect(model.canProceed)
        #expect(!model.hintIsError)
        model.next()
        #expect(handed == [5_000_000])
        #expect(model.dialogItem == nil)
    }

    @Test("A4: an amount exactly at the ceiling goes ahead")
    func atCeiling() {
        let model = amountModel(Funds.usd(dollars: 0, others: [(Funds.otherID, 10_000_000)]))
        model.enteredAmount = "9.90"
        #expect(model.canProceed)
        #expect(model.plan?.status == .ok)
    }

    @Test("A5: over the ceiling the hint turns red, Next is disabled and no dialog shows")
    func overCeiling() {
        var handed: [Int64] = []
        let model = amountModel(Funds.usd(dollars: 10_000_000)) { handed.append($0) }
        model.enteredAmount = "10.01"
        #expect(!model.canProceed)
        #expect(model.hintIsError)
        #expect(model.hint == "Enter up to $10.00")
        model.next()
        #expect(handed.isEmpty)
        #expect(model.dialogItem == nil)
        guard case .balanceWithLimit = model.subtitle else {
            Issue.record("Expected the ceiling subtitle over the ceiling")
            return
        }

        model.enteredAmount = "10"
        #expect(model.canProceed)
        #expect(!model.hintIsError)
    }

    @Test("A6: a non-USD display currency shows the hint in that currency")
    func nonUsdCurrency() {
        let funds = WithdrawEntryFunds(
            currency: .cad,
            rate: Rate(fx: 1.37, currency: .cad),
            dollarsQuarks: 185_474_453,
            sources: [],
            feeMicros: 690_000,
            fee: TokenAmount(quarks: 500_000, mint: .usdf)
        )
        let model = amountModel(funds)
        model.enteredAmount = "12.50"
        #expect(model.amountMicros == 12_500_000)
        #expect(model.canProceed)
        // §5 copy: a CAD figure must not read as US dollars (Q22).
        #expect(model.hint == "Enter up to CA$254.10")
        #expect(funds.text(micros: 12_500_000) == "CA$12.50")
        #expect(funds.feeText == "CA$0.69")
        model.enteredAmount = "0.50"
        #expect(model.hint == "Minimum withdrawal CA$0.70")
    }

    @Test("A6: the amount screen's field and limit line print CA$ for CAD; USD and euros keep the shared path")
    func amountScreenSymbols() throws {
        func funds(_ currency: CurrencyCode) -> WithdrawEntryFunds {
            WithdrawEntryFunds(
                currency: currency,
                rate: Rate(fx: 1.37, currency: currency),
                dollarsQuarks: 185_474_453,
                sources: [],
                feeMicros: 690_000,
                fee: TokenAmount(quarks: 500_000, mint: .usdf)
            )
        }

        let cad = amountModel(funds(.cad))
        #expect(cad.displayOverride == EnterAmountView.DisplayOverride(currency: .cad, symbol: "CA$"))
        let override = try #require(cad.displayOverride)
        // The line the view prints is the hint's own text, floored ceiling included.
        func line(_ model: WithdrawAmountEntryModel) throws -> String {
            guard case .balanceWithLimit(let balance) = model.subtitle else {
                Issue.record("Expected the ceiling as a balance subtitle")
                return ""
            }
            return "Enter up to \(override.text(for: balance.nativeAmount))"
        }
        #expect(try line(cad) == "Enter up to CA$254.10")
        // Over the ceiling the line stays the ceiling, and the hint agrees with it.
        cad.enteredAmount = "300"
        #expect(cad.hint == "Enter up to CA$254.10")
        #expect(try line(cad) == cad.hint)

        // The field's formatter is a copy: the cached one still prints a bare "$".
        let shared = NumberFormatter.fiat(currency: .cad, minimumFractionDigits: 0)
        let drawn = override.formatter(from: shared)
        #expect(drawn !== shared)
        #expect(drawn.string(from: Decimal(string: "12.5")!) == "CA$12.5")
        #expect(drawn.string(byConvertingString: "12") == "CA$12")
        #expect(drawn.string(from: Decimal(string: "-12.5")!) == "-CA$12.5")
        #expect(shared.string(from: Decimal(string: "12.5")!) == "$12.5")
        #expect(NumberFormatter.fiat(currency: .cad, minimumFractionDigits: 0).positivePrefix == "$")

        // USD and a non-dollar currency take no override and keep the shared "Enter up to" balance.
        for currency in [CurrencyCode.usd, .eur] {
            let model = amountModel(funds(currency))
            #expect(model.displayOverride == nil)
            guard case .balanceWithLimit = model.subtitle else {
                Issue.record("Expected the shared balance subtitle for \(currency)")
                return
            }
        }
        #expect(EnterAmountView.DisplayOverride(currency: .usd, symbol: nil).formatter(from: shared) === shared)
    }

    @Test("Q22: other dollar currencies carry their own symbol; USD and non-dollar symbols are unchanged")
    func dollarCurrencySymbols() {
        func text(_ currency: CurrencyCode, _ micros: Int64 = 12_500_000) -> String {
            WithdrawEntryFunds(
                currency: currency,
                rate: Rate(fx: 1, currency: currency),
                dollarsQuarks: 0,
                sources: [],
                feeMicros: 0,
                fee: .zero(mint: .usdf)
            ).text(micros: micros)
        }
        #expect(text(.usd) == "$12.50")
        #expect(text(.cad) == "CA$12.50")
        #expect(text(.aud) == "A$12.50")
        #expect(text(.nzd) == "NZ$12.50")
        #expect(text(.mxn) == "MX$12.50")
        // No locale gives HKD a one-character symbol, so the shared formatter prints none.
        #expect(text(.hkd) == "HK$12.50")
        #expect(text(.eur) == "€12.50")
        #expect(WithdrawEntryFunds.dollarPrefix(for: .usd) == nil)
        #expect(WithdrawEntryFunds.dollarPrefix(for: .eur) == nil)
        // A dollar currency whose en_US symbol is just its code still gets a "$" form.
        #expect(WithdrawEntryFunds.dollarPrefix(for: .sgd) == "SG$")
    }

    @Test("A10: a positive amount at or below the fee shows the minimum and explains on Next", arguments: ["0.25", "0.50"])
    func belowMinimum(entered: String) {
        var handed: [Int64] = []
        let model = amountModel(Funds.usd(dollars: 10_000_000)) { handed.append($0) }
        model.enteredAmount = entered
        #expect(model.hint == "Minimum withdrawal $0.51")
        #expect(model.hintIsError)
        #expect(model.canProceed)
        guard case .error("Minimum withdrawal $0.51") = model.subtitle else {
            Issue.record("Expected the minimum as an error subtitle")
            return
        }

        model.next()
        #expect(handed.isEmpty)
        #expect(model.dialogItem?.title == "Withdrawal Amount Too Small")
        #expect(model.dialogItem?.subtitle == "Your withdrawal amount is too small to cover the fee. Please try a different amount")
    }

    @Test("A10: the fee plus one smallest unit is the first amount that goes ahead")
    func minimumGoesAhead() {
        var handed: [Int64] = []
        let model = amountModel(Funds.usd(dollars: 10_000_000)) { handed.append($0) }
        model.enteredAmount = "0.51"
        #expect(model.minimumHint == nil)
        model.next()
        #expect(handed == [510_000])
    }

    @Test("A5 before A10: an amount over a ceiling below the fee reads as over the ceiling")
    func overCheckedFirst() {
        let model = amountModel(Funds.usd(dollars: 300_000))
        model.enteredAmount = "0.40"
        #expect(model.plan?.status == .overCeiling)
        #expect(!model.canProceed)
        #expect(model.hint == "Enter up to $0.30")
    }

    @Test("A8: the balance is zero only when nothing is spendable")
    func moneyState() {
        #expect(Funds.usd(dollars: 0).moneyState == .zero)
        #expect(Funds.usd(dollars: 0, others: [(Funds.otherID, 4_999)]).moneyState == .zero)
        #expect(Funds.usd(dollars: 10_000).moneyState == .atOrBelowFee)
        #expect(Funds.usd(dollars: 0, others: [(Funds.otherID, 10_000_000)]).moneyState == .spendable)
        #expect(Funds.usd(dollars: 400_000).moneyState == .atOrBelowFee)
    }

    @Test("A9: the below-fee tray names the fee")
    func belowFeeTrayCopy() {
        let copy = WithdrawAmountEntryModel.belowFeeTray(feeText: Funds.usd(dollars: 0).feeText)
        #expect(copy.title == "Balance Below Withdrawal Fee")
        #expect(copy.message == "You need more than $0.50 to withdraw to a Solana wallet. Add money to continue.")
        #expect(copy.primary == "Add Money")
        #expect(copy.secondary == "Not Now")
    }

    @Test("The flat fee rounds half-up to the smallest unit")
    func feeRounding() {
        #expect(WithdrawEntryFunds.roundedHalfUpToUnit(684_999, minorDigits: 2) == 680_000)
        #expect(WithdrawEntryFunds.roundedHalfUpToUnit(685_000, minorDigits: 2) == 690_000)
        #expect(WithdrawEntryFunds.roundedHalfUpToUnit(1_499_999, minorDigits: 0) == 1_000_000)
        #expect(WithdrawEntryFunds.roundedHalfUpToUnit(1_500_000, minorDigits: 0) == 2_000_000)
    }

    @Test("The title reads Amount to Withdraw")
    func title() {
        #expect(WithdrawAmountEntryModel.title == "Amount to Withdraw")
    }
}

}

// MARK: - Address entry -

/// A checker the test answers by hand, recording each address it was asked about.
@MainActor
private final class GatedChecker {

    private(set) var calls: [PublicKey] = []
    private var pending: [CheckedContinuation<WithdrawAddressVerdict, any Error>] = []

    var checker: WithdrawAddressChecker {
        { [self] key in
            try await withCheckedThrowingContinuation { continuation in
                Task { @MainActor in
                    self.calls.append(key)
                    self.pending.append(continuation)
                }
            }
        }
    }

    func resolve(_ result: Result<WithdrawAddressVerdict, any Error>) {
        guard !pending.isEmpty else {
            Issue.record("No check is waiting")
            return
        }
        pending.removeFirst().resume(with: result)
    }
}

/// A clock whose sleeps wait until the test moves it past their deadline.
final class SteppedClock: Clock, @unchecked Sendable {

    struct Instant: InstantProtocol {
        fileprivate var offset: Duration

        func advanced(by duration: Duration) -> Instant { Instant(offset: offset + duration) }
        func duration(to other: Instant) -> Duration { other.offset - offset }
        static func < (lhs: Instant, rhs: Instant) -> Bool { lhs.offset < rhs.offset }
    }

    private struct Sleeper {
        let id: Int
        let deadline: Instant
        let continuation: CheckedContinuation<Void, any Error>
    }

    private let lock = NSLock()
    private var current = Instant(offset: .zero)
    private var sleepers: [Sleeper] = []
    private var nextID = 0

    var now: Instant { lock.withLock { current } }
    var minimumResolution: Duration { .zero }

    /// How many sleeps are waiting.
    var sleeperCount: Int { lock.withLock { sleepers.count } }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = lock.withLock { nextID += 1; return nextID }
        try await withTaskCancellationHandler {
            try await withCheckedThrowingContinuation { (continuation: CheckedContinuation<Void, any Error>) in
                let ready = lock.withLock { () -> Bool in
                    if deadline <= current { return true }
                    sleepers.append(Sleeper(id: id, deadline: deadline, continuation: continuation))
                    return false
                }
                if ready { continuation.resume() }
            }
        } onCancel: {
            let cancelled = lock.withLock { () -> Sleeper? in
                guard let index = sleepers.firstIndex(where: { $0.id == id }) else { return nil }
                return sleepers.remove(at: index)
            }
            cancelled?.continuation.resume(throwing: CancellationError())
        }
    }

    func advance(by duration: Duration) {
        let due = lock.withLock { () -> [Sleeper] in
            current = current.advanced(by: duration)
            let due = sleepers.filter { $0.deadline <= current }
            sleepers.removeAll { $0.deadline <= current }
            return due
        }
        due.forEach { $0.continuation.resume() }
    }
}

private struct CheckFailed: Error {}

extension WithdrawV2EntryTests {

@MainActor
@Suite("Address entry")
struct AddressEntry {

    let valid = PublicKey.usdc.base58
    let other = PublicKey.usdf.base58

    private func make(
        amountMicros: Int64 = 5_000_000,
        checker: GatedChecker,
        clock: SteppedClock = SteppedClock(),
        onReview: @escaping (Int64, PublicKey) -> Void = { _, _ in },
        onChangeAmount: @escaping () -> Void = {}
    ) -> WithdrawAddressEntryModel {
        WithdrawAddressEntryModel(
            amountMicros: amountMicros,
            funds: Funds.usd(dollars: 10_000_000),
            checker: checker.checker,
            clock: clock,
            onReview: onReview,
            onChangeAmount: onChangeAmount
        )
    }

    /// Lets queued main-actor work run.
    private func drain() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test("B2: Paste shows when empty, Clear when filled, and Clear empties the field")
    func pasteAndClear() {
        let model = make(checker: GatedChecker())
        #expect(model.isEmpty)
        #expect(!model.canProceed)
        model.edit("abc")
        #expect(!model.isEmpty)
        model.clear()
        #expect(model.isEmpty)
        #expect(model.address == "")
        #expect(model.status == .idle)
    }

    /// The address screen at `typeSize`, in a window.
    private func host(_ model: WithdrawAddressEntryModel, _ typeSize: DynamicTypeSize) -> HostedWindow {
        HostedWindow(
            NavigationStack { WithdrawV2AddressScreen(model: model) }
                .environment(\.dynamicTypeSize, typeSize)
        )
    }

    /// The size `text` needs on one line in the field's button font.
    private func size(of text: String, _ typeSize: DynamicTypeSize) -> CGSize {
        UIHostingController(
            rootView: Text(text).font(.appTextSmall).fixedSize().environment(\.dynamicTypeSize, typeSize)
        ).sizeThatFits(in: CGSize(width: 1000, height: 1000))
    }

    @Test("The address field is 56 pt by default and grows with its text", arguments: [DynamicTypeSize.large, .accessibility5])
    func fieldGrows(typeSize: DynamicTypeSize) async throws {
        let model = make(checker: GatedChecker())
        model.edit("abc")
        model.fieldLostFocus()
        let status = try #require(model.statusText)
        let host = host(model, typeSize)
        defer { host.close() }
        try await waitUntil { host.element(status) != nil && host.element("Clear") != nil }

        let caption = try #require(host.element("Solana address")).accessibilityFrame
        let message = try #require(host.element(status)).accessibilityFrame
        let input = try #require(host.window.descendants(of: UITextField.self).first)
        let clear = try #require(host.element("Clear")).accessibilityFrame
        // The 8 pt above the field and the 10 pt under it are all that's between the two texts.
        let height = message.minY - caption.maxY - 18
        // At 56 pt the field leaves 6 pt above and below its 44 pt button; larger text keeps that.
        let needed = max(input.intrinsicContentSize.height, size(of: "Clear", typeSize).height, 44) + 12

        if typeSize == .large {
            #expect(abs(height - 56) <= 1, "\(height)")
        } else {
            #expect(needed > 56, "\(needed)")
            #expect(height >= needed - 0.5, "\(height) for \(needed)")
        }
        #expect(clear.minY >= caption.maxY && clear.maxY <= message.minY)
        #expect(clear.maxX <= host.window.bounds.maxX)
        #expect(host.element("Next") != nil)
    }

    @Test("Retry is 75 by 44 pt by default and grows to hold its word", arguments: [DynamicTypeSize.large, .accessibility5])
    func retryGrows(typeSize: DynamicTypeSize) async throws {
        let checker = GatedChecker()
        let model = make(checker: checker)
        model.paste(valid)
        try await waitUntil { checker.calls.count == 1 }
        checker.resolve(.failure(URLError(.timedOut)))
        try await waitUntil(model) { $0.status == .failed }
        let host = host(model, typeSize)
        defer { host.close() }
        try await waitUntil { host.element("Retry") != nil }

        let retry = try #require(host.element("Retry"))
        let frame = retry.accessibilityFrame
        let needed = size(of: "Retry", typeSize)
        if typeSize == .large {
            #expect(abs(frame.width - 75) <= 1 && abs(frame.height - 44) <= 1, "\(frame)")
        } else {
            #expect(needed.width > 75 && needed.height > 44, "\(needed)")
            #expect(frame.width >= needed.width - 1 && frame.height >= needed.height - 1, "\(frame) for \(needed)")
        }
        #expect(frame.maxX <= host.window.bounds.maxX)
        #expect(retry.accessibilityActivate())
        try await waitUntil { checker.calls.count == 2 }
        checker.resolve(.success(.valid))
        try await waitUntil(model) { $0.status == .valid }
    }

    @Test("B3: the wallet tray opens and OK dismisses it")
    func walletTray() {
        let model = make(checker: GatedChecker())
        model.showWalletTray()
        #expect(model.isShowingWalletTray)
        model.isShowingWalletTray = false
        #expect(model.address == "")
    }

    @Test("B5: a paste starts one check at once, without a focus change")
    func pasteChecksAtOnce() async throws {
        let checker = GatedChecker()
        let model = make(checker: checker)
        model.paste(valid)
        #expect(model.status == .checking)
        try await waitUntil { checker.calls.count == 1 }
        #expect(checker.calls == [PublicKey.usdc])

        // The field losing focus afterwards does not check the same address again.
        model.fieldLostFocus()
        checker.resolve(.success(.valid))
        try await waitUntil(model) { $0.status == .valid }
        await drain()
        #expect(checker.calls.count == 1)
    }

    @Test("B6: a typed address is checked only when the field loses focus")
    func typedChecksOnBlur() async throws {
        let checker = GatedChecker()
        let model = make(checker: checker)
        model.edit(valid)
        await drain()
        #expect(checker.calls.isEmpty)
        #expect(model.status == .idle)
        #expect(!model.canProceed)

        model.fieldLostFocus()
        try await waitUntil { checker.calls.count == 1 }
        #expect(!model.canProceed)
        checker.resolve(.success(.valid))
        try await waitUntil(model) { $0.status == .valid }
        #expect(model.canProceed)
    }

    @Test("B7: a check that returns under 300 ms never shows Checking address…")
    func fastCheckHidesIndicator() async throws {
        let checker = GatedChecker()
        let clock = SteppedClock()
        let model = make(checker: checker, clock: clock)
        model.paste(valid)
        try await waitUntil { checker.calls.count == 1 && clock.sleeperCount == 1 }
        clock.advance(by: .milliseconds(299))
        await drain()
        #expect(!model.showsCheckingIndicator)
        #expect(model.statusText == nil)

        checker.resolve(.success(.valid))
        try await waitUntil(model) { $0.status == .valid }
        clock.advance(by: .seconds(1))
        await drain()
        #expect(!model.showsCheckingIndicator)
        #expect(model.statusText == "Valid Solana address")
    }

    @Test("B7: a check that runs past 300 ms shows Checking address… until it returns")
    func slowCheckShowsIndicator() async throws {
        let checker = GatedChecker()
        let clock = SteppedClock()
        let model = make(checker: checker, clock: clock)
        model.paste(valid)
        try await waitUntil { checker.calls.count == 1 && clock.sleeperCount == 1 }
        clock.advance(by: .milliseconds(299))
        await drain()
        #expect(!model.showsCheckingIndicator)

        clock.advance(by: .milliseconds(1))
        try await waitUntil(model) { $0.showsCheckingIndicator }
        #expect(model.statusText == "Checking address…")
        #expect(!model.canProceed)

        checker.resolve(.success(.valid))
        try await waitUntil(model) { $0.status == .valid }
        #expect(!model.showsCheckingIndicator)
        #expect(model.statusText == "Valid Solana address")
    }

    @Test("B8/B9: a valid address enables Next and shows no fee text")
    func validAddress() async throws {
        let checker = GatedChecker()
        let model = make(checker: checker)
        model.paste(valid)
        try await waitUntil { checker.calls.count == 1 }
        checker.resolve(.success(.valid))
        try await waitUntil(model) { $0.status == .valid }
        #expect(model.statusText == "Valid Solana address")
        #expect(!model.showsErrorBorder)
        #expect(model.canProceed)
    }

    @Test("B10: an address the server refuses shows the invalid message and border")
    func refusedAddress() async throws {
        let checker = GatedChecker()
        let model = make(checker: checker)
        model.paste(valid)
        try await waitUntil { checker.calls.count == 1 }
        checker.resolve(.success(.invalid))
        try await waitUntil(model) { $0.status == .invalid }
        #expect(model.statusText == "That isn’t a valid Solana address. Check it and try again.")
        #expect(model.showsErrorBorder)
        #expect(!model.canProceed)
    }

    @Test("B10: text that isn't a Solana address is invalid without asking the server")
    func malformedAddress() async {
        let checker = GatedChecker()
        let model = make(checker: checker)
        model.paste("not-an-address")
        #expect(model.status == .invalid)
        #expect(model.showsErrorBorder)
        await drain()
        #expect(checker.calls.isEmpty)
    }

    @Test("B11: a token account shows the token-account message")
    func tokenAccount() async throws {
        let checker = GatedChecker()
        let model = make(checker: checker)
        model.paste(valid)
        try await waitUntil { checker.calls.count == 1 }
        checker.resolve(.success(.tokenAccount))
        try await waitUntil(model) { $0.status == .tokenAccount }
        #expect(model.statusText == "That’s a token account. Enter your wallet’s main address.")
        #expect(!model.canProceed)
    }

    @Test("B12: a failed check keeps the address, offers Retry, and Retry checks again")
    func failedCheckRetries() async throws {
        let checker = GatedChecker()
        let model = make(checker: checker)
        model.edit(valid)
        model.fieldLostFocus()
        try await waitUntil { checker.calls.count == 1 }
        checker.resolve(.failure(CheckFailed()))
        try await waitUntil(model) { $0.status == .failed }
        #expect(model.statusText == "Couldn’t check this address. Try again.")
        #expect(model.address == valid)
        #expect(!model.showsErrorBorder)
        #expect(!model.canProceed)

        model.retry()
        try await waitUntil { checker.calls.count == 2 }
        checker.resolve(.success(.valid))
        try await waitUntil(model) { $0.status == .valid }
        #expect(model.canProceed)
    }

    @Test("An edit during a check drops the stale result")
    func staleResultDropped() async throws {
        let checker = GatedChecker()
        let model = make(checker: checker)
        model.paste(valid)
        try await waitUntil { checker.calls.count == 1 }
        model.edit(other)
        checker.resolve(.success(.valid))
        await drain()
        #expect(model.status == .idle)
        #expect(!model.canProceed)
    }

    @Test("B14: Next on a valid address hands review the amount and address")
    func nextOpensReview() async throws {
        let checker = GatedChecker()
        var reviewed: [(Int64, PublicKey)] = []
        let model = make(amountMicros: 5_000_000, checker: checker) { reviewed.append(($0, $1)) }
        model.paste(" \(valid)\n")
        try await waitUntil { checker.calls.count == 1 }
        checker.resolve(.success(.valid))
        try await waitUntil(model) { $0.status == .valid }
        model.next()
        #expect(reviewed.count == 1)
        #expect(reviewed.first?.0 == 5_000_000)
        #expect(reviewed.first?.1 == PublicKey.usdc)
        #expect(!model.isShowingFeeTray)
    }

    @Test("B15: an amount the fee covers opens the fee tray in front of a valid address")
    func feeTray() async throws {
        let checker = GatedChecker()
        var reviewed = 0
        var changedAmount = 0
        let model = make(
            amountMicros: 500_000,
            checker: checker,
            onReview: { _, _ in reviewed += 1 },
            onChangeAmount: { changedAmount += 1 }
        )
        model.paste(valid)
        try await waitUntil { checker.calls.count == 1 }
        checker.resolve(.success(.valid))
        try await waitUntil(model) { $0.status == .valid }

        model.next()
        #expect(model.isShowingFeeTray)
        #expect(model.feeTrayMessage == "The $0.50 fee covers your entire $0.50 withdrawal. Enter a larger amount to continue.")
        #expect(reviewed == 0)

        model.cancelFeeTray()
        #expect(!model.isShowingFeeTray)
        #expect(changedAmount == 0)
        #expect(model.status == .valid)

        model.next()
        model.changeAmount()
        #expect(!model.isShowingFeeTray)
        #expect(changedAmount == 1)
        #expect(reviewed == 0)
    }

    @Test("The server's answer maps to a verdict, an unknown account reading as invalid")
    func verdictMapping() {
        func metadata(_ kind: DestinationMetadata.Kind, valid: Bool, initialize: Bool = false) -> DestinationMetadata {
            DestinationMetadata(
                kind: kind,
                destination: .usdc,
                mint: .usdc,
                isValid: valid,
                requiresInitialization: initialize,
                fee: .zero(mint: .usdc)
            )
        }
        #expect(WithdrawAddressVerdict(metadata(.owner, valid: true)) == .valid)
        #expect(WithdrawAddressVerdict(metadata(.owner, valid: true, initialize: true)) == .valid)
        #expect(WithdrawAddressVerdict(metadata(.owner, valid: false)) == .invalid)
        #expect(WithdrawAddressVerdict(metadata(.token, valid: true)) == .tokenAccount)
        #expect(WithdrawAddressVerdict(metadata(.unknown, valid: false)) == .invalid)
    }

    @Test("The address validator trims and rejects non-keys")
    func addressValidator() {
        let validator = SolanaAddressValidator()
        #expect(validator.validate("  \(valid)\n") == PublicKey.usdc)
        #expect(validator.validate("") == nil)
        #expect(validator.validate("0OIl") == nil)
        #expect(validator.validate("abc") == nil)
    }
}
}
