//
//  WithdrawAddressEntryModel.swift
//  Flipcash
//

import Foundation
import Observation
import FlipcashCore

/// What the server said about a Solana address as a USDC withdrawal destination.
nonisolated enum WithdrawAddressVerdict: Equatable, Sendable {
    /// A wallet's main address that can receive USDC, whether or not its USDC account exists yet.
    case valid
    /// An address the server refused.
    case invalid
    /// A token account rather than a wallet's main address.
    case tokenAccount
}

/// Asks the server about an address; throws when the check itself fails.
typealias WithdrawAddressChecker = @Sendable (PublicKey) async throws -> WithdrawAddressVerdict

nonisolated extension WithdrawAddressVerdict {

    /// The verdict `metadata` gives: a token account, a valid owner address, or invalid.
    init(_ metadata: DestinationMetadata) {
        switch metadata.kind {
        case .token:
            self = .tokenAccount
        case .owner:
            self = metadata.isValid ? .valid : .invalid
        case .unknown:
            self = .invalid
        }
    }

    /// The live checker: the server's check for a USDC destination, with its errors passed on.
    static func liveChecker(client: Client) -> WithdrawAddressChecker {
        { destination in
            let metadata = try await client.checkWithdrawalDestination(destination: destination, mint: .usdc)
            return WithdrawAddressVerdict(metadata)
        }
    }
}

/// The Withdraw v2 address screen: the field, when its address is checked, and where Next goes.
@MainActor
@Observable
final class WithdrawAddressEntryModel {

    /// Where the field's address stands.
    enum Status: Equatable {
        /// Empty, or edited since the last check.
        case idle
        /// The server is being asked.
        case checking
        /// The server accepted the address.
        case valid
        /// The address isn't a Solana address, or the server refused it.
        case invalid
        /// The address is a token account.
        case tokenAccount
        /// The check failed; the address may still be fine.
        case failed
    }

    /// How long a check runs before "Checking address…" shows.
    static let checkingIndicatorDelay: Duration = .milliseconds(300)

    /// The field's text.
    private(set) var address: String = ""

    /// Where the field's address stands.
    private(set) var status: Status = .idle

    /// Whether "Checking address…" shows: only once a check has run past ``checkingIndicatorDelay``.
    private(set) var showsCheckingIndicator = false

    /// Whether the "You’ll Need a Wallet" tray shows.
    var isShowingWalletTray = false

    /// Whether the "Enter a Larger Amount" tray shows.
    var isShowingFeeTray = false

    /// The amount being withdrawn, in display-currency micros.
    private(set) var amountMicros: Int64

    /// The balances and fee the amount was planned against.
    private(set) var funds: WithdrawEntryFunds

    @ObservationIgnored private let checker: WithdrawAddressChecker
    @ObservationIgnored private let clock: any Clock<Duration>
    @ObservationIgnored private let validator = SolanaAddressValidator()
    @ObservationIgnored private let onReview: (Int64, PublicKey) -> Void
    @ObservationIgnored private let onChangeAmount: () -> Void
    @ObservationIgnored private var checkedAddress: String?
    @ObservationIgnored private var generation = 0
    @ObservationIgnored private var checkTask: Task<Void, Never>?
    @ObservationIgnored private var indicatorTask: Task<Void, Never>?

    /// `onReview` receives the amount and the checked address; `onChangeAmount` returns to amount
    /// entry from the fee tray.
    init(
        amountMicros: Int64,
        funds: WithdrawEntryFunds,
        checker: @escaping WithdrawAddressChecker,
        clock: any Clock<Duration> = ContinuousClock(),
        onReview: @escaping (Int64, PublicKey) -> Void,
        onChangeAmount: @escaping () -> Void
    ) {
        self.amountMicros = amountMicros
        self.funds = funds
        self.checker = checker
        self.clock = clock
        self.onReview = onReview
        self.onChangeAmount = onChangeAmount
    }

    // MARK: - Derived -

    /// Whether the field is empty, which picks Paste over Clear.
    var isEmpty: Bool { address.isEmpty }

    /// Whether Next takes taps: only for an address the server accepted.
    var canProceed: Bool { status == .valid }

    /// Whether the field draws the error border.
    var showsErrorBorder: Bool {
        status == .invalid || status == .tokenAccount
    }

