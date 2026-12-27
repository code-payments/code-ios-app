//
//  WithdrawV2SubmitScreens.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

// MARK: - Trays -

extension WithdrawSubmissionModel.Tray {

    /// The tray's title, as drawn: 4.3c's apostrophe is curly and 4.3d's is straight.
    var title: String {
        switch self {
        case .stillProcessing: "Still Processing"
        case .failure(let route):
            switch route {
            case .rateUnavailable: "Rate Unavailable"
            case .balanceChanged: "Insufficient Balance"
            case .feeExceedsAmount: "Enter a Larger Amount"
            case .couldNotComplete, .swipeAgain, .feeChanged, .pendingElsewhere: "Couldn’t Complete Withdrawal"
            case .partiallyConverted: "Withdrawal Couldn't Be Sent"
            }
        }
    }

    /// The tray's message. `feeMessage` is 2.10's, given the fee that refused the withdrawal.
    func message(feeMessage: (String?) -> String) -> String {
        switch self {
        case .stillProcessing:
            "This is taking longer than usual. Your withdrawal will show in Recent Activity once it settles."
        case .failure(let route):
            switch route {
            case .rateUnavailable: "Couldn't get a fresh rate. Please try again."
            case .balanceChanged: "Your balance changed before this withdrawal could be sent."
            case .feeExceedsAmount(_, let feeText): feeMessage(feeText)
            case .couldNotComplete, .swipeAgain, .feeChanged, .pendingElsewhere: "Please try again."
            case .partiallyConverted:
                "Some currencies were converted to Dollars, and your money is safe in Flipcash. Review your updated balance to try again."
            }
        }
    }

    /// The tray's treatment: red for the 4.3 failures. 4.2 is a wait, and 2.10 looks as it does on the
    /// address step.
    var style: TrayStyle {
        switch self {
        case .stillProcessing: .standard
        case .failure(let route):
            switch route {
            case .feeExceedsAmount: .standard
            case .rateUnavailable, .balanceChanged, .couldNotComplete, .partiallyConverted, .swipeAgain, .feeChanged, .pendingElsewhere: .error
            }
        }
    }

    /// Whether the X, a drag or the scrim closes the tray. The 4.3 trays make the user choose.
    var isDismissable: Bool { self == .stillProcessing }
}

extension WithdrawSubmissionModel.Tray: TrayCloseButtonOption {
    /// 4.2 shows its X beside "Done".
    var showsCloseButton: Bool { self == .stillProcessing }
}

/// The one tray slot of the submission: 4.2, the 4.3 trays and 2.10. It sits over the whole stack,
/// so a tray follows the withdrawal whichever screen is on top.
private struct WithdrawSubmissionTray: ViewModifier {

    let submission: WithdrawSubmissionModel
    let feeMessage: (String?) -> String

    private var item: Binding<WithdrawSubmissionModel.Tray?> {
        Binding(get: { submission.tray }, set: { if $0 == nil { submission.trayClosed() } })
    }

    func body(content: Content) -> some View {
        content.tray(item: item, isDismissable: submission.tray?.isDismissable ?? true) { tray in
            Tray(
                title: tray.title,
                message: tray.message(feeMessage: feeMessage),
                style: tray.style,
                actions: actions(for: tray)
            )
        }
    }

    private func actions(for tray: WithdrawSubmissionModel.Tray) -> [TrayAction] {
        switch tray {
        case .stillProcessing:
            [
                done(role: .secondary),
                pending("Check Status", .checkStatus) { await submission.checkStatus() },
            ]
        case .failure(let route):
            switch route {
            case .rateUnavailable:
                [
                    TrayAction("Cancel", role: .secondary) { submission.cancel() },
                    pending("Try Again", .retry) { await submission.retry() },
                ]
            case .balanceChanged:
                [
                    TrayAction("Cancel", role: .secondary) { submission.done() },
                    pending("Change Amount", .changeAmount) { await submission.changeAmount() },
                ]
            case .feeExceedsAmount(onlyDone: true, _):
                [done(role: .primary)]
            case .feeExceedsAmount(onlyDone: false, _):
                [
                    TrayAction("Cancel", role: .secondary) { submission.cancel() },
                    pending("Change Amount", .changeAmount) { await submission.changeAmount() },
                ]
            case .couldNotComplete, .swipeAgain, .feeChanged, .pendingElsewhere:
                [
                    done(role: .secondary),
                    pending("Try Again", .retry) { await submission.retry() },
                ]
            case .partiallyConverted:
                [
                    done(role: .secondary),
                    pending("Review Again", .retry) { await submission.retry() },
                ]
            }
        }
    }

    private func done(role: TrayAction.Role) -> TrayAction {
        TrayAction("Done", role: role) { submission.done() }
    }

    /// The button that fetches: it loads while `action` runs.
    private func pending(
        _ title: String,
        _ action: WithdrawSubmissionModel.PendingAction,
        perform: @escaping @MainActor () async -> Void
    ) -> TrayAction {
        TrayAction(title, state: submission.pendingAction == action ? .loading : .normal) {
            Task { await perform() }
        }
    }
}

extension View {
    /// Shows `submission`'s trays over this view.
    func withdrawSubmissionTray(_ submission: WithdrawSubmissionModel, feeMessage: @escaping (String?) -> String) -> some View {
        modifier(WithdrawSubmissionTray(submission: submission, feeMessage: feeMessage))
    }
}

// MARK: - Receipt -

/// Withdraw v2 receipt (4.4): what was sent and where. The check and its haptic already played on
/// Review, so nothing plays here.
struct WithdrawV2ReceiptScreen: View {

    let receipt: WithdrawReceipt
    let onDone: () -> Void

