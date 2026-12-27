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

    /// A record as this format is stored, with every field set but `released`. A change that breaks
    /// this test changes what a kept withdrawal reads as after an update.
    private static let frozenRecord = """
        {"amountMicros":10000000,"approvedConversionQuarks":6000000,\
        "authorization":{"amountMicros":10000000,"amountQuarks":9940000,"currency":"usd","dollarsQuarks":4000000,"enteredQuarks":10000000,"feeQuarks":500000,"fx":"1","sells":[{"netQuarks":5940000,"quarks":60000000000,"sellFeeBps":100,"soldQuarks":6000000,"source":"So11111111111111111111111111111111111111112"}],\
        "sendMicros":9940000,"signedDeliveredQuarks":{"So11111111111111111111111111111111111111112":5939000},\
        "signedFeeQuarks":{"So11111111111111111111111111111111111111112":60000},"signedHighestDeliveredQuarks":{"So11111111111111111111111111111111111111112":5941000},"signedSendQuarks":9939000,"terms":"amount_includes_fees"},\
        "currency":"usd","destination":"EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v",\
        "earlier":{"approved":{"amountMicros":9000000,"amountQuarks":9000000,"currency":"usd"},"sells":[{"approvedQuarks":1010000,"attemptID":"AAAAAAAA-0000-4000-8000-000000000002","called":true,"dollarsBefore":4000000,"finalizedAt":787999000,"fundingMaySign":true,"heldBefore":90000000000,\
        "ids":{"fundingIntentID":"BgYGBgYGBgYGBgYGBgYGBgYGBgYGBgYGBgYGBgYGBgY=","swapID":"BQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQUFBQU="},"mayLand":false,"netQuarks":990000,"quarks":1000000000,"soldQuarks":1010000,"source":"EPjFWdd5AufqSSqeM2qN1xzybapC8G4wEGGkZwyTDt1v"}]},\
        "failed":false,"id":"AAAAAAAA-0000-4000-8000-000000000001","priorApprovalSells":1,"receiveMicros":9450000,"reported":false,\
        "sells":[{"approvedQuarks":5959000,"attemptID":"AAAAAAAA-0000-4000-8000-000000000001","called":true,"dollarsBefore":4000000,"finalizedAt":788000004.25,"fundingMaySign":true,"heldBefore":90000000000,\
        "ids":{"fundingIntentID":"AgICAgICAgICAgICAgICAgICAgICAgICAgICAgICAgI=","swapID":"AQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQE="},"mayLand":false,"netQuarks":5939000,"quarks":60000000000,"soldQuarks":5959000,"source":"So11111111111111111111111111111111111111112"}],\
        "send":{"fundingMaySign":true,\
        "ids":{"fundingIntentID":"BAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQEBAQ=","swapID":"AwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwMDAwM="},"mayLand":true},"startedAt":788000000.5}
        """

    @Test("A record in the current format loads, and is written back byte for byte")
    @MainActor
    func currentRecord_keepsItsFormat() throws {
        let suite = "withdraw-stored-record-\(UUID().uuidString)"
        let defaults = try #require(UserDefaults(suiteName: suite))
        defer { defaults.removePersistentDomain(forName: suite) }
        let userID = UserID()
        defaults.set(Data(Self.frozenRecord.utf8), forKey: "withdrawV2.attempt.\(userID.uuidString)")
        let store = WithdrawSubmissionStore(userID: userID, defaults: defaults)

        let read = try #require(store.attempt)
        #expect(!store.isUnreadable)
        #expect(read.startedAt == Date(timeIntervalSinceReferenceDate: 788_000_000.5))
        #expect(read.authorization.terms == WithdrawAuthorization.amountIncludesFees)
        #expect(read.authorization.enteredQuarks == 10_000_000)
        #expect(read.authorization.netQuarks == 9_439_000)
        #expect(read.completedSells.map(\.ids.swapID) == [Data(repeating: 1, count: 32)])
        #expect(read.send?.ids.swapID == Data(repeating: 3, count: 32))
        #expect(read.send?.mayLand == true)
        #expect(read.earlier?.sells.map(\.ids.swapID) == [Data(repeating: 5, count: 32)])

        let encoder = JSONEncoder()
        encoder.outputFormatting = .sortedKeys
        #expect(String(decoding: try encoder.encode(read), as: UTF8.self) == Self.frozenRecord)
        #expect(store.save(read))
        #expect(store.attempt == read)
    }
}
