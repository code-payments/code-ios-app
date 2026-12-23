//
//  ContainerScreen.swift
//  Code
//
//  Created by Dima Bart on 2025-04-16.
//

import SwiftUI
import FlipcashUI
import FlipcashCore

struct ContainerScreen: View {

    @Environment(SessionAuthenticator.self) var sessionAuthenticator

    var body: some View {
        VStack {
            if sessionAuthenticator.requiresUpgrade {
                ForceUpgradeScreen()
                    .transition(.opacity)
            } else if sessionAuthenticator.requiresForceLogout {
                ForceLogoutScreen()
                    .transition(.opacity)
            } else {
                switch sessionAuthenticator.state {
                case .loggedOut:
                    IntroScreen()
                        .transition(.opacity)

                case .migrating:
                    VStack {
                        LoadingView(color: .textMain)
                    }
                    .transition(.opacity)

                case .loggedIn(let sessionContainer):
                    ZStack {
                        HomeTabView()
                            .modifier(OnrampHostModifier())

                        // Bills / tipcards render at the app root, over the tab bar,
                        // so a bill set by a push or deep link appears over whatever
                        // tab is showing, not buried in the unmounted Scan tab.
                        // Mirrors Android's app-root BillOverlay. Kept a sibling
                        // *inside* the injected scope (rather than an `.overlay` on
                        // the tab view) so it inherits `SessionContainer`.
                        BillOverlayView()
                    }
                    .modifier(AccessKeyBackupCover(
                        coordinator: sessionContainer.accessKeyBackup,
                        mnemonic: sessionContainer.session.keyAccount.mnemonic
                    ))
                    #if DEBUG
                    .modifier(ScriptedWithdrawCover(session: sessionContainer.session))
                    #endif
                    .injectingEnvironment(from: sessionContainer)
                    .transition(.opacity)
                }
            }
        }
        .animation(.easeOut(duration: 0.3), value: sessionAuthenticator.state.intValue)
        .animation(.easeOut(duration: 0.3), value: sessionAuthenticator.requiresUpgrade)
        .animation(.easeOut(duration: 0.3), value: sessionAuthenticator.requiresForceLogout)
    }
}

/// Covers the signed-in app with the blocking Access Key backup prompt while the coordinator
/// presents it; only the coordinator dismisses it (spec A3).
private struct AccessKeyBackupCover: ViewModifier {

    let coordinator: AccessKeyBackupCoordinator
    let mnemonic: MnemonicPhrase

    func body(content: Content) -> some View {
        let isPresenting = coordinator.isPresenting
        content.fullScreenCover(isPresented: .constant(isPresenting)) {
            AccessKeyBackupPromptScreen(mnemonic: mnemonic, coordinator: coordinator)
        }
    }
}
