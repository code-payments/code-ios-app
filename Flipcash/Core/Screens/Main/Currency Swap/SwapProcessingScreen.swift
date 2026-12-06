//
//  SwapProcessingScreen.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI
import FlipcashCore

struct SwapProcessingScreen: View {
    @State private var viewModel: SwapProcessingViewModel
    @EnvironmentObject private var client: Client
    @Environment(Session.self) private var session
    @Environment(PushController.self) private var pushController
    @Environment(AccessKeyBackupCoordinator.self) private var accessKeyBackup
    @Environment(\.dismissParentContainer) private var dismissParentContainer

    // MARK: - Init -

    init(swapId: SwapId, swapType: SwapType, targetMint: PublicKey? = nil, currencyName: String, amount: ExchangedFiat, attemptsUsed: Int = 0) {
        _viewModel = State(wrappedValue: SwapProcessingViewModel(
            swapId: swapId,
            swapType: swapType,
            targetMint: targetMint,
            currencyName: currencyName,
            amount: amount,
            attemptsUsed: attemptsUsed
        ))
    }

    // MARK: - Body -

    var body: some View {
        Background(color: .backgroundMain) {
            VStack(spacing: 30) {
                Spacer()

                // Status Icon
                SwapStatusIcon(displayState: viewModel.displayState)
                    .padding(24)

                // Status Text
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
                } else if accessKeyBackup.allowsPushAsk {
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
            await viewModel.startPolling(
                client: client,
                ownerKeyPair: session.ownerKeyPair
            )

            if viewModel.isSuccess {
                session.updatePostTransaction()
            }
        }
    }
}

// MARK: - SwapStatusIcon -

struct SwapStatusIcon: View {
    let displayState: SwapProcessingViewModel.DisplayState

    private let iconSize: CGFloat = 100

    var body: some View {
        Group {
            switch displayState {
            case .processing:
                CircularLoadingView(ringColor: .processingRingTrack, highlightColor: .textMain, duration: 60)

            case .success:
                Image("IconCircleCheck")
                    .renderingMode(.template)
                    .resizable()
                    .foregroundStyle(Color.textMain)

            case .failed:
                Image("IconExclamationCircle")
                    .renderingMode(.template)
                    .resizable()
                    .foregroundStyle(Color.textMain)
            }
        }
        .frame(width: iconSize, height: iconSize)
    }
}

extension Color {
    /// The processing ring's track behind its moving highlight: white 30% in dark, black 30% in light.
    static let processingRingTrack = Color(light: .black.opacity(0.3), dark: .white.opacity(0.3))
}
