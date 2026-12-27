//
//  WithdrawViewModel.swift
//  Code
//
//  Created by Dima Bart on 2025-05-15.
//

import SwiftUI
import FlipcashCore
import FlipcashUI

@Observable
class WithdrawViewModel {
    /// Pushes a sub-step onto the parent NavigationStack. Wired by
    /// `WithdrawFlowRoot.onAppear` to call `router.pushAny(_:)`.
    @ObservationIgnored var pushSubstep: (WithdrawNavigationPath) -> Void = { _ in }

    var withdrawButtonState: ButtonState = .normal
    private(set) var balance: ExchangedBalance?

    var enteredAmount: String = ""
    var enteredAddress: String = "" {
        didSet {
            if enteredDestination != nil {
                fetchDestinationMetadata()
            }
        }
    }

    var destinationMetadata: DestinationMetadata?
    var dialogItem: DialogItem?
    var enteredDestination: PublicKey? {
        try? PublicKey(base58: enteredAddress)
    }

    var enteredFiat: ExchangedFiat? {
        computeAmount(using: ratesController.rateForBalanceCurrency(), pinnedSupplyQuarks: nil)
    }

    /// Fee in the user's currency for the summary's "Less fee" line. Rounded
    /// half-up to currency precision so the implied fee on the amount screen
    /// (`minimumWithdrawAmount = displayFee + smallestUnit`) matches the
    /// summary verbatim — no rounding drift between the two screens.
    var displayFee: FiatAmount? {
        guard let enteredFiat, let fee = resolvedFee else { return nil }
        return fee.usd.converting(to: enteredFiat.currencyRate).roundedToSmallestUnit()
    }

    /// Net in the user's currency, derived as `entered − displayFee` so the
    /// three summary lines (Withdrawal amount, Less fee, Net amount) form a
    /// closed identity. Falls back to `entered` when there's no fee.
    var displayNet: FiatAmount? {
        guard let enteredFiat else { return nil }
        let entered = enteredFiat.nativeAmount
        guard let fee = displayFee else { return entered }
        return entered - fee
    }

    /// Smallest amount that yields at least one displayable unit of net after
    /// the fee. `displayFee + smallest_displayable_unit` in the user's currency.
    /// Display and the `isBelowMinimumWithdraw` gate use the same number by
    /// construction.
    var minimumWithdrawAmount: FiatAmount? {
        guard let displayFee else { return nil }
        let precision = displayFee.currency.maximumFractionDigits
        let smallestUnit = Decimal(sign: .plus, exponent: -precision, significand: 1)
        return FiatAmount(value: displayFee.value + smallestUnit, currency: displayFee.currency)
    }

    /// Compares the raw entered Decimal against `minimumWithdrawAmount`.
    var isBelowMinimumWithdraw: Bool {
        guard let minimum = minimumWithdrawAmount else { return false }
        guard let entered = amountValidator.validate(enteredAmount) else { return false }
        return entered < minimum.value
    }

    var withdrawableAmount: ExchangedFiat? {
        guard let enteredFiat else { return nil }
        guard let fee = resolvedFee, fee.onChain.quarks > 0 else {
            return enteredFiat
        }
        // subtractingFee would underflow TokenAmount; nil signals overflow.
        guard fee.onChain <= enteredFiat.onChainAmount else { return nil }
        return enteredFiat.subtractingFee(fee.onChain)
    }

    /// A bonded withdrawal pays the fee in tokens at the curve's USD valuation.
    private var resolvedFee: (onChain: TokenAmount, usd: FiatAmount)? {
        guard let exchangedFee else { return nil }
        return (onChain: exchangedFee.onChainAmount, usd: exchangedFee.usdfValue)
    }

    /// Gate for the Enter-Amount screen's Next button. Disables when the
    /// entered amount exceeds the displayed balance cap (so `EnterAmountView`
    /// turns the subtitle red). Below-fee entries keep the button enabled so
    /// `amountEnteredAction` can surface the dialog explaining the floor.
    var canProceedToAddress: Bool {
        guard enteredFiat != nil else { return false }
        return EnterAmountCalculator.isWithinDisplayLimit(
            enteredAmount: enteredAmount,
            max: maxWithdrawLimit.nativeAmount
        )
    }

    var canCompleteWithdrawal: Bool {
        guard
            balance != nil,
            let enteredFiat,
            enteredDestination != nil,
            let destinationMetadata,
            destinationMetadata.isValid
        else {
            return false
        }
        switch session.hasSufficientFunds(for: enteredFiat) {
        case .sufficient:   return true
        case .insufficient: return false
        }
    }

