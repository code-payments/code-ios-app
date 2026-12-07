//
//  CollectionLegPreflightTests.swift
//  FlipcashCoreTests
//

import Testing
@testable import FlipcashCore

@Suite("Collection leg preflight")
struct CollectionLegPreflightTests {

    /// One US cent, the server's minimum transfer in USD.
    private static let cent: Int64 = 10_000

    private static func verdict(
        sold: Int64,
        fee: Int64 = 0,
        native: Int64,
        pricing: CollectionLegPreflight.Pricing = .asked,
        attempt: Int = 0
    ) -> CollectionLegPreflight.Verdict {
        CollectionLegPreflight.verdict(
            soldMicros: sold,
            feeMicros: fee,
            nativeMicros: native,
            pricing: pricing,
            attempt: attempt,
            minimumMicros: cent
        )
    }

    @Test("The floor is the minimum plus a hundredth of it")
    func floor() {
        #expect(CollectionLegPreflight.floorMicros(minimumMicros: Self.cent) == 10_100)
        #expect(CollectionLegPreflight.floorMicros(minimumMicros: 1) == 1)
    }

    @Test("A leg that signs at the floor or above clears", arguments: [Int64(10_100), 10_101, 5_000_000])
    func clearsAtFloor(_ native: Int64) {
        #expect(Self.verdict(sold: native, native: native) == .clears)
    }

    @Test("A leg raised to the minimum signs under the floor, so it is raised to 10,200 with its fee scaled")
    func raisedLegRaisedPastFloor() {
        #expect(Self.verdict(sold: 10_000, fee: 100, native: 10_000) == .raise(soldMicros: 10_200, feeMicros: 102))
    }

    @Test("A leg that signs a micro under what was asked is raised by the shortfall's share plus a hundredth of the minimum")
    func lossyLegRaised() {
        // ceil(10,100 × 10,100 / 10,099) = 10,102, plus 100.
        #expect(Self.verdict(sold: 10_100, native: 10_099) == .raise(soldMicros: 10_202, feeMicros: 0))
    }

    @Test("The raise multiplies past Int64 without overflowing")
    func raiseIsWide() {
        let sold: Int64 = 1_000_000_000_000_000_000
        #expect(Self.verdict(sold: sold, native: 10_000) == .raise(soldMicros: 1_010_000_000_000_000_100, feeMicros: 0))
    }

    @Test("A leg still under the floor on its last attempt is excluded")
    func lastAttemptExcluded() {
        let last = CollectionLegPreflight.attempts - 1
        #expect(Self.verdict(sold: 10_200, native: 10_099, attempt: last) == .excluded)
    }

    @Test("A leg that signs nothing is excluded rather than raised")
    func zeroNativeExcluded() {
        #expect(Self.verdict(sold: 10_000, native: 0) == .excluded)
    }

    @Test("A leg priced at more quarks than are held clears on what is held when that is worth the floor and the leg to within half the minimum")
    func standInClears() {
        #expect(Self.verdict(sold: 10_200, native: 10_150, pricing: .standIn) == .clears)
        #expect(Self.verdict(sold: 20_000, native: 15_000, pricing: .standIn) == .clears)
    }

    @Test("A stand-in worth only the minimum is excluded, as its price can fall a micro by the time it runs")
    func standInAtMinimumExcluded() {
        #expect(Self.verdict(sold: 10_000, native: 10_000, pricing: .standIn) == .excluded)
    }

    @Test("A leg priced at more quarks than are held isn't drained for less than it was worth")
    func standInWorthLessThanLegExcluded() {
        // A $10 leg against 500,000 quarks held, worth $0.50.
        #expect(Self.verdict(sold: 10_000_000, native: 500_000, pricing: .standIn) == .excluded)
        // Worth under a cent.
        #expect(Self.verdict(sold: 10_000_000, native: 3_000, pricing: .standIn) == .excluded)
    }

    @Test("A stand-in is never raised: more can't be sold")
    func standInNeverRaised() {
        #expect(Self.verdict(sold: 10_000, native: 10_099, pricing: .standIn, attempt: 0) == .excluded)
    }

    @Test("A leg selling all its source holds clears at the floor even when worth less than planned")
    func drainClears() {
        #expect(Self.verdict(sold: 20_000, native: 10_100, pricing: .drain) == .clears)
        #expect(Self.verdict(sold: 5_000_000, native: 4_990_000, pricing: .drain) == .clears)
    }

    @Test("A leg selling all its source holds under the floor is excluded, never raised")
    func drainUnderFloorExcluded() {
        #expect(Self.verdict(sold: 10_000, native: 10_000, pricing: .drain) == .excluded)
        #expect(Self.verdict(sold: 7_000, native: 7_000, pricing: .drain, attempt: 0) == .excluded)
    }
}

@Suite("Collection funding exclusion")
struct CollectionFundingExclusionTests {

    private static let exclusion = CollectionFundingExclusion(
        amountMicros: 10_000_000,
        currency: .usd,
        paying: "dollars",
        sources: ["al": 20_000_000]
    )

    private static func al(_ micros: Int64) -> [CollectionFundingBalance] {
        [
            CollectionFundingBalance(id: "dollars", fiatMicros: 4_000_000, sellFeeBps: 0),
            CollectionFundingBalance(id: "al", fiatMicros: micros, sellFeeBps: 100),
        ]
    }

    @Test("A source funding excluded is left out for the same amount, currency and paying currency")
    func leavesOutExcluded() {
        #expect(Self.exclusion.leftOut(amountMicros: 10_000_000, currency: .usd, paying: "dollars", balances: Self.al(20_000_000)) == ["al"])
    }

    @Test("A source that held less when excluded and holds no more now stays left out")
    func smallerStaysOut() {
        #expect(Self.exclusion.leftOut(amountMicros: 10_000_000, currency: .usd, paying: "dollars", balances: Self.al(19_000_000)) == ["al"])
    }

    @Test("A source that has grown since it was excluded is planned again")
    func grownPlannedAgain() {
        #expect(Self.exclusion.leftOut(amountMicros: 10_000_000, currency: .usd, paying: "dollars", balances: Self.al(20_000_001)).isEmpty)
    }

    @Test("Another amount, currency or paying currency leaves nothing out")
    func otherRequestLeavesNothingOut() {
        let balances = Self.al(20_000_000)
        #expect(Self.exclusion.leftOut(amountMicros: 10_000_001, currency: .usd, paying: "dollars", balances: balances).isEmpty)
        #expect(Self.exclusion.leftOut(amountMicros: 10_000_000, currency: .cad, paying: "dollars", balances: balances).isEmpty)
        #expect(Self.exclusion.leftOut(amountMicros: 10_000_000, currency: .usd, paying: "al", balances: balances).isEmpty)
    }
}
