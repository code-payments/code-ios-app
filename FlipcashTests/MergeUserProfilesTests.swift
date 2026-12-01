//
//  MergeUserProfilesTests.swift
//  FlipcashTests
//

import Foundation
import FlipcashCore
import FlipcashStore
import Testing

@Suite("Database.mergeUserProfiles")
struct MergeUserProfilesTests {

    private func makeDatabase() throws -> Database {
        try Database(url: FileManager.default.temporaryDirectory
            .appendingPathComponent("merge-user-profiles-\(UUID().uuidString).sqlite"))
    }

    private let fee = FiatAmount(value: 5, currency: .usd)

    private func full(_ userID: UserID, name: String) -> Profile {
        Profile(
            displayName: name,
            phone: Optional<Phone>.none,
            email: nil,
            userID: userID,
            username: Username("old"),
            minDmChatInitFee: fee,
            bio: "Mathematician",
            coverPicture: ProfilePicture(blobID: .mock, thumbnailBlobID: .mock)
        )
    }

    private func partial(_ userID: UserID, name: String) -> Profile {
        Profile(displayName: name, phone: Optional<Phone>.none, email: nil, userID: userID, username: Username("ada"))
    }

    @Test("A partial profile updates the name and keeps the cached bio, cover and DM fee")
    func merge_keepsFieldsThePartialDoesNotCarry() throws {
        let database = try makeDatabase()
        let userID = UserID()
        try database.upsertUserProfile(full(userID, name: "Old"), userID: userID)

        try database.mergeUserProfiles([userID: partial(userID, name: "Ada")])

        let stored = try #require(try database.getUserProfile(userID: userID))
        #expect(stored.displayName == "Ada")
        #expect(stored.username == Username("ada"))
        #expect(stored.bio == "Mathematician")
        #expect(stored.minDmChatInitFee == fee)
        #expect(stored.coverPicture != nil)
    }

    @Test("A user with no cached row is stored as the partial profile")
    func merge_newUser_inserted() throws {
        let database = try makeDatabase()
        let userID = UserID()

        try database.mergeUserProfiles([userID: partial(userID, name: "Ada")])

        let stored = try #require(try database.getUserProfile(userID: userID))
        #expect(stored.displayName == "Ada")
        #expect(stored.minDmChatInitFee == nil)
    }

    @Test("A cached user the batch doesn't name is left as is")
    func merge_userNotInBatch_untouched() throws {
        let database = try makeDatabase()
        let (cached, fetched) = (UserID(), UserID())
        try database.upsertUserProfile(full(cached, name: "Grace"), userID: cached)

        try database.mergeUserProfiles([fetched: partial(fetched, name: "Ada")])

        let stored = try #require(try database.getUserProfile(userID: cached))
        #expect(stored.displayName == "Grace")
        #expect(stored.bio == "Mathematician")
        #expect(stored.minDmChatInitFee == fee)
    }
}
