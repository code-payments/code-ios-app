//
//  SettingsRoutingTests.swift
//  FlipcashTests
//

import Testing
@testable import Flipcash

@MainActor
@Suite("Settings routing")
struct SettingsRoutingTests {

    @Test("Settings, Account Info and the profile editors are owned by the You stack", arguments: [
        AppRouter.Destination.settings,
        AppRouter.Destination.accountInfo,
        AppRouter.Destination.editProfile,
        AppRouter.Destination.editBio,
        AppRouter.Destination.editFeaturedGroups,
        AppRouter.Destination.changeCoverPicture,
    ])
    func owningStack(destination: AppRouter.Destination) {
        #expect(destination.owningStack == .you)
    }

    @Test("You and the five Settings category pages are owned by the Money stack", arguments: [
        AppRouter.Destination.ownProfile,
        AppRouter.Destination.settingsAccount,
        AppRouter.Destination.settingsPrivacy,
        AppRouter.Destination.settingsNotifications,
        AppRouter.Destination.settingsHelp,
        AppRouter.Destination.settingsAdvanced,
    ])
    func categoryOwningStack(destination: AppRouter.Destination) {
        #expect(destination.owningStack == .balance)
    }

    @Test("A Settings category row on pushed You lands above You on the Money stack", arguments: [
        AppRouter.Destination.settingsAccount,
        AppRouter.Destination.settingsPrivacy,
        AppRouter.Destination.settingsNotifications,
        AppRouter.Destination.settingsHelp,
        AppRouter.Destination.settingsAdvanced,
    ])
    func categoryPushLandsAboveYou(destination: AppRouter.Destination) {
        let router = AppRouter()
        router.activeTabStack = .balance
        router.push(.ownProfile)

        router.push(destination)

        #expect(router[.balance] == AppRouter.navigationPath(.ownProfile, destination))
        #expect(router[.you].isEmpty)
    }

    @Test("Back from a category page returns to You, and Back from You returns to Money")
    func backFromCategoryThenYou_returnsToMoney() {
        let router = AppRouter()
        router.activeTabStack = .balance
        router.push(.ownProfile)
        router.push(.settingsPrivacy)

        router.popTopmost()
        #expect(router[.balance] == AppRouter.navigationPath(.ownProfile))

        router.popTopmost()
        #expect(router[.balance].isEmpty)
        #expect(router.activeTabStack == .balance)
    }

    @Test("A category page's child screen lands on the stack holding You and pops back to the category")
    func categoryChild_popsBackToCategory() {
        let router = AppRouter()
        router.activeTabStack = .balance
        router.push(.ownProfile)
        router.push(.settingsPrivacy)
        router.push(.blockedUsers)
        #expect(router[.balance] == AppRouter.navigationPath(.ownProfile, .settingsPrivacy, .blockedUsers))

        router.popTopmost()

        #expect(router[.balance] == AppRouter.navigationPath(.ownProfile, .settingsPrivacy))
    }

    @Test("Edit Profile pushed from You on Money pops back to You")
    func editProfile_popsBackToYou() {
        let router = AppRouter()
        router.activeTabStack = .balance
        router.push(.ownProfile)
        router.push(.editProfile)
        #expect(router[.balance] == AppRouter.navigationPath(.ownProfile, .editProfile))

        router.popTopmost()

        #expect(router[.balance] == AppRouter.navigationPath(.ownProfile))
    }

    @Test("A repeated tap on a category row pushes the page once")
    func repeatedCategoryTap_pushesOnce() {
        let router = AppRouter()
        router.activeTabStack = .balance
        router.push(.ownProfile)

        router.push(.settingsHelp)
        router.push(.settingsHelp)

        #expect(router[.balance] == AppRouter.navigationPath(.ownProfile, .settingsHelp))
    }

    @Test("Log names are stable and carry no payload")
    func logNames() {
        #expect(AppRouter.Destination.settings.description == "settings")
        #expect(AppRouter.Destination.accountInfo.description == "accountInfo")
        #expect(AppRouter.Destination.settings.payload == nil)
        #expect(AppRouter.Destination.accountInfo.payload == nil)
    }

    @Test("You and the category pages log stable names and carry no payload", arguments: [
        (AppRouter.Destination.ownProfile, "ownProfile"),
        (AppRouter.Destination.settingsAccount, "settingsAccount"),
        (AppRouter.Destination.settingsPrivacy, "settingsPrivacy"),
        (AppRouter.Destination.settingsNotifications, "settingsNotifications"),
        (AppRouter.Destination.settingsHelp, "settingsHelp"),
        (AppRouter.Destination.settingsAdvanced, "settingsAdvanced"),
    ])
    func categoryLogNames(destination: AppRouter.Destination, name: String) {
        #expect(destination.description == name)
        #expect(destination.payload == nil)
    }
}
