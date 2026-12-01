//
//  ServerMentionSearchProfileCacheTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
import FlipcashStore
@testable import Flipcash

/// What a mention suggestion's profile does to the profile already cached for that user.
@Suite("ServerMentionSearch profile cache")
struct ServerMentionSearchProfileCacheTests {

    private let fee = FiatAmount(value: 5, currency: .usd)

    @Test("A suggestion's profile updates the name and keeps the cached bio, cover and DM fee")
    func profileCache_suggestion_keepsFieldsItDoesNotCarry() throws {
        let database = try Database(url: FileManager.default.temporaryDirectory
            .appendingPathComponent("mention-profile-cache-\(UUID().uuidString).sqlite"))
        let userID = UserID()
        try database.upsertUserProfile(Profile(
            displayName: "Old",
            phone: Optional<Phone>.none,
            email: nil,
            userID: userID,
            username: Username("old"),
            minDmChatInitFee: fee,
            bio: "Mathematician",
            coverPicture: ProfilePicture(blobID: .mock, thumbnailBlobID: .mock)
        ), userID: userID)
        // `Chat.GetMentionSuggestions` embeds a profile with no bio or cover, and no DM fee here.
        let suggested = Profile(displayName: "Ada", phone: Optional<Phone>.none, email: nil, userID: userID, username: Username("ada"))

        try ServerMentionSearch.profileCache(in: database)(suggested, userID)

        let stored = try #require(try database.getUserProfile(userID: userID))
        #expect(stored.displayName == "Ada")
        #expect(stored.username == Username("ada"))
        #expect(stored.bio == "Mathematician")
        #expect(stored.coverPicture != nil)
        #expect(stored.minDmChatInitFee == fee)
    }
}
