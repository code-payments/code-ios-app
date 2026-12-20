//
//  SendAmountScreen.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// Thrown to reset the SwipeControl knob without its success checkmark when a
/// send doesn't complete (errors stay put; not-found has already popped).
private struct SendDismissed: Error {}

/// Thin environment-reading wrapper that hands the session container to
/// ``SendAmountScreenContent``, whose `init` seeds the `@State` view model
/// synchronously from the contact being paid.
struct SendAmountScreen: View {

    @Environment(SessionContainer.self) private var sessionContainer

    let target: SendTarget

    var body: some View {
        SendAmountScreenContent(sessionContainer: sessionContainer, target: target)
    }
}

private struct SendAmountScreenContent: View {

    @Environment(Session.self) private var session
    @Environment(RatesController.self) private var ratesController
    @Environment(AppRouter.self) private var router

    @State private var viewModel: SendAmountViewModel
    @State private var isShowingTokenSelection: Bool = false
    @State private var didSucceed: Bool = false

    // MARK: - Init -

    init(
        sessionContainer: SessionContainer,
        target: SendTarget
    ) {
        _viewModel = State(initialValue: SendAmountViewModel(
            sessionContainer: sessionContainer,
            target: target
        ))
    }

    // MARK: - Body -

    /// The tip floor when one applies, otherwise what's left to spend. Only the
    /// payment that opens a tip DM carries a floor here — it states its minimum
    /// up front and reports a breach through a dialog on submit, so the hint
    /// never reddens on that path. Both hold still once a send commits.
    private var hint: EnterAmountHeader.Hint {
        if let minimum = viewModel.displayedTipMinimum {
            .caption("\(minimum.formatted()) minimum")
        } else {
            .available(viewModel.displayedAvailable)
        }
    }

    var body: some View {
        Background(color: .backgroundMain) {
            EnterAmountView(
                mode: .currency,
                enteredAmount: $viewModel.enteredAmount,
                subtitle: .balanceWithLimit(viewModel.displayedAvailable),
                actionEnabled: { _ in viewModel.canSend },
                header: AnyView(EnterAmountHeader(
                    enteredAmount: $viewModel.enteredAmount,
                    hint: hint
                ))
            ) {
                SwipeControl(text: viewModel.swipeLabel) {
                    // Taken at the swipe, while this sheet is on top: the user may close it while the
                    // send runs and reopen one for the same person, which a late result must leave up.
                    let presentation = router.topPresentation(of: .sendAmount(viewModel.target))
                    switch await viewModel.sendAction() {
                    case .success:
                        didSucceed = true
                    case .recipientNotFound, .unconfirmed:
                        if let presentation { router.dismissSheet(presentation) }
                        throw SendDismissed()
                    case .failed:
                        throw SendDismissed()
                    }
                }
            }
            .foregroundStyle(.textMain)
            .padding(20)
        }
        .ignoresSafeArea(.keyboard)
        // Warm the verified rate proof while the amount is being typed, so the
        // swipe doesn't stall on a cold cache. This used to happen behind the
        // tipcard, which no longer composes anything — the wait belongs to
        // whichever screen the user is reading, and that is this one.
        .task { await viewModel.prewarmVerifiedRate() }
        .navigationTitle("")
        .toolbar {
            ToolbarItem(placement: .principal) {
                TokenSelectorButton(
                    selectedBalance: viewModel.selectedBalance,
                    action: { isShowingTokenSelection = true }
                )
                .id(viewModel.selectedBalance?.stored.mint)
            }
        }
        .onChange(of: viewModel.depositMint) { _, mint in
            guard let mint else { return }
            viewModel.depositMint = nil
            // Adding cash is a Wallet flow, so cross-stack to its Currency Info
            // (which auto-presents Buy) rather than burying it in the Send sheet —
            // `navigate` also keeps Buy from stacking a third level deep.
            router.navigate(to: .currencyInfoForDeposit(mint))
        }
        // Hold the success checkmark briefly, then dismiss back to the chat.
        // Tied to the view via `.task` so a dismissal during the hold cancels
        // the dismiss instead of firing it on a screen that's already gone.
        .task(id: didSucceed) {
            guard didSucceed else { return }
            await PaymentSuccess.release { router.dismissSheet() }
        }
        .sheet(isPresented: $isShowingTokenSelection) {
            let options = viewModel.paymentOptions
            CurrencyPickerSheet(
                options: options,
                selectedMint: viewModel.selectedBalance?.stored.mint ?? .usdf,
                onSelect: { mint in
                    if let balance = options.first(where: { $0.stored.mint == mint }) {
                        viewModel.selectCurrencyAction(exchangedBalance: balance)
                    }
                    isShowingTokenSelection = false
                }
            )
        }
    }
}

