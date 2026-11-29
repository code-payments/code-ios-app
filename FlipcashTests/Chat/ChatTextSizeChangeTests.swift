//
//  ChatTextSizeChangeTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
import FlipcashCore
@testable import FlipcashUI

/// A live text size change refills the transcript at the new size, not the one it is leaving.
@MainActor
@Suite("Chat transcript follows a live text size change")
struct ChatTextSizeChangeTests {

    private func bubbleHeight(_ controller: ChatViewController) async throws -> CGFloat {
        for _ in 0..<6 {
            controller.view.layoutIfNeeded()
            try await Task.sleep(for: .milliseconds(30))
        }
        let cell = try #require(controller.collectionView.cellForItem(at: IndexPath(item: 0, section: 0)) as? ChatMessageCell)
        return cell.bubbleView.bounds.height
    }

    @Test("Each switch sizes the bubble for the size switched to")
    func eachSwitch_sizesForNewCategory() async throws {
        let controller = ChatViewController()
        let scene = try #require(UIApplication.shared.connectedScenes.first as? UIWindowScene)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 390, height: 844)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        defer {
            window.isHidden = true
            window.rootViewController = nil
        }

        controller.traitOverrides.preferredContentSizeCategory = .large
        controller.update(items: [
            .message(ChatMessage(id: "1", text: "hello", sender: .other)),
        ])
        let large = try await bubbleHeight(controller)

        controller.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        let ax5 = try await bubbleHeight(controller)

        controller.traitOverrides.preferredContentSizeCategory = .large
        let backToLarge = try await bubbleHeight(controller)

        #expect(ax5 > large * 1.8, "AX5 bubble \(ax5) pt should be far taller than large \(large) pt")
        #expect(abs(backToLarge - large) < 0.5, "Back at large the bubble is \(backToLarge) pt, was \(large) pt (AX5 \(ax5) pt)")
    }
}
