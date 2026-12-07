//
//  CollectionFundingStoreHoldTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// How the per-user store reads Access Key holds back.
@Suite("Collection funding store Access Key holds")
@MainActor
struct CollectionFundingStoreHoldTests {

    private let userID = UUID()
    private let defaults = UserDefaults(suiteName: "CollectionFundingStoreHoldTests.\(UUID().uuidString)")!

    private var holdsKey: String { "collectionFunding.accessKeyHolds.\(userID.uuidString)" }

    private func hold(account: String, requestID: Data) -> AccessKeyHold {
        AccessKeyHold(
            account: account,
            requestID: requestID,
            start: Date(timeIntervalSince1970: 1_800_000_000),
            anchor: Date(timeIntervalSince1970: 1_800_000_000),
            cursor: nil,
            charge: .authorized,
            resolvedAt: nil,
            resolution: nil
        )
    }

    @Test("A stored hold for the account that doesn't decode is removed and read as no hold, leaving the account's other holds")
    func undecodableHold_removedAsNoHold() throws {
        let account = PublicKey.mock.base58
        let store = CollectionFundingStore(userID: userID, defaults: defaults)
        let kept = hold(account: account, requestID: Data([0x02]))
        store.setAccessKeyHold(kept)
        var stored = try #require(defaults.dictionary(forKey: holdsKey) as? [String: Data])
        stored["\(account)|01"] = Data("not json".utf8)
        defaults.set(stored, forKey: holdsKey)

        let holds = try store.accessKeyHolds(account: account)

        #expect(holds == [kept])
        let after = try #require(defaults.dictionary(forKey: holdsKey) as? [String: Data])
        #expect(after["\(account)|01"] == nil)
        #expect(after.count == 1)
    }

    @Test("A stored hold for another account that doesn't decode leaves this account's read intact")
    func undecodableHoldOfAnotherAccount_ignored() throws {
        let account = PublicKey.mock.base58
        let store = CollectionFundingStore(userID: userID, defaults: defaults)
        store.setAccessKeyHold(hold(account: account, requestID: Data([1])))
        var stored = try #require(defaults.dictionary(forKey: holdsKey) as? [String: Data])
        stored["\(PublicKey.usdcAuthority.base58)|02"] = Data("not json".utf8)
        defaults.set(stored, forKey: holdsKey)

        #expect(try store.accessKeyHolds(account: account).map(\.requestID) == [Data([1])])
    }

    @Test("ak-hold-04: a stored entry that isn't data is dropped, and a later write keeps the readable holds")
    func nonDataEntry_writeKeepsReadableHolds() throws {
        let account = PublicKey.mock.base58
        let store = CollectionFundingStore(userID: userID, defaults: defaults)
        let kept = hold(account: account, requestID: Data([0x01]))
        let other = hold(account: PublicKey.usdcAuthority.base58, requestID: Data([0x03]))
        store.setAccessKeyHold(kept)
        store.setAccessKeyHold(other)
        var stored = try #require(defaults.dictionary(forKey: holdsKey))
        stored["\(account)|02"] = "not data"
        defaults.set(stored, forKey: holdsKey)

        let added = hold(account: account, requestID: Data([0x04]))
        store.setAccessKeyHold(added)

        #expect(try Set(store.accessKeyHolds(account: account).map(\.requestID)) == [kept.requestID, added.requestID])
        #expect(try store.accessKeyHolds(account: other.account) == [other])
    }

    @Test("A holds entry of the wrong type fails the read")
    func wrongTypeContainer_throws() {
        defaults.set("not a dictionary", forKey: holdsKey)
        let store = CollectionFundingStore(userID: userID, defaults: defaults)

        #expect(throws: (any Error).self) {
            try store.accessKeyHolds(account: PublicKey.mock.base58)
        }
    }
}