    /// Post-fee on-chain token quantity in the destination mint, formatted to
    /// exactly two fraction digits for display (e.g. 297_902_148_685 Jeffy quarks → "29.79"). Used for both the
    /// summary's "Amount in <name>" row and the big "You Receive" box. The
    /// wire amount comes from `withdrawableAmount.onChainAmount.quarks` and
    /// is unaffected by this rounding.
    var youReceiveDisplayValue: String? {
        withdrawableAmount?.onChainAmount.decimalValue
            .formatted(.number.precision(.fractionLength(2)))
    }

    /// Logo for the token the destination receives.
    var destinationLogoURL: URL? { balance?.stored.imageURL }

    /// Subtitle for the amount-entry screen. "Minimum withdrawal $X.XX" when
    /// the entered amount is at or below the fee, hinting at the floor without
    /// disabling Next — the gating dialog fires from `amountEnteredAction`.
    /// Otherwise the "Enter up to $Y.YY" balance-with-limit copy.
    var amountSubtitle: EnterAmountView.Subtitle {
        if isBelowMinimumWithdraw, let minimum = minimumWithdrawAmount {
            return .error("Minimum withdrawal \(minimum.formatted())")
        }
        return .balanceWithLimit(maxWithdrawLimit)
    }

    var maxWithdrawLimit: ExchangedFiat {
        let rate = ratesController.rateForBalanceCurrency()
        let zero = ExchangedFiat.compute(
            onChainAmount: .zero(mint: .usdf),
            rate: rate,
            supplyQuarks: nil
        )

        guard let mint = balance?.stored.mint else {
            return zero
        }

        guard let balance = session.balance(for: mint) else {
            return zero
        }

        return balance.computeExchangedValue(with: rate)
    }

    private var exchangedFee: ExchangedFiat? {
        guard let enteredFiat = enteredFiat else {
            return nil
        }

        guard let balance else {
            return nil
        }

        guard let supplyQuarks = balance.stored.supplyFromBonding else {
            return nil
        }

        let withdrawalFee = session.userFlags?.withdrawalFeeAmount ?? .zero(mint: .usdf)
        guard withdrawalFee.quarks > 0 else { return nil }

        // Fee is charged in USDF, so use oneToOne
        return ExchangedFiat.compute(
            fromEntered: FiatAmount(value: withdrawalFee.decimalValue, currency: Rate.oneToOne.currency),
            rate: .oneToOne,
            mint: enteredFiat.mint,
            supplyQuarks: supplyQuarks,
            balance: balance.stored.usdf
        )
    }

    /// Set by `WithdrawScreen` from `@Environment(\.dismiss)` once the view
    /// is on screen. Invoked by the success dialog to unwind the entire flow.
    @ObservationIgnored var onComplete: () -> Void = {}
    @ObservationIgnored private let client: Client
    @ObservationIgnored private let session: Session
    @ObservationIgnored private let amountValidator = AmountValidator()
    @ObservationIgnored private let ratesController: RatesController

    // MARK: - Init -

    init(container: Container, sessionContainer: SessionContainer) {
        self.client          = container.client
        self.session         = sessionContainer.session
        self.ratesController = sessionContainer.ratesController
    }

    // MARK: - Metadata -

    private func fetchDestinationMetadata() {
        guard let enteredDestination else {
            return
        }

        guard let mint = balance?.stored.mint else {
            return
        }

        Task {
            destinationMetadata = await client.fetchDestinationMetadata(destination: enteredDestination, mint: mint)
        }
    }

    /// Resolves the pin for the selected balance's mint and computes the
    /// submission amount against it — one fetch for both.
    func prepareSubmission() async -> (amount: ExchangedFiat, pinnedState: VerifiedState)? {
        guard let mint = balance?.stored.mint else { return nil }
        let currency = ratesController.balanceCurrency
        guard let pin = await ratesController.currentPinnedState(for: currency, mint: mint) else {
            return nil
        }
        guard let amount = computeAmount(using: pin.rate, pinnedSupplyQuarks: pin.supplyFromBonding) else {
            return nil
        }
        return (amount, pin)
    }

    /// Translates `enteredAmount` to an `ExchangedFiat` clamped to the on-chain
    /// balance. The clamp absorbs display-rounding overshoot (`.halfUp`
    /// formatter, `scaleUpInt` HALF_UP) so the submitted quarks can never
    /// exceed `balance.stored.quarks`.
    ///
    /// - Parameter pinnedSupplyQuarks: pass `nil` for the display preview
    ///   (falls back to live balance supply) and the pinned proof's supply
    ///   for submission.
    private func computeAmount(using rate: Rate, pinnedSupplyQuarks: UInt64?) -> ExchangedFiat? {
        guard !enteredAmount.isEmpty else {
            return nil
        }

        guard let balance else {
            return nil
        }

        guard let amount = amountValidator.validate(enteredAmount) else {
            return nil
        }

        let mint = balance.stored.mint
        guard let supplyQuarks = pinnedSupplyQuarks ?? balance.stored.supplyFromBonding else {
            return nil
        }

        return ExchangedFiat.compute(
            fromEntered: FiatAmount(value: amount, currency: rate.currency),
            rate: rate,
            mint: mint,
            supplyQuarks: supplyQuarks,
            balance: balance.stored.usdf,
            tokenBalanceQuarks: balance.stored.quarks
        )
    }

