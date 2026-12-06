//
//  DepositWait.swift
//  Flipcash
//

import Foundation
import Observation
import FlipcashCore

private let logger = Logger(label: "flipcash.deposit-wait")

/// A USDC deposit the user is waiting on, from the first copy of the deposit address until the
/// sweep converts it, and the "You deposited" bill it then shows once.
@MainActor
@Observable
final class DepositWait {

    /// The currency the bill restates the deposit in, at the wire rate the deposit screen used.
    struct Armed: Equatable {
        let currency: CurrencyCode
        let usdRate: Double
        /// The owner whose deposit address was copied; another owner's sweep is not this wait's.
        let owner: PublicKey
        /// When this wait began. A sweep that started earlier read funds the payer had not been
        /// told to send for this request, so it can't consume the wait. Copying again keeps the
        /// first moment, so a sweep already in flight still counts.
        let since: ContinuousClock.Instant
    }

    /// A deposit that landed but could not be restated for the bill. The screen offers a retry
    /// that restates it at a fresh rate.
    struct Unrestated: Equatable {
        /// What the sweep converted, in USDC micros.
        let usdcMicros: UInt64
        let currency: CurrencyCode
    }

    /// A swept deposit whose Dollars the balance has not shown yet. The bill waits for the credit
    /// so Put in Wallet followed by Pay sees the new balance.
    struct PendingCredit: Equatable {
        /// What the sweeps converted, in USDC micros.
        let usdcMicros: UInt64
        let currency: CurrencyCode
        let usdRate: Double
        /// The owner's Dollars quarks before the first sweep; a balance above it is the credit.
        let dollarsBefore: UInt64
        let owner: PublicKey
        /// The ``Armed/since`` of the wait this deposit came from.
        let since: ContinuousClock.Instant
    }

    /// A landed deposit for the "You deposited" bill.
    struct Receipt: Identifiable, Equatable {
        let id = UUID()
        let amount: FiatAmount
    }

    /// The wait in progress, or `nil` when no deposit address was copied since the last bill.
    private(set) var armed: Armed?

    /// The swept deposit waiting for its credit, or `nil` when none is.
    private(set) var pendingCredit: PendingCredit?

    /// The landed deposit the bill could not restate, or `nil` when none is pending.
    private(set) var unrestated: Unrestated?

    /// True while a retry fetches its rate and restates ``unrestated``.
    private(set) var isRetrying = false

    /// The bill to show, or `nil` when none is due.
    private(set) var receipt: Receipt?

    /// Screens able to present the bill, in the order they appeared; the last one presents it.
    private var hosts: [UUID] = []

    nonisolated init() {}

    /// Starts waiting for `owner`'s deposit, restated in `currency` at the wire rate `usdRate` once
    /// it lands. Arming again replaces the currency and rate and keeps the moment the wait began.
    /// Copying while `owner`'s swept deposit waits for its credit restates that deposit's bill at
    /// the new currency and rate instead.
    func arm(currency: CurrencyCode, usdRate: Double, owner: PublicKey, at now: ContinuousClock.Instant = .now) {
        if let pendingCredit, pendingCredit.owner == owner {
            self.pendingCredit = PendingCredit(
                usdcMicros: pendingCredit.usdcMicros,
                currency: currency,
                usdRate: usdRate,
                dollarsBefore: pendingCredit.dollarsBefore,
                owner: owner,
                since: pendingCredit.since
            )
            return
        }
        let since = armed.flatMap { $0.owner == owner ? $0.since : nil } ?? now
        armed = Armed(currency: currency, usdRate: usdRate, owner: owner, since: since)
    }

    /// Arms the wait for `owner` at the rate `readRate` returns, for a copy that reads its rate
    /// first. A wait already running when the copy began that finished during the read is left
    /// alone, so a landed deposit is never armed again. Returns the rate read.
    @discardableResult
    func arm(
        owner: PublicKey,
        readRate: () async -> (currency: CurrencyCode, usdRate: Double)
    ) async -> (currency: CurrencyCode, usdRate: Double) {
        let wasWaiting = armed != nil || pendingCredit != nil
        let rate = await readRate()
        if !wasWaiting || armed != nil || pendingCredit != nil {
            arm(currency: rate.currency, usdRate: rate.usdRate, owner: owner)
        }
        return rate
    }

