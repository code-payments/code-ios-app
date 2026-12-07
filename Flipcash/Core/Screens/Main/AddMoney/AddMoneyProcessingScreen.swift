//
//  AddMoneyProcessingScreen.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

/// Blocking settlement screen for the Add Money flow.
struct AddMoneyProcessingScreen: View {
    @State private var viewModel: AddMoneyProcessingViewModel
    @EnvironmentObject private var client: Client
    @Environment(Session.self) private var session
    @Environment(PushController.self) private var pushController
    @Environment(AccessKeyBackupCoordinator.self) private var accessKeyBackup
    @Environment(\.dismissParentContainer) private var dismissParentContainer

    private let input: AddMoneyProcessingInput

    init(input: AddMoneyProcessingInput) {
        self.input = input
        _viewModel = State(wrappedValue: AddMoneyProcessingViewModel(input: input))
    }

    var body: some View {
        Background(color: .backgroundMain) {
            VStack(spacing: 30) {
                Spacer()

                SwapStatusIcon(displayState: viewModel.displayState)
                    .padding(24)

                VStack(spacing: 12) {
                    Text(viewModel.title)
                        .font(.appTextLarge)
                        .foregroundStyle(Color.textMain)

                    Text(viewModel.subtitle)
                        .font(.appTextSmall)
                        .foregroundStyle(Color.textSecondary)
                        .multilineTextAlignment(.center)
                }
                .padding(.horizontal, 40)

                Spacer()

                if viewModel.isFinished {
                    Button(viewModel.actionTitle) {
                        dismissParentContainer()
                    }
                    .buttonStyle(.filled)
                    .padding([.horizontal, .top], 20)
                    .bottomEdgePadding()
                } else if accessKeyBackup.allowsAddMoneyPushAsk {
                    Button {
                        Task {
                            if pushController.authorizationStatus == .denied {
                                URL.openSettings()
                            } else {
                                _ = try? await PushController.authorizeAndRegister()
                                await pushController.refreshAuthorizationStatus()
                            }
                        }
                    } label: {
                        if pushController.authorizationStatus == .authorized {
                            HStack(spacing: 10) {
                                Image.asset(.checkmark)
                                    .renderingMode(.template)
                                Text("We'll Notify You")
                            }
                        } else {
                            Text("Notify Me When Complete")
                        }
                    }
                    .buttonStyle(.filled)
                    .disabled(pushController.authorizationStatus == .authorized)
                    .padding([.horizontal, .top], 20)
                    .bottomEdgePadding()
                }
            }
        }
        .navigationTitle(viewModel.navigationTitle)
        .toolbarTitleDisplayMode(.inline)
        .navigationBarBackButtonHidden(true)
        .interactiveDismissDisabled(true)
        .holdsAccessKeyBackupPrompt()
        .task {
            // `expectedAtLeast` stays nil so a slightly-short Coinbase
            // delivery still sweeps.
            let sweeper = UsdcSweepOperation(
                accountFetcher: client,
                swapper: client,
                ownerKeyPair: session.ownerKeyPair,
                timer: session.addMoneyTimer,
                // Only `sweepUntilConverted` runs here, and it reads no Dollars baseline.
                dollarsBalance: { nil },
                onSweepCompleted: { _ in }
            )

            await viewModel.run(settlement: session, timer: session.addMoneyTimer) {
                await sweeper.sweepUntilConverted(
                    maxAttempts: AddMoneyTiming.sweepMaxAttempts,
                    backoff: AddMoneyTiming.sweepBackoff
                )
            }

            if viewModel.isSuccess {
                session.updatePostTransaction()
            }
        }
    }
}
