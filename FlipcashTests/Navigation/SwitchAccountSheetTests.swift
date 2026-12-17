//
//  SwitchAccountSheetTests.swift
//  FlipcashTests
//

import SwiftUI
import Testing
import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("Switch Account sheet")
struct SwitchAccountSheetTests {

    @Test("the sheet and its stack map to each other")
    func switchAccount_sheetAndStackAreInverses() {
        #expect(AppRouter.SheetPresentation.switchAccount.stack == .switchAccount)
        #expect(AppRouter.Stack.switchAccount.sheet == .switchAccount)
        #expect(AppRouter.SheetPresentation.switchAccount.caseKind == .switchAccount)
        #expect(AppRouter.SheetPresentation.switchAccount.description == "switchAccount")
        #expect(AppRouter.Stack.switchAccount.description == "switchAccount")
    }

    @Test("the switcher is a sheet, not a tab — nothing in the tab bar hosts it")
    func switchAccount_isNotTabHosted() {
        #expect(AppRouter.Stack.switchAccount.isTabHosted == false)
        #expect(HomeTab.allCases.allSatisfy { $0.pushStack != .switchAccount })
    }

    @Test("a long press on the Money avatar presents the switcher as the root sheet")
    func present_fromMoney_becomesRootSheet() {
        let router = AppRouter()
        router.activeTabStack = .balance

        router.present(.switchAccount)

        #expect(router.rootSheet == .switchAccount)
        #expect(router.presentedSheet == .switchAccount)
        #expect(router[.switchAccount].isEmpty)
    }

    @Test("closing the switcher leaves pushed You on Money where it was")
    func dismiss_returnsToPushedYou() {
        let router = AppRouter()
        router.activeTabStack = .balance
        router.push(.ownProfile)
        router.present(.switchAccount)

        router.dismissSheet()

        #expect(router.presentedSheet == nil)
        #expect(router.activeTabStack == .balance)
        #expect(router[.balance] == AppRouter.navigationPath(.ownProfile))
    }

    @Test("an own-profile entry over the switcher dismisses it and pushes You on Money")
    func showOwnTipCard_fromMoney_dismissesSwitcherAndPushesYou() {
        let router = AppRouter()
        router.activeTabStack = .balance
        router.present(.switchAccount)

        router.showOwnTipCard()

        #expect(router.presentedSheet == nil)
        #expect(router[.balance] == AppRouter.navigationPath(.ownProfile))
        #expect(router[.switchAccount].isEmpty)
        #expect(router.requestedTab == nil)
    }

    @Test("an own-profile entry over the switcher with no tab showing brings Money forward with You pushed")
    func showOwnTipCard_noTab_dismissesSwitcherAndRequestsMoney() {
        let router = AppRouter()
        router.present(.switchAccount)

        router.showOwnTipCard()

        #expect(router.presentedSheet == nil)
        #expect(router.requestedTab == .wallet)
        #expect(router[.balance] == AppRouter.navigationPath(.ownProfile))
    }
}
