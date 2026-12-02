//
//  HeldHeadTrust.swift
//  Flipcash
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashCore

/// Which chats' held feed heads a transcript sync may plan against, after time away or a reconnect
/// has left them possibly behind the server's.
struct HeldHeadTrust: Sendable {

    /// The count of drops so far, which a feed read captures before its request goes out.
    private(set) var generation: UInt64 = 0

    // Nil until the first drop, so every head counts at launch. The store doesn't keep heads, so a
    // launch head comes from this session's feed, a GetChat, or a stream refresh, never from disk.
    private var trusted: Set<ConversationID>?

    /// Returns whether the held head of `conversationID` may stand in for asking the server.
    func counts(_ conversationID: ConversationID) -> Bool {
        trusted?.contains(conversationID) ?? true
    }

    /// Stops every held head counting until a feed read begun after this call records it.
    mutating func drop() {
        generation &+= 1
        trusted = []
    }

    /// Records the heads a feed read captured at `generation` wrote for `conversationIDs`, counting
    /// them only when no drop came between the request and its apply.
    mutating func record(_ conversationIDs: some Sequence<ConversationID>, readAt generation: UInt64) {
        guard var trusted else { return }
        if generation == self.generation {
            trusted.formUnion(conversationIDs)
        } else {
            // The stale read just overwrote these heads, including any a newer read recorded.
            trusted.subtract(conversationIDs)
        }
        self.trusted = trusted
    }
}
