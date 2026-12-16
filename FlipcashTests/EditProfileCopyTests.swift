//
//  EditProfileCopyTests.swift
//  FlipcashTests
//

import Testing
import FlipcashCore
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
