//
//  YouTabRoutingTests.swift
//  FlipcashTests
//

import SwiftUI
import Testing
import FlipcashCore
@testable import Flipcash

@MainActor
@Suite("You tab routing")
struct YouTabRoutingTests {

    private static let chat = ConversationID(data: Data(repeating: 1, count: 32))

    @Test("the .you stack is a tab stack, not a sheet")
    func youStack_hasNoSheet() {
        #expect(AppRouter.Stack.you.sheet == nil)
        #expect(AppRouter.Stack.you.description == "you")
    }

    @Test("pushing a settings destination while the You tab is active lands on .you")
    func push_onActiveYouTab_landsOnYouStack() {
        let router = AppRouter()
        router.activeTabStack = .you
        router.push(.settings)
        #expect(router[.you] == AppRouter.navigationPath(.settings))
        #expect(router[.balance].isEmpty) // never leaks onto another tab's stack
    }

    @Test("own mention inside a Groups chat pushes You over that chat, and Back returns to it")
    func showOwnTipCard_fromGroupsChat_pushesYouAndBackReturnsToChat() {
        let router = AppRouter()
        let chat = Self.chat
        router.activeTabStack = .tips
        router.push(.tipConversation(chat))
        router.setPath([.currencyInfo(.usdc)], on: .balance)

        router.showOwnTipCard()

        #expect(router[.tips] == AppRouter.navigationPath(.tipConversation(chat), .ownProfile))
        #expect(router.requestedTab == nil, "You is pushed in place, the tab does not change")
        #expect(router[.balance] == AppRouter.navigationPath(.currencyInfo(.usdc)),
                "Money's stack is not touched")

        // Back.
        router.popTopmost()
        #expect(router[.tips] == AppRouter.navigationPath(.tipConversation(chat)))
    }

    @Test("own mention tapped twice in a chat pushes You once")
    func showOwnTipCard_repeatedInChat_pushesOnce() {
        let router = AppRouter()
        let chat = Self.chat
        router.activeTabStack = .tips
        router.push(.tipConversation(chat))

        router.showOwnTipCard()
        router.showOwnTipCard()

        #expect(router[.tips] == AppRouter.navigationPath(.tipConversation(chat), .ownProfile))
    }

    @Test("own entry from Money pushes You over Money")
    func showOwnTipCard_fromMoney_pushesOnBalance() {
        let router = AppRouter()
        let chat = Self.chat
        router.setPath([.tipConversation(chat)], on: .tips)
        router.activeTabStack = .balance

        router.showOwnTipCard()

        #expect(router[.balance] == AppRouter.navigationPath(.ownProfile))
        #expect(router.requestedTab == nil)
        #expect(router[.tips] == AppRouter.navigationPath(.tipConversation(chat)),
                "the chats stack is not touched")

        // Back goes to Money's root.
        router.popTopmost()
        #expect(router[.balance].isEmpty)
    }

    @Test("own entry dismisses a sheet and pushes You on the tab underneath")
    func showOwnTipCard_withSheetUp_dismissesAndPushes() {
        let router = AppRouter()
        let chat = Self.chat
        router.activeTabStack = .tips
        router.push(.tipConversation(chat))
        router.present(.give)

        router.showOwnTipCard()

        #expect(router.presentedSheets.isEmpty)
        #expect(router[.tips] == AppRouter.navigationPath(.tipConversation(chat), .ownProfile))
    }

    @Test("a self scan from Scan brings Money forward with You pushed over its root")
    func showOwnTipCard_fromScan_routesToMoneyWithYouPushed() {
        let router = AppRouter()
        let chat = Self.chat
        // Scan owns no stack, so nothing is the active tab stack.
        router.activeTabStack = nil
        router.setPath([.currencyInfo(.usdc)], on: .balance)
        router.setPath([.tipConversation(chat)], on: .tips)

        router.showOwnTipCard()

        #expect(router.requestedTab == .wallet)
        #expect(router[.balance] == AppRouter.navigationPath(.ownProfile),
                "Back from You goes to Money's root")
        #expect(router[.tips] == AppRouter.navigationPath(.tipConversation(chat)),
                "the chats stack is not touched")
    }

    @Test("repeat self scans are absorbed while Money is in flight and after it lands")
    func showOwnTipCard_repeatedScan_doesNotRefireOrPushAgain() {
        let router = AppRouter()
        router.showOwnTipCard()
        #expect(router.requestedTab == .wallet)

        // The scanner keeps decoding the same tipcode until the camera tears down.
        router.showOwnTipCard()
        #expect(router[.balance] == AppRouter.navigationPath(.ownProfile))

        // What HomeTabView does on selecting the tab.
        router.requestedTab = nil
        router.activeTabStack = .balance

        router.showOwnTipCard()
        #expect(router.requestedTab == nil, "arriving must not re-request the tab")
        #expect(router[.balance] == AppRouter.navigationPath(.ownProfile),
                "arriving must not push a second You")
    }

    @Test("the You tab link opens You over Money")
    func showTab_tipCard_pushesYouOverMoney() {
        let router = AppRouter()
        router.setPath([.currencyInfo(.usdc)], on: .balance)
        router.present(.give)

        router.showTab(.tipCard)

        #expect(router.presentedSheets.isEmpty)
        #expect(router.requestedTab == .wallet)
        #expect(router[.balance] == AppRouter.navigationPath(.ownProfile))
    }

    @Test("own entry with the legacy You layer up pops it to its root")
    func showOwnTipCard_fromLegacyYouLayer_popsToRoot() {
        let router = AppRouter()
        router.activeTabStack = .you
        router.push(.settings)

        router.showOwnTipCard()

        #expect(router[.you].isEmpty)
        #expect(router[.balance].isEmpty)
    }

    @Test("changing the display name pushes onto the You tab, and saving pops back")
    func changeDisplayName_pushesAndPopsOnYouStack() {
        let router = AppRouter()
        router.activeTabStack = .you
        router.push(.settings)
        router.push(.changeDisplayName)
        #expect(router[.you] == AppRouter.navigationPath(.settings, .changeDisplayName))

        // What `ProfileNameScreen(completion: .back)` runs once the name saves.
        router.popTopmost()
        #expect(router[.you] == AppRouter.navigationPath(.settings))
    }

    @Test("changing the profile picture belongs to the You tab, not the setup flow's stack")
    func changeProfilePicture_ownsTheYouStack() {
        #expect(AppRouter.Destination.changeProfilePicture.owningStack == .you)
        // The setup flow's own photo step keeps its Tips stack.
        #expect(AppRouter.Destination.profilePhoto.owningStack == .tips)
    }

    @Test("changing the profile picture pushes onto the You tab, and saving pops back")
    func changeProfilePicture_pushesAndPopsOnYouStack() {
        let router = AppRouter()
        router.activeTabStack = .you
        router.push(.changeProfilePicture)
        #expect(router[.you] == AppRouter.navigationPath(.changeProfilePicture))

        // What `ProfilePhotoScreen(completion: .back)` runs once the photo uploads.
        router.popTopmost()
        #expect(router[.you].isEmpty)
    }
}
