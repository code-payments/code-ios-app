//
//  WithdrawV2ReviewNotedTests.swift
//  FlipcashTests
//

import Foundation
import Testing
import FlipcashCore
@testable import Flipcash

/// A review hands the kept withdrawal's note, taken before it read its balances, to the swipe it
/// submits (B10), so the swipe can tell a review made after the kept sales from one made before.
@MainActor
@Suite("Withdraw v2 review noted")
struct WithdrawV2ReviewNotedTests {

    private static func note(_ attemptID: String) -> WithdrawInterruptedSwipe.Noted {
        .init(attemptID: attemptID, sales: [.init(source: "jeffy", state: .finished)])
    }

    private final class Sink {
        var submitted: [WithdrawReviewedTerms] = []
    }

    @Test("The note a review opened with goes out on its swipe")
    func openingNote() async throws {
        let sink = Sink()
        let model = WithdrawReviewModel(
            amountMicros: 5_000_000,
            address: .mock,
            funds: WithdrawFunds.dollarsOnly,
            noted: Self.note("A"),
            onSubmit: { terms, _ in sink.submitted.append(terms) }
        )

        try await model.commitSwipe(arm: model.swipeArm)

        #expect(sink.submitted.count == 1)
        #expect(sink.submitted.first?.noted == Self.note("A"))
    }

    @Test("A review with no note submits none")
    func noNote() async throws {
        let sink = Sink()
        let model = WithdrawReviewModel(
            amountMicros: 5_000_000,
            address: .mock,
            funds: WithdrawFunds.dollarsOnly,
            onSubmit: { terms, _ in sink.submitted.append(terms) }
        )

        try await model.commitSwipe(arm: model.swipeArm)

        #expect(sink.submitted.first?.noted == nil)
    }

    @Test("A requote notes the withdrawal before its load runs, not after it returns")
    func requoteNotesBeforeLoad() async throws {
        let sink = Sink()
        var current: WithdrawInterruptedSwipe.Noted? = Self.note("A")
        let model = WithdrawReviewModel(
            amountMicros: 5_000_000,
            address: .mock,
            funds: WithdrawFunds.dollarsOnly,
            noted: current,
            keptNote: { current },
            onSubmit: { terms, _ in sink.submitted.append(terms) }
        )

        await model.requote {
            // A sale finalized while the balances were read: the record moved on to B.
            current = Self.note("B")
            return WithdrawFunds.dollarsOnly
        }
        try await model.commitSwipe(arm: model.swipeArm)

        #expect(sink.submitted.first?.noted == Self.note("A"))
    }

    @Test("A failed requote leaves the swipe refused, so no note from the old funds goes out")
    func failedRequoteSubmitsNothing() async throws {
        struct Down: Error {}
        let sink = Sink()
        var current: WithdrawInterruptedSwipe.Noted? = Self.note("A")
        let model = WithdrawReviewModel(
            amountMicros: 5_000_000,
            address: .mock,
            funds: WithdrawFunds.dollarsOnly,
            noted: current,
            keptNote: { current },
            onSubmit: { terms, _ in sink.submitted.append(terms) }
        )

        current = Self.note("B")
        await model.requote { throw Down() }

        #expect(model.refusal == .rateUnavailable)
        await #expect(throws: WithdrawReviewModel.SwipeRefused.self) {
            try await model.commitSwipe(arm: model.swipeArm)
        }
        #expect(sink.submitted.isEmpty)
    }
}
