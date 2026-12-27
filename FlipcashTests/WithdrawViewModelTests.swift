//
//  WithdrawViewModelTests.swift
//  FlipcashTests
//
//  Created by Raul Riera on 2026-02-27.
//

import Foundation
import Testing
import FlipcashCore
@testable import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("WithdrawViewModel")
struct WithdrawViewModelTests {

    @Test("Bonded mint below the fee gates the amount-entry screen")
    func isBelowMinimumWithdraw_bondedMint_belowFee_isTrue() throws {
        // Fee comes from userFlags (1_000_000 quarks = $1.00)
        let viewModel = WithdrawViewModelTestHelpers.createViewModel(withdrawalFeeQuarks: 1_000_000)
        viewModel.setBalance(WithdrawViewModelTestHelpers.createBondedBalance())
        viewModel.enteredAmount = "0.50"
        viewModel.destinationMetadata = WithdrawViewModelTestHelpers.createDestinationMetadata()

        #expect(viewModel.isBelowMinimumWithdraw == true)
    }

    @Test("The bonded fee rounds in the display currency before adding one unit for the minimum", arguments: [
        (CurrencyCode.usd, 1.0, "0.50", "0.51"),
        (.cad, 1.36, "0.68", "0.69"),
        (.jpy, 158.6, "79", "80"),
        (.jpy, 159.4, "80", "81"),
        (.jpy, 157, "79", "80"),
    ] as [(CurrencyCode, Decimal, String, String)])
    func bondedMinimum(currency: CurrencyCode, fx: Decimal, fee: String, minimum: String) throws {
        let model = WithdrawViewModelTestHelpers.createViewModel(
            balanceCurrency: currency, rates: [Rate(fx: fx, currency: currency)], withdrawalFeeQuarks: 500_000
        )
        model.setBalance(WithdrawViewModelTestHelpers.createBondedBalance())
        model.enteredAmount = fee
        let displayed = try #require(model.displayFee)
        #expect(displayed.currency == currency)
        #expect(displayed.value == Decimal(string: fee))
        let floor = try #require(model.minimumWithdrawAmount)
        #expect(floor.currency == currency)
        #expect(floor.value == Decimal(string: minimum))
        #expect(model.isBelowMinimumWithdraw)
        model.enteredAmount = minimum
        #expect(!model.isBelowMinimumWithdraw)
    }

    @Test("Withdrawable tokens exclude the fee at the same bonding curve supply")
    func bondedWithdrawableAmount() throws {
        let model = WithdrawViewModelTestHelpers.createViewModel(withdrawalFeeQuarks: 500_000)
        model.setBalance(WithdrawViewModelTestHelpers.createBondedBalance(quarks: 2_000 * 10_000_000_000))
        model.enteredAmount = "0.50"
        let fee = try #require(model.enteredFiat).onChainAmount
        #expect(fee.quarks > 0)
        model.enteredAmount = "5.00"
        let gross = try #require(model.enteredFiat).onChainAmount
        let net = try #require(model.withdrawableAmount).onChainAmount
        #expect(net.mint == .jeffy)
        #expect(net.quarks + fee.quarks == gross.quarks)
    }

    // MARK: - canProceedToAddress

    @Test("Over-balance bonded entry disables Next via canProceedToAddress")
    func canProceedToAddress_overBalanceBonded_isFalse() throws {
        let (viewModel, balance) = try makeBondedSetup()
        let balanceValue = balance.exchangedFiat.nativeAmount.value

        viewModel.enteredAmount = "\(balanceValue * 100)"

        // enteredFiat stays non-nil so EnterAmountView's isExceedingLimit can
        // flip the subtitle red.
        #expect(viewModel.enteredFiat != nil)
        #expect(viewModel.canProceedToAddress == false)
    }

    @Test("Below-fee entry keeps Next enabled for sameMint (bonded) kind")
    func canProceedToAddress_bondedBelowFee_isTrue() throws {
        let (viewModel, _) = try makeBondedSetup(withdrawalFeeQuarks: 500_000)
        viewModel.enteredAmount = "0.10" // below the $0.50 fee priced via curve

        #expect(viewModel.canProceedToAddress == true)
    }

