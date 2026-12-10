//
//  AppRouter+NestedSheet.swift
//  Flipcash
//
//  Created by Raul Riera on 2026-05-12.
//

import SwiftUI
import FlipcashCore
import FlipcashUI

extension View {

    /// Mounts the next-deeper nested sheet when `AppRouter.presentedSheets`
    /// has one. SwiftUI only stacks sheets presented from within the parent
    /// sheet's content, and a wrapping `.sheet(item:)` would swallow the
    /// content's `interactiveDismissDisabled` — hence the `background` host
    /// (see `BuyReservesRegressionTests`).
    func appRouterNestedSheet() -> some View {
        modifier(AppRouterNestedSheetModifier())
    }
}

private struct AppRouterNestedSheetModifier: ViewModifier {

    @Environment(AppRouter.self) private var router
    @Environment(\.nestedSheetDepth) private var depth

    func body(content: Content) -> some View {
        let myDepth = depth + 1
        return content
            .background(
                Color.clear.sheet(item: binding(at: myDepth, fullScreen: false), onDismiss: router.sheetDidFinishDismissing) { nested in
                    NestedSheetRootView(sheet: nested)
                        .environment(\.nestedSheetDepth, myDepth)
                }
            )
            .background(
                Color.clear.fullScreenCover(item: binding(at: myDepth, fullScreen: true), onDismiss: router.sheetDidFinishDismissing) { nested in
                    NestedSheetRootView(sheet: nested)
                        .environment(\.nestedSheetDepth, myDepth)
                }
            )
    }

    /// The presentation at `depth`, when it is the kind this host shows.
    private func binding(at depth: Int, fullScreen: Bool) -> Binding<AppRouter.SheetPresentation?> {
        // SwiftUI also calls the setter with nil after a programmatic dismiss
        // completes; without the in-bounds guard that re-entry would pop the
        // parent sheet too.
        Binding(
            get: {
                guard router.presentedSheets.indices.contains(depth) else { return nil }
                let sheet = router.presentedSheets[depth]
                return sheet.coversFullScreen == fullScreen ? sheet : nil
            },
            set: { newValue in
                guard newValue == nil else { return }
                guard router.presentedSheets.indices.contains(depth) else { return }
                router.dismissSheet()
            }
        )
    }
}

/// Dispatches the active nested `SheetPresentation` to its root view.
private struct NestedSheetRootView: View {

    let sheet: AppRouter.SheetPresentation

    var body: some View {
        Group {
            switch sheet {
            case .buy(let mint):
                BuySheetRoot(mint: mint)

            case .sendAmount(let target):
                SendAmountSheetRoot(target: target)

            case .addMoney:
                AddMoneySheetRoot()

            case .invitePeople(let conversationID):
                InvitePeopleSheetRoot(conversationID: conversationID)

            case .give, .downloadApp, .tips, .switchAccount:
                // Root-only sheets; `presentNested` logs a warning if one
                // lands here.
                EmptyView()
            }
        }
        // Hosts the next level; the recursion ends at the first unoccupied
        // `presentedSheets` slot.
        .appRouterNestedSheet()
    }
}

/// Root view for the `.buy(mint)` nested sheet — owns the `NavigationStack`
/// bound to `router[.buy]`.
private struct BuySheetRoot: View {

    let mint: PublicKey

    @Environment(AppRouter.self) private var router

    var body: some View {
        @Bindable var router = router
        NavigationStack(path: $router[.buy]) {
            BuyAmountScreen(mint: mint)
                .environment(\.dismissParentContainer, { router.dismissSheet() })
                .environment(\.presentedAsSheetRoot, true)
                // Registers the shared destinations, including the Add Money
                // deposit steps, so a buy-shortfall deposit pushes onto this stack.
                .appRouterDestinations()
        }
    }
}

/// Root view for the `.tips` sheet — owns the `NavigationStack` bound to
/// `router[.tips]`.
struct TipsSheetRoot: View {

    @Environment(AppRouter.self) private var router
    @Environment(ProfileCreationState.self) private var creationState

    var body: some View {
        @Bindable var router = router
        NavigationStack(path: $router[.tips]) {
            TipsScreen()
                .appRouterDestinations()
                .toolbar {
                    ToolbarItem(placement: .topBarTrailing) {
                        CloseButton(action: router.dismissSheet)
                            .disabled(creationState.isUploading)
                    }
                }
        }
        .measuresShellStatusBarInset()
        // A rejected blob is terminal and a reserved upload is signed against
        // one byte count, so dismissing mid-upload loses real work.
        .interactiveDismissDisabled(creationState.isUploading)
    }
}

extension AppRouter {

    /// Opens the account switcher for a hold on the account's own avatar, behind the same gate as
    /// the Switch Accounts row in Settings; does nothing when that gate is closed.
    ///
    /// The haptic sits after the gate, so a hold that opens nothing stays silent.
    func presentAccountSwitcher(gatedBy betaFlags: BetaFlags) {
        guard betaFlags.canSwitchAccounts else { return }
        Haptics.medium()
        present(.switchAccount)
    }
}

/// Root view for the `.switchAccount` sheet — the account switcher, reached by
/// long-pressing the You tab, or Money's avatar in the Groups and Money shell. Owns the
/// `NavigationStack` bound to `router[.switchAccount]`, which only ever holds the root.
struct SwitchAccountSheetRoot: View {

    @Environment(AppRouter.self) private var router
    @Environment(Container.self) private var container

    var body: some View {
        @Bindable var router = router
        NavigationStack(path: $router[.switchAccount]) {
            AccountSelectionScreen(
                sessionAuthenticator: container.sessionAuthenticator,
                action: AccountSelectionScreen.switchAccountAction(
                    router: router,
                    sessionAuthenticator: container.sessionAuthenticator
                )
            )
            .toolbar {
                ToolbarItem(placement: .topBarTrailing) {
                    CloseButton(action: router.dismissSheet)
                }
            }
        }
    }
}

extension AccountSelectionScreen {

    /// The row action for switching accounts from inside a sheet: closes the
    /// sheet, waits out its slide-down, then hands the chosen account to the
    /// authenticator. Shared by the Settings push and the You-tab sheet.
    static func switchAccountAction(
        router: AppRouter,
        sessionAuthenticator: SessionAuthenticator
    ) -> (AccountDescription) -> Void {
        { account in
            Task { @MainActor in
                router.dismissSheet()
                try? await Task.delay(milliseconds: 250)
                sessionAuthenticator.switchAccount(to: account.account.mnemonic)
            }
        }
    }
}

/// Root view for the `.addMoney` sheet — the content-sized
/// `AddMoneyStartScreen` prompt.
struct AddMoneySheetRoot: View {

    @Environment(AppRouter.self) private var router

    var body: some View {
        AddMoneyStartScreen()
            .environment(\.dismissParentContainer, { router.dismissSheet() })
    }
}

/// Root view for the `.sendAmount(target)` sheet — Send Cash, presented either stacked on the
/// chat (in-chat send) or directly as a root sheet (notification deeplink / App Intent). The
/// `NavigationStack` is unbound: nothing pushes onto it, so it exists only to render the toolbar.
struct SendAmountSheetRoot: View {

    let target: SendTarget

    @Environment(AppRouter.self) private var router

    var body: some View {
        switch target {
        case .privateGroup(let conversationID):
            GroupSendFlow(conversationID: conversationID)
        case .contact, .tip, .group:
            NavigationStack {
                SendAmountScreen(target: target)
                    .toolbar {
                        ToolbarItem(placement: .topBarTrailing) {
                            CloseButton(action: router.dismissSheet)
                        }
                    }
            }
        }
    }
}
