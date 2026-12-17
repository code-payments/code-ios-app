//
//  AppRouterCrossStackTests.swift
//  FlipcashTests
//
//  Created by Raul Riera on 2026-04-27.
//

import SwiftUI
import Testing
import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("AppRouter Cross-Stack Navigation")
struct AppRouterCrossStackTests {

    @Test("From cold state, navigate to a tab-owned destination requests its tab")
    func navigate_fromColdState_requestsOwningTab() {
        let router = AppRouter()
        router.navigate(to: .currencyInfo(.usdc))
        #expect(router.presentedSheets.isEmpty, "a tab stack is reached by bringing its tab forward")
        #expect(router.requestedTab == .wallet)
        #expect(router[.balance] == AppRouter.navigationPath(.currencyInfo(.usdc)))
    }

    @Test("Navigating to a tab-owned destination dismisses whatever sheet is up")
    func navigate_fromSheetToTabStack_dismissesSheet() {
        let router = AppRouter()
        router.present(.give)
        router.setPath([.currencyInfoForDeposit(.usdf)], on: .give)

        router.navigate(to: .currencyInfo(.usdc))

        #expect(router.presentedSheets.isEmpty)
        #expect(router.requestedTab == .wallet)
        #expect(router[.balance] == AppRouter.navigationPath(.currencyInfo(.usdc)))
    }