    var body: some View {
        Background(color: .backgroundMain) {
            VStack(spacing: 0) {
                VStack(spacing: 12) {
                    Text("Withdrawal Sent")
                        .font(.appTextLarge)
                        .foregroundStyle(Color.textMain)
                        .accessibilityAddTraits(.isHeader)
                        .accessibilityIdentifier("withdraw-receipt-title")
                    Text(WithdrawReviewModel.usdcText(receipt.usdcMicros))
                        .font(.appDisplayMedium)
                        .foregroundStyle(Color.textMain)
                        .monospacedDigit()
                        .minimumScaleFactor(0.5)
                        .lineLimit(1)
                        .accessibilityIdentifier("withdraw-receipt-amount")
                    Text("Sent on Solana to \(Self.shortened(receipt.destination))")
                        .font(.appTextSmall)
                        .foregroundStyle(Color.textSecondary)
                        .accessibilityLabel("Sent on Solana to \(receipt.destination)")
                        .accessibilityIdentifier("withdraw-receipt-destination")
                }
                .multilineTextAlignment(.center)
                .frame(maxWidth: .infinity, maxHeight: .infinity)

                Button("Done", action: onDone)
                    .buttonStyle(.filled)
                    .accessibilityIdentifier("withdraw-receipt-done")
            }
            .padding(.horizontal, 20)
            .bottomEdgePadding()
        }
        .navigationBarBackButtonHidden(true)
        .toolbarTitleDisplayMode(.inline)
    }

    /// The first five and last four characters: "83udh…vMJD".
    static func shortened(_ address: String) -> String {
        "\(address.prefix(5))…\(address.suffix(4))"
    }
}

// MARK: - Live flow -

/// Also gives a restored navigation entry a way back if its cover cannot appear.
struct WithdrawV2LoadingScreen: View {
    let onExit: @MainActor () -> Void

    var body: some View {
        Background(color: .backgroundMain) {
            LoadingView(color: .textMain)
        }
        .toolbar {
            ToolbarItem(placement: .topBarTrailing) {
                CloseButton(action: onExit)
            }
        }
    }
}

/// Withdraw v2 on the signed-in account, as Money's Withdraw opens it.
struct WithdrawV2Screen: View {

    let onExit: @MainActor () -> Void

    @Environment(Container.self) private var container
    @Environment(SessionContainer.self) private var sessionContainer
    @State private var opening: WithdrawV2OpeningModel?

    var body: some View {
        Group {
            if let flow = opening?.flow {
                WithdrawV2EntryFlow(model: flow)
            } else {
                NavigationStack {
                    WithdrawV2LoadingScreen(onExit: onExit)
                }
                .tray(isPresented: .constant(opening?.isUnavailable == true), isDismissable: false) {
                    Tray(
                        title: WithdrawSubmissionModel.Tray.failure(.rateUnavailable).title,
                        message: WithdrawSubmissionModel.Tray.failure(.rateUnavailable).message(feeMessage: { _ in "" }),
                        style: WithdrawSubmissionModel.Tray.failure(.rateUnavailable).style,
                        actions: [
                            TrayAction("Cancel", role: .secondary, action: onExit),
                            TrayAction("Try Again") { Task { await opening?.open() } },
                        ]
                    )
                }
            }
        }
        .task {
            guard opening == nil else { return }
            let session = sessionContainer.session
            let model = WithdrawV2OpeningModel(
                session: session,
                ratesController: sessionContainer.ratesController,
                checker: WithdrawAddressVerdict.liveChecker(client: container.client),
                calls: session.withdrawCalls,
                coordinator: session.withdrawal,
                onExit: onExit
            )
            opening = model
            await model.open()
        }
    }
}

/// Builds the live flow once the balance, the rate and the flat fee are known. While conversions
/// are paused the flow only ever sees the account's Dollars.
@MainActor
@Observable
final class WithdrawV2OpeningModel {

    private(set) var flow: WithdrawV2FlowModel?
    /// Whether the last attempt couldn't price the balance.
    private(set) var isUnavailable = false

    @ObservationIgnored private let makeFlow: @MainActor (WithdrawEntryFunds) -> WithdrawV2FlowModel
    @ObservationIgnored private let load: @MainActor () async throws -> WithdrawEntryFunds
    @ObservationIgnored private let stored: @MainActor () -> WithdrawEntryFunds?

    init(
        session: Session,
        ratesController: RatesController,
        checker: @escaping WithdrawAddressChecker,
        calls: (any WithdrawSessionCalls)? = nil,
        coordinator: WithdrawSubmissionCoordinator,
        onExit: @escaping @MainActor () -> Void
    ) {
        let conversions = (calls ?? session).withdrawConversions
        let refresh = WithdrawQuoteRefresh.live(session: session, ratesController: ratesController, calls: calls)
        load = refresh.load
        stored = {
            WithdrawEntryFunds.current(session: session, ratesController: ratesController)?.spendable(under: conversions)
        }
        makeFlow = { funds in
            WithdrawV2FlowModel(
                funds: funds,
                checker: checker,
                refresh: refresh,
                submission: WithdrawSubmissionModel(coordinator: coordinator),
                onExit: onExit
            )
        }
    }

    /// Opens amount entry on the stored balance, or on a fetched one when the rate or the fee isn't
    /// known yet. Review fetches its own either way.
    func open() async {
        guard flow == nil else { return }
        isUnavailable = false
        if let funds = stored() {
            flow = makeFlow(funds)
            return
        }
        do {
            let funds = try await load()
            guard flow == nil, !Task.isCancelled else { return }
            flow = makeFlow(funds)
        } catch {
            guard !Task.isCancelled else { return }
            isUnavailable = true
        }
    }
}
