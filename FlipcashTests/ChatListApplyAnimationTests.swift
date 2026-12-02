//
//  ChatListApplyAnimationTests.swift
//  FlipcashTests
//

import Testing
import SwiftUI
@testable import Flipcash

@MainActor
@Suite("Chat list apply animation")
struct ChatListApplyAnimationTests {

    @Test("A feed read moves a chat to its new place with the default animation")
    func feedApply_animates() {
        let transaction = ConversationController.transaction(for: .feed)
        #expect(!transaction.disablesAnimations)
        #expect(transaction.animation == .default)
    }

    @Test("The disk cache and the foreground reload seat the list without animation",
          arguments: [ConversationController.ListApply.cache, .foreground])
    func offscreenApply_doesNotAnimate(_ apply: ConversationController.ListApply) {
        let transaction = ConversationController.transaction(for: apply)
        #expect(transaction.disablesAnimations)
        #expect(transaction.animation == nil)
    }
}