    /// The line under the field, or nil when none shows.
    var statusText: String? {
        switch status {
        case .idle:
            nil
        case .checking:
            showsCheckingIndicator ? "Checking address…" : nil
        case .valid:
            "Valid Solana address"
        case .invalid:
            "That isn’t a valid Solana address. Check it and try again."
        case .tokenAccount:
            "That’s a token account. Enter your wallet’s main address."
        case .failed:
            "Couldn’t check this address. Try again."
        }
    }

    /// The 2.10 tray's message for the amount and fee.
    var feeTrayMessage: String {
        Self.feeTrayMessage(fee: funds.feeText, amount: funds.text(micros: amountMicros))
    }

    /// The 2.10 tray's message for `fee` and `amount`, as shown on screen.
    static func feeTrayMessage(fee: String, amount: String) -> String {
        "The \(fee) fee covers your entire \(amount) withdrawal. Enter a larger amount to continue."
    }

    /// The address the server accepted, or nil while there is none.
    var checkedKey: PublicKey? {
        canProceed ? validator.validate(address) : nil
    }

    // MARK: - Field -

    /// A typed edit: forgets the last result until the field loses focus.
    func edit(_ text: String) {
        guard text != address else { return }
        address = text
        reset()
    }

    /// A paste: replaces the field and checks it at once.
    func paste(_ text: String) {
        address = text
        reset()
        check(force: false)
    }

    /// Clear: empties the field.
    func clear() {
        address = ""
        reset()
    }

    /// The field lost focus: checks a typed address.
    func fieldLostFocus() {
        check(force: false)
    }

    /// Retry: checks the same address again after a failed check.
    func retry() {
        check(force: true)
    }

    // MARK: - Navigation -

    /// Takes a changed amount or fresh funds, keeping the address and its check.
    func update(amountMicros: Int64, funds: WithdrawEntryFunds) {
        self.amountMicros = amountMicros
        self.funds = funds
    }

    /// Next: an amount the fee covers opens the fee tray; otherwise review gets the amount and address.
    func next() {
        guard let key = checkedKey else { return }
        if amountMicros <= funds.feeMicros {
            isShowingFeeTray = true
            return
        }
        onReview(amountMicros, key)
    }

    /// "I Don’t Have a Wallet".
    func showWalletTray() {
        isShowingWalletTray = true
    }

    /// The fee tray's "Change Amount": back to amount entry.
    func changeAmount() {
        isShowingFeeTray = false
        onChangeAmount()
    }

    /// The fee tray's "Cancel": back to the address screen.
    func cancelFeeTray() {
        isShowingFeeTray = false
    }

    // MARK: - Checking -

    private func reset() {
        generation += 1
        checkTask?.cancel()
        indicatorTask?.cancel()
        checkedAddress = nil
        showsCheckingIndicator = false
        status = .idle
    }

    /// Checks the field's address unless it was already checked; `force` checks it again.
    private func check(force: Bool) {
        let current = address
        guard !current.isEmpty else { return }
        guard force || checkedAddress != current else { return }

        generation += 1
        let run = generation
        checkTask?.cancel()
        indicatorTask?.cancel()
        checkedAddress = current
        showsCheckingIndicator = false

        guard let key = validator.validate(current) else {
            status = .invalid
            return
        }

        status = .checking
        let clock = self.clock
        indicatorTask = Task { [weak self] in
            do {
                try await clock.sleep(for: Self.checkingIndicatorDelay)
            } catch {
                return
            }
            guard let self, self.generation == run, self.status == .checking else { return }
            self.showsCheckingIndicator = true
        }
        let checker = self.checker
        checkTask = Task { [weak self] in
            let outcome: Status
            do {
                switch try await checker(key) {
                case .valid: outcome = .valid
                case .invalid: outcome = .invalid
                case .tokenAccount: outcome = .tokenAccount
                }
            } catch {
                logger.warning("Withdraw address check failed", metadata: ["error": "\(error)"])
                outcome = .failed
            }
            guard let self, self.generation == run else { return }
            self.indicatorTask?.cancel()
            self.showsCheckingIndicator = false
            self.status = outcome
        }
    }
}

private let logger = Logger(label: "flipcash.withdraw-address-entry")
