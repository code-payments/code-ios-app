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

    /// The currency the bill restates the deposit in, at the rate the deposit screen used.
    struct Armed: Equatable {
        let currency: CurrencyCode
        let usdRate: Decimal
    }

    /// A landed deposit for the "You deposited" bill.
    struct Receipt: Identifiable, Equatable {
        let id = UUID()
        let amount: FiatAmount
    }

    /// The wait in progress, or `nil` when no deposit address was copied since the last bill.
    private(set) var armed: Armed?

    /// The bill to show, or `nil` when none is due.
    private(set) var receipt: Receipt?

    /// Screens able to present the bill, in the order they appeared; the last one presents it.
    private var hosts: [UUID] = []

    nonisolated init() {}

    /// Starts waiting for a deposit, restated in `currency` at `usdRate` once it lands.
    func arm(currency: CurrencyCode, usdRate: Decimal) {
        armed = Armed(currency: currency, usdRate: usdRate)
    }

    /// Records a sweep of `usdcQuarks`: shows the bill when a wait is armed, then ends the wait.
    func sweepLanded(usdcQuarks: UInt64) {
        guard let armed else { return }
        guard let micros = Int64(exactly: usdcQuarks),
              let minor = UsdcDepositSuggestion.depositedMinor(
                usdcMicros: micros,
                usdRate: armed.usdRate,
                currency: armed.currency
              ) else {
            logger.warning("Deposit could not be restated for the bill", metadata: [
                "quarks": "\(usdcQuarks)",
                "currency": "\(armed.currency)",
            ])
            self.armed = nil
            return
        }

        let scale = pow(Decimal(10), armed.currency.maximumFractionDigits)
        receipt = Receipt(amount: FiatAmount(value: Decimal(minor) / scale, currency: armed.currency))
        self.armed = nil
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
