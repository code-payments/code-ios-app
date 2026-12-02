//
//  BatchAdvancePointerMappingTests.swift
//  FlipcashCoreTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import Foundation
import FlipcashAPI
@testable import FlipcashCore

@Suite("BatchAdvancePointer request and response mapping")
struct BatchAdvancePointerMappingTests {

    private let chatA = ConversationID(data: Data(repeating: 1, count: 32))
    private let chatB = ConversationID(data: Data(repeating: 2, count: 32))

    private func response(
        _ result: Flipcash_Messaging_V1_BatchAdvancePointerResponse.Result,
        _ results: [Flipcash_Messaging_V1_AdvancePointerResponse.Result]
    ) -> Flipcash_Messaging_V1_BatchAdvancePointerResponse {
        .with {
            $0.result = result
            $0.results = results
        }
    }

    @Test("Each advance carries its chat, pointer type and message")
    func advanceProto() {
        let delivered = PointerAdvance(conversationID: chatA, kind: .delivered, messageID: MessageID(value: 7)).proto
        let read = PointerAdvance(conversationID: chatB, kind: .read, messageID: MessageID(value: 9)).proto

        #expect(delivered.chatID == chatA.proto)
        #expect(delivered.pointerType == .delivered)
        #expect(delivered.newValue.value == 7)
        #expect(read.chatID == chatB.proto)
        #expect(read.pointerType == .read)
        #expect(read.newValue.value == 9)
    }

    @Test("OK maps each result in request order")
    func okMapsResultsInOrder() throws {
        let results = try ChatMessagingService.batchAdvancePointerResult(
            response(.ok, [.ok, .messageNotFound, .denied]),
            advanceCount: 3
        ).get()

        #expect(results.count == 3)
        #expect((try? results[0].get()) != nil)
        #expect(throws: ErrorAdvancePointer.messageNotFound) { try results[1].get() }
        #expect(throws: ErrorAdvancePointer.denied) { try results[2].get() }
    }

    @Test("An unrecognized per-advance result maps to unknown")
    func unrecognizedAdvanceResult() throws {
        let results = try ChatMessagingService.batchAdvancePointerResult(
            response(.ok, [.UNRECOGNIZED(42)]),
            advanceCount: 1
        ).get()

        #expect(throws: ErrorAdvancePointer.unknown) { try results[0].get() }
    }

    @Test("OK with a result count that differs from the request fails as unknown", arguments: [0, 2])
    func okWithMismatchedCount(advanceCount: Int) {
        #expect(throws: ErrorBatchAdvancePointer.unknown) {
            try ChatMessagingService.batchAdvancePointerResult(response(.ok, [.ok]), advanceCount: advanceCount).get()
        }
    }

    @Test("An unrecognized batch result fails as unknown")
    func unrecognizedBatchResult() {
        #expect(throws: ErrorBatchAdvancePointer.unknown) {
            try ChatMessagingService.batchAdvancePointerResult(response(.UNRECOGNIZED(1), []), advanceCount: 0).get()
        }
    }
}
