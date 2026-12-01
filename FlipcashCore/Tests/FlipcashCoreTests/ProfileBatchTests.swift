//
//  ProfileBatchTests.swift
//  FlipcashCore
//

import Foundation
import Testing
@testable import FlipcashCore

@Suite("ProfileBatch")
struct ProfileBatchTests {

    private enum Unreachable: Error { case offline }

    private func profile(_ userID: UserID, name: String = "Ada") -> Profile {
        Profile(displayName: name, phone: Optional<Phone>.none, email: nil, userID: userID)
    }

    @Test("101 users go out in two requests of 100 and 1")
    func requests_101Users_twoRequests() {
        let userIDs = (0..<101).map { _ in UserID() }

        let requests = ProfileBatch.requests(for: userIDs)

        #expect(requests.map(\.count) == [100, 1])
        #expect(requests.flatMap { $0 } == userIDs)
    }

    @Test("Repeats are dropped, keeping first-seen order")
    func requests_repeats_dropped() {
        let (a, b, c) = (UserID(), UserID(), UserID())

        #expect(ProfileBatch.requests(for: [a, b, a, c, b]) == [[a, b, c]])
    }

    @Test("Nothing to ask about makes no request")
    func fetch_noUsers_noRequest() async {
        var calls = 0

        let batch = await ProfileBatch.fetch([UserID]()) { _ in
            calls += 1
            return []
        }

        #expect(calls == 0)
        #expect(batch.profiles.isEmpty)
    }

    @Test("Profiles are matched by the user id they carry, not their position")
    func fetch_matchesByUserID() async {
        let (a, b, unknown) = (UserID(), UserID(), UserID())

        // The server leaves `unknown` out and answers in its own order.
        let batch = await ProfileBatch.fetch([a, unknown, b]) { _ in
            [profile(b, name: "Grace"), profile(a, name: "Ada")]
        }

        #expect(batch.profiles[a]?.displayName == "Ada")
        #expect(batch.profiles[b]?.displayName == "Grace")
        #expect(batch.profiles[unknown] == nil)
        #expect(batch.failed.isEmpty)
    }

    @Test("A failed request marks its users failed and the next request still runs")
    func fetch_failedRequest_marksItsUsersAndContinues() async {
        let userIDs = (0..<101).map { _ in UserID() }
        var calls = 0

        let batch = await ProfileBatch.fetch(userIDs) { request in
            calls += 1
            if calls == 1 { throw Unreachable.offline }
            return request.map { profile($0) }
        }

        #expect(calls == 2)
        #expect(batch.failed == Set(userIDs.prefix(100)))
        #expect(Set(batch.profiles.keys) == [userIDs[100]])
        #expect(batch.error is Unreachable)
    }

    @Test("A profile for a user nobody asked about is dropped")
    func fetch_unaskedProfile_dropped() async {
        let (asked, stray) = (UserID(), UserID())

        let batch = await ProfileBatch.fetch([asked]) { _ in [profile(asked), profile(stray)] }

        #expect(Set(batch.profiles.keys) == [asked])
    }
}

@Suite("Profile.merging(partial:)")
struct ProfileMergeTests {

    @Test("A partial profile replaces the fields it carries and keeps the rest")
    func merging_partial_keepsFieldsItDoesNotCarry() throws {
        let userID = UserID()
        let fee = FiatAmount(value: 5, currency: .usd)
        let cached = Profile(
            displayName: "Old",
            phone: Optional<Phone>.none,
            email: "ada@example.com",
            profilePicture: ProfilePicture(blobID: .mock, thumbnailBlobID: .mock),
            joinedAt: Date(timeIntervalSince1970: 1),
            tipCardCustomization: TipCardCustomization(colorHex: "#000000"),
            userID: userID,
            username: Username("old"),
            minDmChatInitFee: fee,
            isUsernameAutoAssigned: true,
            bio: "Mathematician",
            coverPicture: ProfilePicture(blobID: .mock, thumbnailBlobID: .mock),
            isEmailAddressVerified: true
        )
        let newPicture = ProfilePicture(blobID: ID(uuid: UUID()), thumbnailBlobID: ID(uuid: UUID()))
        let partial = Profile(
            displayName: "Ada",
            phone: Optional<Phone>.none,
            email: nil,
            profilePicture: newPicture,
            joinedAt: Date(timeIntervalSince1970: 2),
            tipCardCustomization: TipCardCustomization(colorHex: "#FFFFFF"),
            userID: userID,
            username: Username("ada")
        )

        let merged = cached.merging(partial: partial)

        #expect(merged.displayName == "Ada")
        #expect(merged.username == (try Username("ada")))
        #expect(merged.profilePicture == newPicture)
        #expect(merged.joinedAt == Date(timeIntervalSince1970: 2))
        #expect(merged.tipCardCustomization?.colorHex == "#FFFFFF")
        #expect(merged.bio == "Mathematician")
        #expect(merged.minDmChatInitFee == fee)
        #expect(merged.coverPicture == cached.coverPicture)
        #expect(merged.email == "ada@example.com")
        #expect(merged.isUsernameAutoAssigned)
        #expect(merged.isEmailAddressVerified)
        #expect(merged.userID == userID)
    }
}
