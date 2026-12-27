//
//  WithdrawFlowRoot.swift
//  Flipcash
//
//  Created by Raul Riera on 2026-05-13.
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// Resolves pushed withdrawals, including a Dollars destination already on a restored stack.
struct WithdrawFlowRoot: View {

    @Environment(Container.self) private var container
    @Environment(SessionContainer.self) private var sessionContainer

    let preselectedMint: PublicKey?
    let onComplete: () -> Void

    var body: some View {
        if MoneyWithdraw.handles(preselectedMint) {
            RestoredDollarWithdrawal(sessionContainer: sessionContainer)
        } else {
            WithdrawFlowRootContent(
                preselectedMint: preselectedMint,
                container: container,
                sessionContainer: sessionContainer,
                onComplete: onComplete
            )
        }
    }
}

/// A saved push owns just the presentation. Remove that one push when entry is refused or ends.
private struct RestoredDollarWithdrawal: View {
    @Environment(\.dismiss) private var dismiss
    @State private var withdrawal: WithdrawPresentation
    @State private var attempted = false

    init(sessionContainer: SessionContainer) {
        _withdrawal = State(initialValue: WithdrawPresentation(sessionContainer))
    }

    var body: some View {
        WithdrawV2LoadingScreen(onExit: close)
            .navigationBarBackButtonHidden()
            .withdrawPresentation(withdrawal, followsWithdrawal: false, onDismiss: { dismiss() })
            .onAppear {
                guard !attempted else { return }
                attempted = true
                if !withdrawal.open() { dismiss() }
            }
    }

    private func close() {
        withdrawal.close()
        dismiss()
    }
}

private struct WithdrawFlowRootContent: View {

    @Environment(AppRouter.self) private var router
    @State private var viewModel: WithdrawViewModel

    private let initialPath: WithdrawNavigationPath
    private let onComplete: () -> Void

    init(
        preselectedMint: PublicKey?,
        container: Container,
        sessionContainer: SessionContainer,
        onComplete: @escaping () -> Void
    ) {
        let vm = WithdrawViewModel(container: container, sessionContainer: sessionContainer)

        if let mint = preselectedMint, let stored = sessionContainer.session.balance(for: mint) {
            let rate = sessionContainer.ratesController.rateForBalanceCurrency()
            vm.setBalance(stored.exchanged(with: rate))
            initialPath = .enterAmount
        } else {
            initialPath = .picker
        }

        self._viewModel = State(wrappedValue: vm)
        self.onComplete = onComplete
    }

    var body: some View {
        WithdrawSubstepDestination(path: initialPath, viewModel: viewModel)
            .withdrawSubstepDestinations(viewModel: viewModel)
            .onAppear {
                viewModel.pushSubstep = { step in
                    router.pushAny(step)
                }
                viewModel.onComplete = onComplete
            }
    }
}

/// Presentation state local to the opener. The account owns the withdrawal and its kept record.
@MainActor
@Observable
final class WithdrawPresentation {
    private let session: Session
    private let ratesController: RatesController
    private let addMoneyTap = AddMoneyTap()

    /// Whether the flow covers the opening page.
    var isPresented: Bool {
        get { session.withdrawalPresenter === self }
        set {
            if newValue {
                session.withdrawalPresenter = self
            } else if isPresented {
                session.withdrawalPresenter = nil
            }
        }
    }

    /// A pushed Dollars page may be the only observer, or it may cover a mounted Money page.
    func appeared() {
        let id = ObjectIdentifier(self)
        if !session.withdrawalPages.contains(id) { session.withdrawalPages.append(id) }
    }

    func disappeared() {
        session.withdrawalPages.removeAll { $0 == ObjectIdentifier(self) }
    }

    var followsWithdrawal: Bool {
        session.withdrawalPages.last == ObjectIdentifier(self)
            && session.withdrawalPresenter == nil
            && session.withdrawal.blocksRepeat
    }

    func followWithdrawal() async {
        while followsWithdrawal, !Task.isCancelled {
            await session.withdrawal.reconcile()
            try? await Task.sleep(for: .seconds(10))
        }
    }

    /// The fee explanation, while visible.
    var belowFeeTray: WithdrawAmountEntryModel.BelowFeeTrayCopy?
    /// Whether to open Add Money once the fee tray is gone.
    var addsMoneyAfterTray = false

    init(_ container: SessionContainer) {
        session = container.session
        ratesController = container.ratesController
    }

    /// The current decision, checked again after the More sheet has dismissed.
    var action: MoneyWithdraw {
        guard !session.isLoggedOut, session.withdrawalPresenter == nil, !session.withdrawal.blocksRepeat else { return .disabled }
        return MoneyWithdraw(session: session, ratesController: ratesController, conversions: session.withdrawCalls.withdrawConversions)
    }

    /// Returns whether the tap opened the flow or its fee tray.
    @discardableResult
    func open() -> Bool {
        switch action {
        case .disabled:
            return false
        case .belowFee(let feeText):
            belowFeeTray = WithdrawAmountEntryModel.belowFeeTray(feeText: feeText)
        case .amount:
            isPresented = true
        }
        return true
    }

    /// Leaves the presenting page and its navigation path intact.
    func close() {
        isPresented = false
    }

    /// Waits for onramp eligibility before routing a tap from Money or the fee tray.
    func addMoney(on router: AppRouter) {
        Task {
            await addMoneyTap.tap(
                settle: { await session.settleOnrampEligibility() },
                onrampOffered: { session.hasCoinbaseOnramp },
                route: { $0.perform(on: router) }
            )
        }
    }
}

extension View {
    /// Presents the same fee tray and full-screen withdrawal from each opening page.
    func withdrawPresentation(
        _ entry: WithdrawPresentation,
        followsWithdrawal: Bool = true,
        onDismiss: @escaping () -> Void = {}
    ) -> some View {
        modifier(WithdrawPresenter(entry: entry, followsWithdrawal: followsWithdrawal, onDismiss: onDismiss))
    }
}

private struct WithdrawPresenter: ViewModifier {
    @Environment(AppRouter.self) private var router
    @Environment(HistoryController.self) private var historyController
    @Bindable var entry: WithdrawPresentation
    let followsWithdrawal: Bool
    let onDismiss: () -> Void

    func body(content: Content) -> some View {
        // Registration can change the task ID before the first task runs. Only start a read
        // from the task that owns the page, so SwiftUI doesn't cancel it mid-request.
        let follow = followsWithdrawal && entry.followsWithdrawal
        content
            .onAppear { if followsWithdrawal { entry.appeared() } }
            .onDisappear { if followsWithdrawal { entry.disappeared() } }
            .task(id: follow) {
                if follow { await entry.followWithdrawal() }
            }
            .tray(item: $entry.belowFeeTray, onDismiss: trayDismissed) { copy in
                Tray(
                    title: copy.title,
                    message: copy.message,
                    actions: [
                        TrayAction(copy.secondary, role: .secondary) { entry.belowFeeTray = nil },
                        TrayAction(copy.primary) {
                            entry.addsMoneyAfterTray = true
                            entry.belowFeeTray = nil
                        },
                    ]
                )
            }
            .fullScreenCover(isPresented: $entry.isPresented, onDismiss: {
                entry.close()
                historyController.sync()
                onDismiss()
            }) {
                WithdrawV2Screen(onExit: entry.close)
            }
    }

    private func trayDismissed() {
        onDismiss()
        guard entry.addsMoneyAfterTray else { return }
        entry.addsMoneyAfterTray = false
        entry.addMoney(on: router)
    }
}