    @Test("A below-fee token withdrawal shows the dialog without advancing")
    func amountEnteredAction_belowFee_showsTooSmallDialog() throws {
        let (viewModel, _) = try makeBondedSetup(withdrawalFeeQuarks: 500_000)
        viewModel.pushSubstep = { _ in Issue.record("Advanced below the fee") }
        viewModel.enteredAmount = "0.10"
        viewModel.amountEnteredAction()
        #expect(viewModel.dialogItem?.title == "Withdrawal Amount Too Small")
        #expect(viewModel.withdrawableAmount == nil)
    }

    @Test("A funded token withdrawal pushes the address screen")
    func amountEnteredAction_aboveFee_pushesAddressScreen() throws {
        let (viewModel, balance) = try makeBondedSetup()
        var pushed: [WithdrawNavigationPath] = []
        viewModel.pushSubstep = { pushed.append($0) }
        viewModel.enteredAmount = "\(balance.exchangedFiat.nativeAmount.value / 10)"
        viewModel.amountEnteredAction()
        #expect(viewModel.dialogItem == nil)
        #expect(pushed == [.enterAddress])
    }

    @Test("At-or-below balance leaves canProceedToAddress enabled")
    func canProceedToAddress_withinBalanceBonded_isTrue() throws {
        let (viewModel, balance) = try makeBondedSetup()
        let balanceValue = balance.exchangedFiat.nativeAmount.value

        viewModel.enteredAmount = "\(balanceValue / 10)"

        #expect(viewModel.canProceedToAddress == true)
    }

    // MARK: - canCompleteWithdrawal

    @Test("canCompleteWithdrawal accepts every kind for sameMint when isValid=true",
          arguments: [DestinationMetadata.Kind.owner, .token, .unknown])
    func canCompleteWithdrawal_sameMint_permissiveForValidKinds(kind: DestinationMetadata.Kind) throws {
        let (viewModel, balance) = try makeBondedSetup()
        viewModel.enteredAmount = "\(balance.exchangedFiat.nativeAmount.value / 10)"
        viewModel.enteredAddress = "11111111111111111111111111111111"
        viewModel.destinationMetadata = WithdrawViewModelTestHelpers.createDestinationMetadata(kind: kind, isValid: true)

        #expect(viewModel.canCompleteWithdrawal == true)
    }

    @Test("canCompleteWithdrawal is false without a destination")
    func canCompleteWithdrawal_noDestination_returnsFalse() {
        let viewModel = WithdrawViewModelTestHelpers.createViewModel()
        viewModel.setBalance(WithdrawViewModelTestHelpers.createBondedBalance())
        viewModel.enteredAmount = "5.00"

        #expect(viewModel.canCompleteWithdrawal == false)
    }

    @Test("canCompleteWithdrawal is true when all required fields are valid")
    func canCompleteWithdrawal_allValid_returnsTrue() throws {
        let (viewModel, balance) = try makeBondedSetup()
        viewModel.enteredAmount = "\(balance.exchangedFiat.nativeAmount.value / 10)"
        viewModel.enteredAddress = "11111111111111111111111111111111"
        viewModel.destinationMetadata = WithdrawViewModelTestHelpers.createDestinationMetadata()

        #expect(viewModel.canCompleteWithdrawal == true)
    }

    // MARK: - Helpers

