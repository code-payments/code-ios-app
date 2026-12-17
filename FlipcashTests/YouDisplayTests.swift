//
//  YouDisplayTests.swift
//  FlipcashTests
//

import SwiftUI
import Testing
import UIKit
@testable import FlipcashCore
@testable import FlipcashUI
@testable import Flipcash

@MainActor @Suite struct YouDisplayTests {

    @Test("Money shows only the ring and initials or loaded photo", arguments: [false, true])
    func moneyAvatar(hasPhoto: Bool) async throws {
        let container = try SessionContainer.makeTest(holdings: [])
        let name = "Ada Lovelace"
        let blob = BlobID(uuid: UUID())
        let picture = hasPhoto ? ProfilePicture(blobID: blob, thumbnailBlobID: blob) : nil
        container.session.profile = Profile(displayName: name, phone: .mock, email: nil, profilePicture: picture)
        defer {
            if hasPhoto { BlobCache.profilePictures.remove(blob) }
        }

        var photo: Data?
        if let picture {
            let image = UIGraphicsImageRenderer(size: CGSize(width: 72, height: 72)).image { context in
                UIColor.blue.setFill()
                context.fill(CGRect(x: 0, y: 0, width: 72, height: 72))
                UIColor.yellow.setFill()
                context.cgContext.fillEllipse(in: CGRect(x: 22, y: 8, width: 28, height: 28))
                context.cgContext.fillEllipse(in: CGRect(x: 6, y: 40, width: 60, height: 50))
            }
            let bytes = try #require(image.pngData())
            BlobCache.profilePictures.write(bytes, for: blob)
            await container.profileAvatars.load(userID: container.session.userID, picture: picture)
            try #require(container.profileAvatars.data(for: container.session.userID) == bytes)
            photo = bytes
        }

        let actual = try renderAvatar(ShellProfileAvatar().environment(container))
        let expected = try renderAvatar(
            ContactAvatarView(id: UUID().uuidString, displayName: name, imageData: photo, size: 36)
                .padding(4)
                .overlay { Circle().strokeBorder(Color.badgeFocus, lineWidth: 2) }
        )
        #expect(actual == expected)
    }

    private func renderAvatar(_ avatar: some View) throws -> Data {
        let host = UIHostingController(rootView: avatar.background(Color.white))
        host.safeAreaRegions = []
        let size = host.sizeThatFits(in: CGSize(width: 100, height: 100))
        #expect(size == CGSize(width: 44, height: 44))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(origin: .zero, size: size)
        window.overrideUserInterfaceStyle = .light
        window.rootViewController = host
        window.isHidden = false
        defer { window.isHidden = true }
        host.view.frame = window.bounds
        host.view.layoutIfNeeded()
        let image = UIGraphicsImageRenderer(size: size).image { _ in
            #expect(host.view.drawHierarchy(in: host.view.bounds, afterScreenUpdates: true))
        }
        return try #require(image.pngData())
    }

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
