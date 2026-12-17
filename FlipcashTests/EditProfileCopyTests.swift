//
//  EditProfileCopyTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
import FlipcashUI
@testable import Flipcash

@MainActor
@Suite("Edit Profile copy")
struct EditProfileCopyTests {

    @Test("Photo caption follows whether a photo is set")
    func photoCaption() {
        #expect(EditProfileCopy.photoCaption(hasPhoto: false) == "Add profile photo")
        #expect(EditProfileCopy.photoCaption(hasPhoto: true) == "Change photo")
    }

    @Test("Username value shows any handle, nil when there is none")
    func usernameValue() throws {
        let assigned = try #require(Username("mike_l_2"))
        #expect(EditProfileCopy.usernameValue(assigned) == "@mike_l_2")
        #expect(EditProfileCopy.usernameValue(nil) == nil)
    }

    @Test("Profile link footer names the bare handle, nil when there is none")
    func profileLinkFooter() throws {
        let username = try #require(Username("ted"))
        #expect(EditProfileCopy.profileLinkFooter(username) == "Your profile link is flipcash.com/ted")
        #expect(EditProfileCopy.profileLinkFooter(nil) == nil)
    }
}

/// The Edit Profile cases from the spec's Display rules table, under the names both apps share.
@MainActor
@Suite("Edit Profile display")
struct EditProfileDisplayTests {

    private nonisolated static func picture() -> ProfilePicture {
        let blobID = BlobID(uuid: UUID())
        return ProfilePicture(blobID: blobID, thumbnailBlobID: blobID)
    }

    private nonisolated static func profile(
        name: String? = "Ted Livingston",
        photo: Bool = true,
        handle: String? = "ted",
        bio: String? = nil,
        cover: Bool = false
    ) -> Profile {
        Profile(
            displayName: name,
            phone: Optional<Phone>.none,
            email: nil,
            profilePicture: photo ? picture() : nil,
            username: handle.flatMap { Username($0) },
            bio: bio,
            coverPicture: cover ? picture() : nil
        )
    }

    @Test("badge-edit-photo: a photo gets the pencil badge")
    func badgeEditPhoto() {
        let display = EditProfileDisplay(profile: Self.profile(photo: true))
        #expect(display.badgeIcon == .pencil2)
        #expect(display.photoCaption == "Change photo")
    }

    @Test("badge-edit-no-photo: no photo gets the camera badge")
    func badgeEditNoPhoto() {
        #expect(EditProfileDisplay(profile: Self.profile(photo: false)).badgeIcon == .camera1)
        #expect(EditProfileDisplay(profile: Self.profile(photo: false)).photoCaption == "Add profile photo")
        #expect(EditProfileDisplay(profile: nil).badgeIcon == .camera1)
    }

    @Test("link-footer: handle ted names flipcash.com/ted")
    func linkFooter() {
        #expect(EditProfileDisplay(profile: Self.profile(handle: "ted")).linkFooter == "Your profile link is flipcash.com/ted")
    }

    @Test("link-footer-none: no handle, no footer")
    func linkFooterNone() {
        #expect(EditProfileDisplay(profile: Self.profile(handle: nil)).linkFooter == nil)
        #expect(EditProfileDisplay(profile: nil).linkFooter == nil)
    }

    @Test("rows-edit: any profile gets exactly Name, Username, Minimum to Chat", arguments: [
        EditProfileDisplayTests.profile(bio: "Building Flipcash", cover: true),
        EditProfileDisplayTests.profile(photo: false, handle: nil),
        EditProfileDisplayTests.profile(name: nil, photo: false, handle: nil),
        nil,
    ] as [Profile?])
    func rowsEdit(profile: Profile?) {
        let display = EditProfileDisplay(profile: profile)
        #expect(display.rows.map(\.title) == ["Name", "Username", "Minimum to Chat"])
        #expect(display.identityRows == [.name, .username])
        #expect(display.minimumRows == [.minimumToChat])
    }

    @Test("Row identifiers stay the ones UI tests and Loupe use")
    func rowIdentifiers() {
        #expect(EditProfileRow.allCases.map(\.accessibilityIdentifier) == [
            "edit-profile-name", "edit-profile-username", "edit-profile-minimum",
        ])
    }

    @Test("Rows show the profile's values")
    func values() {
        let display = EditProfileDisplay(profile: Self.profile(name: "Ted Livingston", handle: "ted"))
        #expect(display.value(of: .name, minimumToChat: "$2.00") == "Ted Livingston")
        #expect(display.value(of: .username, minimumToChat: "$2.00") == "@ted")
        #expect(display.value(of: .minimumToChat, minimumToChat: "$2.00") == "$2.00")
    }

    @Test("Empty values keep the shipped empty text", arguments: [
        EditProfileDisplayTests.profile(name: nil, photo: false, handle: nil),
        EditProfileDisplayTests.profile(name: "", photo: false, handle: nil),
        nil,
    ] as [Profile?])
    func emptyValues(profile: Profile?) {
        let display = EditProfileDisplay(profile: profile)
        #expect(display.value(of: .name, minimumToChat: nil) == "Add a name")
        #expect(display.value(of: .username, minimumToChat: nil) == "Add a username")
        #expect(display.value(of: .minimumToChat, minimumToChat: nil) == "Not set")
    }
}