    /// Builds a `WithdrawViewModel` backed by an in-memory session whose
    /// `session.balance(for:)` is populated, so `maxWithdrawLimit` returns a
    /// real cap rather than zero.
    private func makeBondedSetup(withdrawalFeeQuarks: UInt64 = 0) throws -> (WithdrawViewModel, ExchangedBalance) {
        let mint: PublicKey = .jeffy
        let container = try SessionContainer.makeTest(holdings: [
            SessionContainer.Holding(
                mint: .makeLaunchpad(
                    address: mint,
                    supplyFromBonding: 1_000_000 * 10_000_000_000
                ),
                quarks: 10 * 10_000_000_000
            ),
        ])
        if withdrawalFeeQuarks > 0 {
            container.session.userFlags = UserFlags(
                isRegistered: true,
                isStaff: false,
                onrampProviders: [],
                preferredOnrampProvider: .unknown,
                minBuildNumber: 0,
                billExchangeDataTimeout: nil,
                newCurrencyPurchaseAmount: .zero(mint: .usdf),
                newCurrencyFeeAmount: .zero(mint: .usdf),
                newCurrencyV2PurchaseAmount: .zero(mint: .usdf),
                newCurrencyV2FeeAmount: .zero(mint: .usdf),
                withdrawalFeeAmount: TokenAmount(quarks: withdrawalFeeQuarks, mint: .usdf),
                minimumHolderValue: .zero(mint: .usdf),
                usernameMinBalance: .zero(mint: .usdf),
                enablePhoneNumberSend: false,
                requireCoinbaseEmailVerification: false,
                preferredOnrampUsdcLiquidityPool: .unknown,
                tipPresets: [],
                messageEditWindow: nil,
                messageDeleteWindow: nil
            )
        }
        let stored = try #require(container.session.balance(for: mint))
        let rate = container.ratesController.rateForBalanceCurrency()
        let balance = ExchangedBalance(
            stored: stored,
            exchangedFiat: stored.computeExchangedValue(with: rate)
        )
        let viewModel = WithdrawViewModel(
            container: .mock,
            sessionContainer: container
        )
        viewModel.setBalance(balance)
        return (viewModel, balance)
    }

    @Test("selectCurrency selects a bonded balance")
    func selectCurrency_bondedBalance_setsBalance() {
        let viewModel = WithdrawViewModelTestHelpers.createViewModel()
        let balance = WithdrawViewModelTestHelpers.createBondedBalance(mint: .jeffy)

        viewModel.selectCurrency(balance)

        #expect(viewModel.balance == balance)
    }

    @Test("A stale picker selection cannot start a same-mint withdrawal of Dollars", arguments: [PublicKey.usdf, .usdc])
    func dollarSelectionRefused(mint: PublicKey) {
        let model = WithdrawViewModelTestHelpers.createViewModel()
        model.pushSubstep = { _ in Issue.record("Advanced the old flow for Dollars") }
        model.selectCurrency(WithdrawViewModelTestHelpers.createExchangedBalance(mint: mint))
        #expect(model.balance == nil)
    }

    @Test("selectCurrency pushes .enterAmount substep for non-USDF balance")
    func selectCurrency_bondedBalance_pushesEnterAmountSubstep() {
        var pushed: [WithdrawNavigationPath] = []
        let viewModel = WithdrawViewModelTestHelpers.createViewModel()
        viewModel.pushSubstep = { pushed.append($0) }

        let balance = WithdrawViewModelTestHelpers.createBondedBalance(mint: .jeffy)
        viewModel.selectCurrency(balance)

        #expect(pushed == [.enterAmount])
    }

    @Test("Preselecting a token sets its balance without pushing")
    func preselection() {
        let model = WithdrawViewModelTestHelpers.createViewModel()
        model.pushSubstep = { _ in Issue.record("Pushed on preselection") }
        let balance = WithdrawViewModelTestHelpers.createBondedBalance()
        model.setBalance(balance)
        #expect(model.balance == balance)
    }

    @Test("prepareSubmission (sameMint bonded) computes quarks from PINNED rate AND pinned supply")
    func prepareSubmission_sameMint_usesPinnedRateAndSupply() async throws {
        let pinnedSupply: UInt64 = 1_000_000 * 10_000_000_000
        let liveSupply: UInt64 = 1_500_000 * 10_000_000_000

        let sessionContainer = SessionContainer.mock
        sessionContainer.ratesController.configureTestRates(
            balanceCurrency: .cad,
            rates: [Rate(fx: 1.37, currency: .cad)]
        )
        await sessionContainer.ratesController.verifiedProtoService.saveRates([
            .freshRate(currencyCode: "CAD", rate: 1.35)
        ])
        await sessionContainer.ratesController.verifiedProtoService.saveReserveStates([
            .freshReserve(mint: .jeffy, supplyFromBonding: pinnedSupply)
        ])

        let bonded = WithdrawViewModelTestHelpers.createBondedBalance(
            mint: .jeffy,
            supplyFromBonding: liveSupply
        )
        let viewModel = WithdrawViewModel(container: .mock, sessionContainer: sessionContainer)
        viewModel.setBalance(bonded)
        viewModel.enteredAmount = "1"

        let submission = try #require(await viewModel.prepareSubmission())

        // Submitted ExchangedFiat must carry the pinned rate, not the live cache.
        #expect(submission.amount.currencyRate.fx == Decimal(1.35))

        // VerifiedState carried into session.withdraw must be the pinned proof —
        // pinned supply, not the live balance's supply.
        #expect(submission.pinnedState.exchangeRate == 1.35)
        #expect(submission.pinnedState.supplyFromBonding == pinnedSupply)
    }

}