    @Test("Routing to a tab-hosted stack leaves the other tabs' paths alone")
    func navigate_toTabStack_preservesOtherTabPaths() {
        let router = AppRouter()
        router.activeTabStack = .balance
        router.setPath([.currencyInfo(.usdc), .transactionHistory(.usdc)], on: .balance)

        router.navigate(to: .tipcard)

        #expect(router.requestedTab == .chat, "the Chat tab hosts the tips stack")
        #expect(router.presentedSheets.isEmpty, "the tips sheet is for surfaces that have no tab bar")
        #expect(router[.tips] == AppRouter.navigationPath(.tipcard))
        #expect(
            router[.balance] == AppRouter.navigationPath(.currencyInfo(.usdc), .transactionHistory(.usdc)),
            "the wallet tab is untouched behind the tab switch"
        )
    }

    @Test("showTab can request Scan, which owns no stack, and clears sheets and the tab's own stack")
    func showTab_scan_requestsScan() {
        let router = AppRouter()
        router.activeTabStack = .balance
        router.present(.give)

        router.showTab(.scan)

        #expect(router.requestedTab == .scan)
        #expect(router.presentedSheets.isEmpty)
    }

    @Test("showTab resets the requested tab's stack to its root", arguments: [
        (HomeTab.wallet, AppRouter.Stack.balance),
        (HomeTab.chat, AppRouter.Stack.tips),
        // `.tipCard` opens You over Money instead; see YouTabRoutingTests.
    ])
    func showTab_resetsStack(tab: HomeTab, stack: AppRouter.Stack) {
        let router = AppRouter()
        router.setPath([.discoverCurrencies], on: stack)

        router.showTab(tab)

        #expect(router.requestedTab == tab)
        #expect(router[stack].isEmpty)
    }

    @Test("navigateOver pushes onto the owning stack when its tab is already up")
    func navigateOver_onOwningTab_pushes() {
        let router = AppRouter()
        let chatID = ConversationID(uuidString: UUID().uuidString)!
        let profile = AppRouter.Destination.userProfile(UUID(), origin: .deeplink)
        router.activeTabStack = .tips
        router.setPath([.tipConversation(chatID)], on: .tips)

        router.navigateOver(profile)

        #expect(router.presentedSheets.isEmpty)
        #expect(router[.tips] == AppRouter.navigationPath(.tipConversation(chatID), profile))
    }

    @Test("canNavigateOver holds only for the owning tab with no sheet up")
    func canNavigateOver_onlyOnOwningTab() {
        let router = AppRouter()
        let chatID = ConversationID(uuidString: UUID().uuidString)!
        let landing = MessageLanding(messageID: MessageID(value: 7), returnTo: chatID)
        let destination = AppRouter.Destination.chatMessage(chatID, landing)

        router.activeTabStack = .tips
        #expect(router.canNavigateOver(destination))

        router.present(.give)
        #expect(!router.canNavigateOver(destination))

        router.dismissSheet()
        router.activeTabStack = .balance
        #expect(!router.canNavigateOver(destination))
    }

    @Test("navigateOver from another tab navigates, replacing the owning stack's path")
    func navigateOver_fromOtherTab_navigates() {
        let router = AppRouter()
        let chatID = ConversationID(uuidString: UUID().uuidString)!
        let profile = AppRouter.Destination.userProfile(UUID(), origin: .deeplink)
        router.activeTabStack = .balance
        router.setPath([.tipConversation(chatID)], on: .tips)

        router.navigateOver(profile)

        #expect(router.requestedTab == .chat)
        #expect(router[.tips] == AppRouter.navigationPath(profile))
    }

    @Test("navigateOver with a sheet up navigates, dismissing the sheet")
    func navigateOver_withSheet_navigates() {
        let router = AppRouter()
        let profile = AppRouter.Destination.userProfile(UUID(), origin: .deeplink)
        router.activeTabStack = .tips
        router.present(.give)

        router.navigateOver(profile)

        #expect(router.presentedSheets.isEmpty)
        #expect(router[.tips] == AppRouter.navigationPath(profile))
    }

    @Test("Same-stack navigate replaces the path on that stack")
    func navigate_sameStack_replacesPath() {
        let router = AppRouter()
        router.activeTabStack = .balance
        router.setPath([.currencyInfo(.usdc), .transactionHistory(.usdc)], on: .balance)

        router.navigate(to: .currencyInfo(.usdf))

        #expect(router.presentedSheets.isEmpty)
        #expect(router[.balance] == AppRouter.navigationPath(.currencyInfo(.usdf)))
    }

    @Test("Push notification routing to a settings destination from the wallet tab brings the You tab forward")
    func navigate_fromWalletTabToSettingsDestination_requestsYouTab() {
        let router = AppRouter()
        router.activeTabStack = .balance
        router.setPath([.currencyInfo(.usdc)], on: .balance)

        router.navigate(to: .settingsApplicationLogs)

        #expect(router.presentedSheets.isEmpty, "the You tab hosts the settings list — there is no sheet")
        #expect(router.requestedTab == .tipCard)
        #expect(router[.you] == AppRouter.navigationPath(.settingsApplicationLogs))
        #expect(router[.balance] == AppRouter.navigationPath(.currencyInfo(.usdc)),
                "the wallet tab is preserved underneath")
    }

    @Test("Navigate is idempotent when target state already matches current state")
    func navigate_isIdempotent() {
        let router = AppRouter()
        router.navigate(to: .currencyInfo(.usdc))

        // Stand in for HomeTabView consuming the request and reporting the
        // selection back; without it the router can't know the tab is already up.
        router.activeTabStack = .balance
        router.requestedTab = nil

        router.navigate(to: .currencyInfo(.usdc))

        #expect(router.requestedTab == nil, "a redundant navigate must not re-request the tab")
        #expect(router[.balance] == AppRouter.navigationPath(.currencyInfo(.usdc)))
    }

    @Test(
        "Destination maps to its owning stack",
        arguments: [
            (AppRouter.Destination.currencyInfo(.usdc),             AppRouter.Stack.balance),
            (AppRouter.Destination.currencyInfoForDeposit(.usdc),   AppRouter.Stack.balance),
            (AppRouter.Destination.discoverCurrencies,              AppRouter.Stack.balance),
            (AppRouter.Destination.currencyCreationSummary,         AppRouter.Stack.balance),
            (AppRouter.Destination.currencyCreationWizard,          AppRouter.Stack.balance),
            (AppRouter.Destination.transactionHistory(.usdc),       AppRouter.Stack.balance),
            (AppRouter.Destination.give(.usdc),                     AppRouter.Stack.balance),
            (AppRouter.Destination.withdrawCurrency(.usdc),         AppRouter.Stack.balance),
            (AppRouter.Destination.usdcDepositEducation,            AppRouter.Stack.balance),
            (AppRouter.Destination.usdcDepositAddress,              AppRouter.Stack.balance),
            (AppRouter.Destination.moneyDeposit,                    AppRouter.Stack.balance),
            (AppRouter.Destination.ownProfile,                      AppRouter.Stack.balance),
            (AppRouter.Destination.settingsAccount,                 AppRouter.Stack.balance),
            (AppRouter.Destination.settingsPrivacy,                 AppRouter.Stack.balance),
            (AppRouter.Destination.settingsNotifications,           AppRouter.Stack.balance),
            (AppRouter.Destination.settingsHelp,                    AppRouter.Stack.balance),
            (AppRouter.Destination.settingsAdvanced,                AppRouter.Stack.balance),
            (AppRouter.Destination.settings,                        AppRouter.Stack.you),
            (AppRouter.Destination.accountInfo,                     AppRouter.Stack.you),
            (AppRouter.Destination.changeDisplayName,               AppRouter.Stack.you),
            (AppRouter.Destination.settingsAppSettings,             AppRouter.Stack.you),
            (AppRouter.Destination.settingsAdvancedBetaFeatures,    AppRouter.Stack.you),
            (AppRouter.Destination.settingsDesignPlayground,        AppRouter.Stack.you),
            (AppRouter.Destination.settingsAccountSelection,        AppRouter.Stack.you),
            (AppRouter.Destination.settingsApplicationLogs,         AppRouter.Stack.you),
            (AppRouter.Destination.settingsNotificationStatus,      AppRouter.Stack.you),
            (AppRouter.Destination.accessKey,                       AppRouter.Stack.you),
            (AppRouter.Destination.withdraw,                        AppRouter.Stack.you),
        ]
    )
    func destination_hasCorrectOwningStack(
        _ destination: AppRouter.Destination,
        expected: AppRouter.Stack
    ) {
        #expect(destination.owningStack == expected)
    }

    @Test(
        "Destination.payload exposes the mint for mint-bearing cases",
        arguments: [
            (AppRouter.Destination.withdrawCurrency(.usdc),         PublicKey.usdc.base58 as String?),
            (AppRouter.Destination.currencyInfo(.usdf),             PublicKey.usdf.base58 as String?),
            (AppRouter.Destination.usdcDepositEducation,            nil),
            (AppRouter.Destination.usdcDepositAddress,              nil),
            (AppRouter.Destination.withdraw,                        nil),
        ]
    )
    func destination_payloadIsCorrect(
        _ destination: AppRouter.Destination,
        expected: String?
    ) {
        #expect(destination.payload == expected)
    }

    @Test(
        "Stack maps to its sheet presentation",
        arguments: [
            (AppRouter.Stack.give,     AppRouter.SheetPresentation.give),
            (AppRouter.Stack.tips,     AppRouter.SheetPresentation.tips),
        ]
    )
    func stack_mapsToSheet(_ stack: AppRouter.Stack, expected: AppRouter.SheetPresentation) {
        #expect(stack.sheet == expected)
    }

    @Test(
        "Stacks with no root sheet of their own",
        arguments: [AppRouter.Stack.balance, .you, .buy, .addMoney, .sendAmount]
    )
    func stack_withoutSheet_isNil(_ stack: AppRouter.Stack) {
        #expect(stack.sheet == nil, "\(stack) is either a tab stack or nested-only")
    }

    @Test("isTabHosted tracks the tab bar's stacks exactly")
    func tabHostedStacks_matchHomeTabs() {
        #expect(
            Set(AppRouter.Stack.allCases.filter(\.isTabHosted)) == Set(HomeTab.allCases.compactMap(\.pushStack)),
            "AppRouter.Stack.isTabHosted is what navigate(to:) routes on — it must track HomeTab.pushStack"
        )
    }
}