    // MARK: - Actions -

    /// A stale picker selection must never route either Dollar mint through the legacy flow.
    func selectCurrency(_ balance: ExchangedBalance) {
        guard setBalance(balance) else { return }
        enteredAmount = ""
        enteredAddress = ""
        destinationMetadata = nil
        withdrawButtonState = .normal
        pushSubstep(.enterAmount)
    }

    /// Preselects a same-mint withdrawal.
    @discardableResult
    func setBalance(_ balance: ExchangedBalance) -> Bool {
        guard !MoneyWithdraw.handles(balance.stored.mint) else { return false }
        self.balance = balance
        return true
    }

    func amountEnteredAction() {
        if isBelowMinimumWithdraw {
            showWithdrawalTooSmallError()
            return
        }

        guard let exchangedFiat = enteredFiat else {
            return
        }

        let result = session.hasSufficientFunds(for: exchangedFiat)

        switch result {
        case .sufficient:
            pushEnterAddressScreen()

        case .insufficient:
            showInsufficientBalanceError()
        }
    }

    func addressEnteredAction() {
        pushConfirmationScreen()
    }

    func completeWithdrawalAction() {
        dialogItem = .alert(
            title: "Are You Sure?",
            subtitle: "Withdrawals are irreversible and cannot be undone once initiated"
        ) {
            .destructive("Yes, Withdraw") { [weak self] in
                self?.completeWithdrawal()
            };
            .cancel()
        }
    }

    private func completeWithdrawal() {
        guard let destinationMetadata else { return }

        withdrawButtonState = .loading
        Task {
            guard let (amountToWithdraw, verifiedState) = await prepareSubmission() else {
                withdrawButtonState = .normal
                dialogItem = .error(title: "Rate Unavailable", subtitle: "Couldn't get a fresh rate. Please try again.")
                return
            }

            do {
                try await session.withdraw(
                    exchangedFiat: amountToWithdraw,
                    verifiedState: verifiedState,
                    fee: exchangedFee?.onChainAmount ?? .zero(mint: .usdf),
                    to: destinationMetadata
                )
                withdrawButtonState = .success
                await PaymentSuccess.release { showSuccessfulWithdrawalDialog() }

            } catch Session.Error.verifiedStateStale {
                withdrawButtonState = .normal
                dialogItem = .error(title: "Rate Unavailable", subtitle: "Couldn't get a fresh rate. Please try again.")
            } catch IntentWithdrawError.feeExceedsAmount {
                withdrawButtonState = .normal
                showBalanceBelowFeeError()
            } catch {
                withdrawButtonState = .normal
                dialogItem = .error(title: "Something Went Wrong", subtitle: "Please try again later")
            }
        }
    }

    func pasteFromClipboardAction() {
        guard
            let string = UIPasteboard.general.string,
            let address = try? PublicKey(base58: string)
        else {
            return
        }

        enteredAddress = address.base58
    }

    // MARK: - Navigation -

    private func pushEnterAddressScreen() {
        pushSubstep(.enterAddress)
    }

    private func pushConfirmationScreen() {
        pushSubstep(.confirmation)
    }

    // MARK: - Dialogs -

    private func showSuccessfulWithdrawalDialog() {
        dialogItem = .success(
            title: "Withdrawal Successful",
            subtitle: "Your withdrawal has been processed. It may take a few minutes for your funds to show up in your destination wallet."
        ) {
            .okay(kind: .standard) { [weak self] in
                self?.onComplete()
            }
        }
    }

    private func showInsufficientBalanceError() {
        dialogItem = .error(
            title: "Insufficient Balance",
            subtitle: "Please enter a lower amount and try again"
        )
    }

    private func showWithdrawalTooSmallError() {
        dialogItem = .error(
            title: "Withdrawal Amount Too Small",
            subtitle: "Your withdrawal amount is too small to cover the fee. Please try a different amount"
        ) {
            .okay(kind: .standard)
        }
    }

    /// Shown when the submission-time amount is below the fee — typically when
    /// balance < fee, so no entered amount can succeed. Unwinds the flow on OK.
    private func showBalanceBelowFeeError() {
        dialogItem = .error(
            title: "Withdrawal Amount Too Small",
            subtitle: "Your balance is below the withdrawal fee."
        ) {
            .okay(kind: .standard) { [weak self] in
                self?.onComplete()
            }
        }
    }
}

enum WithdrawNavigationPath {
    case picker
    case enterAmount
    case enterAddress
    case confirmation
}
