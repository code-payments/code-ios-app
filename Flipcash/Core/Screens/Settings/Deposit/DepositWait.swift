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
    }

    /// A deposit that landed but could not be restated for the bill. The screen offers a retry
    /// that restates it at a fresh rate.
    struct Unrestated: Equatable {
        /// What the sweep converted, in USDC micros.
        let usdcMicros: UInt64
        let currency: CurrencyCode
    }

    /// A landed deposit for the "You deposited" bill.
    struct Receipt: Identifiable, Equatable {
        let id = UUID()
        let amount: FiatAmount
    }

    /// The wait in progress, or `nil` when no deposit address was copied since the last bill.
    private(set) var armed: Armed?

    /// The landed deposit the bill could not restate, or `nil` when none is pending.
    private(set) var unrestated: Unrestated?

    /// The bill to show, or `nil` when none is due.
    private(set) var receipt: Receipt?

    /// Screens able to present the bill, in the order they appeared; the last one presents it.
    private var hosts: [UUID] = []

    nonisolated init() {}

    /// Starts waiting for a deposit, restated in `currency` at the wire rate `usdRate` once it lands.
    func arm(currency: CurrencyCode, usdRate: Double) {
        armed = Armed(currency: currency, usdRate: usdRate)
    }

    /// Records a sweep of `usdcQuarks`: shows the bill when a wait is armed, then ends the wait.
    /// When the deposit can't be restated, the wait ends with ``unrestated`` set so the screen can
    /// retry, never with the deposit dropped.
    func sweepLanded(usdcQuarks: UInt64) {
        guard let armed else { return }
        self.armed = nil
        // A deposit the bill couldn't restate yet and this sweep are one deposit to the payer.
        let (total, overflow) = (unrestated?.usdcMicros ?? 0).addingReportingOverflow(usdcQuarks)
        settle(usdcMicros: overflow ? usdcQuarks : total, currency: armed.currency, usdRate: armed.usdRate)
    }

    /// Restates the deposit ``unrestated`` holds at `usdRate`, a rate fetched just now. It shows the
    /// bill on success and leaves ``unrestated`` in place on failure.
    func retryRestatement(usdRate: Double) {
        guard let unrestated else { return }
        settle(usdcMicros: unrestated.usdcMicros, currency: unrestated.currency, usdRate: usdRate)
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