// MARK: - WithdrawViewModel summary helpers

@MainActor
@Suite("WithdrawViewModel summary helpers")
struct WithdrawViewModelSummaryHelpersTests {

    @Test("A token summary keeps its amount, net and receive value without metadata", arguments: [false, true])
    func summaryCard(hasMetadata: Bool) {
        let model = WithdrawViewModelTestHelpers.createViewModel(
            balanceCurrency: .cad,
            rates: [Rate(fx: 1.4, currency: .cad)],
            withdrawalFeeQuarks: 500_000
        )
        model.setBalance(WithdrawViewModelTestHelpers.createBondedBalance())
        model.enteredAmount = "1"
        if hasMetadata {
            model.destinationMetadata = WithdrawViewModelTestHelpers.createDestinationMetadata()
        }
        #expect(model.enteredFiat != nil)
        #expect(model.displayNet != nil)
        #expect(model.youReceiveDisplayValue != nil)
    }

    @Test("youReceiveDisplayValue: bonded returns post-fee on-chain token amount, rounded to 2 fraction digits")
    func youReceiveDisplayValue_bonded_returnsTokenCount() throws {
        let bonded = WithdrawViewModelTestHelpers.createBondedBalance()
        let viewModel = WithdrawViewModelTestHelpers.createViewModel()
        viewModel.setBalance(bonded)
        viewModel.enteredAmount = "10.00"
        viewModel.destinationMetadata = WithdrawViewModelTestHelpers.createDestinationMetadata()

        let value = try #require(viewModel.youReceiveDisplayValue)
        let withdrawable = try #require(viewModel.withdrawableAmount)
        #expect(value == withdrawable.onChainAmount.decimalValue
            .formatted(.number.precision(.fractionLength(2))))
    }

    @Test("destinationLogoURL: sameMint returns the source balance's imageURL")
    func destinationLogoURL_sameMint_matchesBalanceImageURL() {
        let bonded = WithdrawViewModelTestHelpers.createBondedBalance()
        let viewModel = WithdrawViewModelTestHelpers.createViewModel()
        viewModel.setBalance(bonded)

        #expect(viewModel.destinationLogoURL == bonded.stored.imageURL)
    }

    @Test("amountSubtitle returns balanceWithLimit when within bounds")
    func amountSubtitle_withinBounds_returnsBalanceWithLimit() {
        let viewModel = WithdrawViewModelTestHelpers.createViewModel()
        viewModel.setBalance(WithdrawViewModelTestHelpers.createBondedBalance())
        viewModel.enteredAmount = "5.00"
        viewModel.destinationMetadata = WithdrawViewModelTestHelpers.createDestinationMetadata()

        switch viewModel.amountSubtitle {
        case .balanceWithLimit:
            break
        case .singleTransactionLimit, .error, .hidden:
            Issue.record("Expected .balanceWithLimit subtitle for valid amount")
        }
    }

    @Test("amountSubtitle returns 'Minimum withdrawal' error copy when entered amount is at or below the fee")
    func amountSubtitle_belowFee_returnsMinimumWithdrawalErrorCopy() {
        let viewModel = WithdrawViewModelTestHelpers.createViewModel(withdrawalFeeQuarks: 500_000) // $0.50
        viewModel.setBalance(WithdrawViewModelTestHelpers.createBondedBalance())
        viewModel.enteredAmount = "0.10"
        viewModel.destinationMetadata = WithdrawViewModelTestHelpers.createDestinationMetadata()

        switch viewModel.amountSubtitle {
        case .error(let copy):
            #expect(copy.contains("Minimum withdrawal"))
            #expect(copy == "Minimum withdrawal \(viewModel.minimumWithdrawAmount?.formatted() ?? "")")
        case .balanceWithLimit, .singleTransactionLimit, .hidden:
            Issue.record("Expected .error subtitle for amount below fee")
        }
    }
}
