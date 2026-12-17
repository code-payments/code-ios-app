//
//  GroupInfoMemberBadgeTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
@testable import Flipcash

@Suite("Group info member badge")
struct GroupInfoMemberBadgeTests {

    @Test("The host's row reads Host, even when it is the viewer's own")
    func hostWins() {
        #expect(GroupInfoMemberBadge(isHost: true, isSelf: false, selfHasPhoto: nil) == .host)
        #expect(GroupInfoMemberBadge(isHost: true, isSelf: true, selfHasPhoto: false) == .host)
    }

    @Test("The viewer's own row reads You with a photo or before the profile loads")
    func selfWithPhotoOrUnknown() {
        #expect(GroupInfoMemberBadge(isHost: false, isSelf: true, selfHasPhoto: true) == .you)
        #expect(GroupInfoMemberBadge(isHost: false, isSelf: true, selfHasPhoto: nil) == .you)
    }

    @Test("The viewer's own row offers Add Photo once the profile shows no photo")
    func selfWithoutPhoto() {
        #expect(GroupInfoMemberBadge(isHost: false, isSelf: true, selfHasPhoto: false) == .addPhoto)
    }

    @Test("Other members get no badge")
    func others() {
        #expect(GroupInfoMemberBadge(isHost: false, isSelf: false, selfHasPhoto: false) == nil)
    }

    @Test("Each badge has its copy")
    func titles() {
        #expect(GroupInfoMemberBadge.host.title == "Host")
        #expect(GroupInfoMemberBadge.you.title == "You")
        #expect(GroupInfoMemberBadge.addPhoto.title == "Add Photo")
    }
}
