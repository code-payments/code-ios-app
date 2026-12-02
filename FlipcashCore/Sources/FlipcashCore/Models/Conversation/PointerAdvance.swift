//
//  PointerAdvance.swift
//  FlipcashCore
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import FlipcashAPI

/// One move of the user's delivered or read pointer in a chat to a message, as sent in a batch advance.
public struct PointerAdvance: Hashable, Sendable {

    /// Which of the user's pointers in the chat moves.
    public enum Kind: Hashable, Sendable {
        case delivered
        case read
    }

    public let conversationID: ConversationID
    public let kind: Kind
    public let messageID: MessageID

    public init(conversationID: ConversationID, kind: Kind, messageID: MessageID) {
        self.conversationID = conversationID
        self.kind = kind
        self.messageID = messageID
    }

    var proto: Flipcash_Messaging_V1_BatchAdvancePointerRequest.Advance {
        .with {
            $0.chatID = conversationID.proto
            $0.pointerType = switch kind {
            case .delivered: .delivered
            case .read: .read
            }
            $0.newValue = messageID.proto
        }
    }
}