    /// Records a finished sweep. It counts only for the owner that armed the wait, and only when it
    /// started after the wait began; a sweep that was already reading the account then carried an
    /// earlier deposit. A counted sweep becomes ``pendingCredit``, and the bill waits for
    /// ``balanceObserved(owner:dollarsQuarks:)``. Sweeps that finish while a credit is pending join
    /// it, so every transfer one wait covers is one bill for their sum.
    func sweepLanded(_ report: UsdcSweepOperation.Report) {
        let currency: CurrencyCode
        let usdRate: Double
        let since: ContinuousClock.Instant
        if let armed {
            guard armed.owner == report.owner, report.startedAt >= armed.since else { return }
            (currency, usdRate, since) = (armed.currency, armed.usdRate, armed.since)
        } else if let pendingCredit {
            guard pendingCredit.owner == report.owner, report.startedAt >= pendingCredit.since else { return }
            (currency, usdRate, since) = (pendingCredit.currency, pendingCredit.usdRate, pendingCredit.since)
        } else {
            return
        }
        armed = nil
        // Sweeps ahead of one credit are one deposit to the payer, and the first one's balance
        // is the baseline the credit rises above.
        let (total, overflow) = (pendingCredit?.usdcMicros ?? 0).addingReportingOverflow(report.quarks)
        pendingCredit = PendingCredit(
            usdcMicros: overflow ? report.quarks : total,
            currency: currency,
            usdRate: usdRate,
            dollarsBefore: pendingCredit?.dollarsBefore ?? report.dollarsBefore,
            owner: report.owner,
            since: since
        )
    }

    /// Takes `owner`'s Dollars balance read after a refresh. A balance that rose above the one
    /// before the sweep by at least every pending sweep's amount is the credit: it ends the wait
    /// with one bill for the swept total. Nothing of `owner`'s is armed by then: the sweep cleared the
    /// arm and a copy since restated the pending credit instead. A smaller rise is a credit still on
    /// its way and shows nothing yet. When the deposit can't be restated, the wait ends with
    /// ``unrestated`` set so the screen can retry, never with the deposit dropped.
    func balanceObserved(owner: PublicKey, dollarsQuarks: UInt64) {
        guard let pendingCredit, pendingCredit.owner == owner,
              dollarsQuarks > pendingCredit.dollarsBefore,
              dollarsQuarks - pendingCredit.dollarsBefore >= pendingCredit.usdcMicros else { return }
        self.pendingCredit = nil
        // A deposit the bill couldn't restate yet and this one are one deposit to the payer.
        let (total, overflow) = (unrestated?.usdcMicros ?? 0).addingReportingOverflow(pendingCredit.usdcMicros)
        settle(
            usdcMicros: overflow ? pendingCredit.usdcMicros : total,
            currency: pendingCredit.currency,
            usdRate: pendingCredit.usdRate
        )
    }

    /// Restates the deposit ``unrestated`` holds at the rate `fetchRate` returns, or at USD 1:1 when
    /// it returns none the quote could use. It shows the bill on success and leaves ``unrestated``
    /// in place on failure, for another try. A retry while one is running does nothing.
    func retryRestatement(fetchRate: () async -> Double?) async {
        guard unrestated != nil, !isRetrying else { return }
        isRetrying = true
        defer { isRetrying = false }
        let wireRate = await fetchRate()
        // A credit observed during the fetch may have settled it already.
        guard let unrestated else { return }
        let bill = MoneyDepositBill.rate(display: unrestated.currency, wireRate: wireRate)
        settle(usdcMicros: unrestated.usdcMicros, currency: bill.currency, usdRate: bill.usdRate)
    }

    private func settle(usdcMicros: UInt64, currency: CurrencyCode, usdRate: Double) {
        guard let micros = Int64(exactly: usdcMicros),
              let minor = UsdcDepositSuggestion.depositedMinor(usdcMicros: micros, usdRate: usdRate, currency: currency) else {
            logger.warning("Deposit could not be restated for the bill", metadata: [
                "micros": "\(usdcMicros)",
                "currency": "\(currency)",
            ])
            unrestated = Unrestated(usdcMicros: usdcMicros, currency: currency)
            return
        }
        let scale = pow(Decimal(10), currency.maximumFractionDigits)
        receipt = Receipt(amount: FiatAmount(value: Decimal(minor) / scale, currency: currency))
        unrestated = nil
    }

    /// Clears the bill: Put in Wallet.
    func putInWallet() {
        receipt = nil
    }

    // MARK: - Hosts -

    /// Adds a screen able to present the bill; the newest one presents it.
    func addHost(_ id: UUID) {
        hosts.removeAll { $0 == id }
        hosts.append(id)
    }

    /// Removes a screen that left the hierarchy.
    func removeHost(_ id: UUID) {
        hosts.removeAll { $0 == id }
    }

    /// Whether `id` is the screen in front, the one that presents the bill.
    func isFrontHost(_ id: UUID) -> Bool {
        hosts.last == id
    }
}
