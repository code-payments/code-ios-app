import Foundation
import Testing
@testable import Flipcash
@testable import FlipcashCore

/// What a build installed before the Withdraw v2 send-versus-amount split left in `UserDefaults`
/// still reads, and reads as untagged.
@Suite("Withdraw v2 stored record")
struct WithdrawV2StoredRecordTests {

    /// The keys the split added to an authorization.
    private static let newKeys = ["enteredQuarks", "sendMicros", "terms"]

    @Test("A record stored without the new fields reads, as untagged, with its send unchanged")
    @MainActor
    func legacyRecord_readsAsUntagged() throws {
        let funds = WithdrawFunds.mixed
        let attempt = try WithdrawFunds.kept(funds, startedAt: Date(timeIntervalSince1970: 1_000))
        // The record a current build keeps is tagged and carries the entered amount apart from the send.
        #expect(attempt.authorization.terms == WithdrawAuthorization.amountIncludesFees)
        #expect(attempt.authorization.enteredQuarks != nil)

        // Strip the keys an installed build never wrote.
        var object = try #require(JSONSerialization.jsonObject(with: JSONEncoder().encode(attempt)) as? [String: Any])
        var authorization = try #require(object["authorization"] as? [String: Any])
        for key in Self.newKeys {
            #expect(authorization[key] != nil, "\(key) should be written by a current build")
            authorization[key] = nil
        }
        object["authorization"] = authorization
        let legacy = try JSONSerialization.data(withJSONObject: object)

        let suite = "withdraw-stored-record-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let userID = UserID()
        defaults.set(legacy, forKey: "withdrawV2.attempt.\(userID.uuidString)")
        let store = WithdrawSubmissionStore(userID: userID, defaults: defaults)

        let read = try #require(store.attempt)
        #expect(!store.isUnreadable)
        #expect(read.authorization.terms == nil)
        #expect(read.authorization.enteredQuarks == nil)
        #expect(read.authorization.sendMicros == nil)
        // An untagged record's `amountQuarks` is the send, so its protection is what an installed build had.
        #expect(read.authorization.amountQuarks == attempt.authorization.amountQuarks)
        #expect(read.authorization.netQuarks == attempt.authorization.netQuarks)
        #expect(read.id == attempt.id)
    }
}
