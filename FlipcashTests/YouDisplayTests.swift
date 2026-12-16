//
//  YouDisplayTests.swift
//  FlipcashTests
//

import Foundation
import Testing
@testable import Flipcash

@MainActor @Suite struct YouDisplayTests {

    private func display(name: Bool = true, photo: Bool = true, dismissed: Bool = false) -> YouDisplay {
        YouDisplay(hasDisplayName: name, hasPhoto: photo, isPhotoCardDismissed: dismissed)
    }

    @Test func editTitleIsTheSameWithOrWithoutAPhoto() {
        #expect(display(photo: true).editTitle == "Edit Profile")
        #expect(display(photo: false).editTitle == "Edit Profile")
    }

    @Test func nameLessProfileDropsShareAndCardButKeepsSettings() {
        let noName = display(name: false, photo: false)
        #expect(!noName.showsShare)
        #expect(!noName.showsPhotoCard)
        #expect(noName.showsNamePrompt)
        #expect(noName.editTitle == "Edit Profile")
        #expect(noName.settingsRows == YouSettingsRow.allCases)
    }

    @Test func badgeShowsOnlyWithoutAPhoto() {
        #expect(display(photo: false).showsBadge)
        #expect(!display(photo: true).showsBadge)
        #expect(YouDisplay.showsBadge(hasPhoto: false))
        #expect(!YouDisplay.showsBadge(hasPhoto: true))
    }

    @Test func badgeOutlastsTheDismissedCard() {
        let dismissed = display(photo: false, dismissed: true)
        #expect(dismissed.showsBadge)
        #expect(!dismissed.showsPhotoCard)
    }

    @Test func photoCardShowsForANamedProfileWithoutAPhoto() {
        #expect(display(photo: false).showsPhotoCard)
        #expect(!display(photo: true).showsPhotoCard)
    }

    @Test func settingsRowsListTheFiveCategoriesInOrder() {
        #expect(display().settingsRows.map(\.destination) == [
            .settingsAccount, .settingsPrivacy, .settingsNotifications, .settingsHelp, .settingsAdvanced,
        ])
        #expect(Set(YouSettingsRow.allCases.map(\.accessibilityIdentifier)).count == 5)
    }
}

@MainActor @Suite struct ProfilePhotoCardDismissalTests {

    private let suiteName = "photo-card-dismissal-\(UUID())"

    private var defaults: UserDefaults { UserDefaults(suiteName: suiteName)! }

    @Test func dismissalIsPerAccount() {
        let store = ProfilePhotoCardDismissal(defaults: defaults)
        let first = UUID()
        let second = UUID()
        store.dismiss(for: first)
        #expect(store.isDismissed(for: first))
        #expect(!store.isDismissed(for: second))
        defaults.removePersistentDomain(forName: suiteName)
    }

    @Test func dismissalSurvivesANewStore() {
        let account = UUID()
        ProfilePhotoCardDismissal(defaults: defaults).dismiss(for: account)
        // A fresh store over the same defaults stands in for a relaunch, or a logout and log back in:
        // neither clears these defaults.
        #expect(ProfilePhotoCardDismissal(defaults: defaults).isDismissed(for: account))
        defaults.removePersistentDomain(forName: suiteName)
    }

    @Test func dismissingTwiceKeepsOneEntry() {
        let store = ProfilePhotoCardDismissal(defaults: defaults)
        let account = UUID()
        store.dismiss(for: account)
        store.dismiss(for: account)
        store.dismiss(for: UUID())
        #expect(store.isDismissed(for: account))
        defaults.removePersistentDomain(forName: suiteName)
    }
}
