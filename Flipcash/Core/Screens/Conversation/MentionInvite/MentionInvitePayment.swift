//
//  MentionInvitePayment.swift
//  Flipcash
//

import Foundation
import FlipcashCore

/// How a paid tray's payment ended.
nonisolated enum MentionInvitePayResult: Equatable, Sendable {
    /// The payment landed.
    case paid
    /// Nothing was submitted: a check before the send stopped it and showed its own dialog.
    case declined
    /// The payment was submitted and refused with an answer, so nothing was charged.
    case refused
    /// The payment was submitted and no readable answer came back; it may have settled.
    case noAnswer
}

/// The start-chat payment a paid tray makes, and what its fee line shows.
protocol MentionInvitePaying: AnyObject {
    /// The amount the swipe pays, or nil while the fee isn't known.
    var amount: FiatAmount? { get }
    /// The balance the payment spends from.
    var selectedBalance: ExchangedBalance? { get }
    /// The balances the currency picker offers.
    var paymentOptions: [ExchangedBalance] { get }
    /// The mint whose deposit screen `Add More Cash` asked for; cleared by the reader.
    var depositMint: PublicKey? { get set }
    /// Spends from `balance` instead.
    func select(_ balance: ExchangedBalance)
    /// Warms the rate proof while the tray is read.
    func prewarm() async
    /// Pays the fee once.
    func pay() async -> MentionInvitePayResult
}

/// The paid tray's payment, made by the same view model `StartChattingSheet` pays through.
@Observable
final class SendAmountInvitePayment: MentionInvitePaying {

    @ObservationIgnored private let viewModel: SendAmountViewModel
    @ObservationIgnored private let recorder: RecordingDirectSender
    @ObservationIgnored private let fee: FiatAmount?

    /// Pays `recipient`'s start-chat `fee`, or the floor the view model resolves for them.
    init(sessionContainer: SessionContainer, recipient: TipRecipient, fee: FiatAmount?) {
        let recorder = RecordingDirectSender(wrapping: sessionContainer.session)
        let viewModel = SendAmountViewModel(
            sessionContainer: sessionContainer,
            target: .tip(recipient),
            sender: recorder
        )
        viewModel.shortfallSubtitle = "Add more cash to send this invite"
        // The tray shows its own failure states.
        viewModel.showsSendFailureDialog = false
        self.recorder = recorder
        self.viewModel = viewModel
        self.fee = fee
    }

    var amount: FiatAmount? { viewModel.displayedTipMinimum ?? fee }

    var selectedBalance: ExchangedBalance? { viewModel.selectedBalance }

    var paymentOptions: [ExchangedBalance] { viewModel.paymentOptions }

    var depositMint: PublicKey? {
        get { viewModel.depositMint }
        set { viewModel.depositMint = newValue }
    }

    func select(_ balance: ExchangedBalance) {
        viewModel.selectCurrencyAction(exchangedBalance: balance)
    }

    func prewarm() async {
        await viewModel.prewarmVerifiedRate()
    }

    func pay() async -> MentionInvitePayResult {
        guard let amount else { return .declined }
        recorder.reset()
        let outcome = await viewModel.submit(entered: amount.value)
        return Self.result(of: outcome, attempt: recorder.attempt)
    }

    /// Reads a submission's result: the view model's outcome alone can't tell a refusal from a
    /// payment that got no answer, so the recorded send decides.
    nonisolated static func result(of outcome: SendAmountViewModel.SendOutcome, attempt: RecordingDirectSender.Attempt) -> MentionInvitePayResult {
        switch outcome {
        case .success:
            return .paid
        case .recipientNotFound, .failed:
            switch attempt {
            case .none:
                return .declined
            case .succeeded:
                // The send landed but a later step failed: treated as charged.
                return .noAnswer
            case .threw(let error):
                return isRefusal(error) ? .refused : .noAnswer
            }
        }
    }

    /// Whether `error` provably charged nothing: a check before the intent left the device, or a
    /// refusal in the server's answer. Anything else may have settled.
    nonisolated private static func isRefusal(_ error: any Error) -> Bool {
        if let error = error as? Session.Error {
            switch error {
            case .verifiedStateStale, .vmMetadataMissing:
                return true
            case .cashLinkCreationFailed, .mintNotFound, .insufficientBalance, .missingSupply, .invalidAmount:
                return false
            }
        }
        switch MentionInvite.classify(submitError: error) {
        case .notCharged: return true
        case .unknown: return false
        }
    }
}

/// Passes sends through to `base`, recording whether one was attempted and how it ended.
final class RecordingDirectSender: DirectSending {

    /// The last send since ``reset()``.
    enum Attempt {
        case none
        case succeeded
        case threw(any Error)
    }

    private let base: any DirectSending

    private(set) var attempt: Attempt = .none

    init(wrapping base: any DirectSending) {
        self.base = base
    }

    /// Forgets the last send.
    func reset() {
        attempt = .none
    }

    func send(amount: ExchangedFiat, verifiedState: VerifiedState, to destination: PublicKey, chat: ChatPaymentMetadata?) async throws {
        do {
            try await base.send(amount: amount, verifiedState: verifiedState, to: destination, chat: chat)
            attempt = .succeeded
        } catch {
            attempt = .threw(error)
            throw error
        }
    }
}
