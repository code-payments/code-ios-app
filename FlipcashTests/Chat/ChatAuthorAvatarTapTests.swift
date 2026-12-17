//
//  ChatAuthorAvatarTapTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
import FlipcashCore
@testable import FlipcashUI

/// Drives a windowed transcript and taps its live cells, so the routing is checked where a person
/// taps rather than on the controller's helper alone.
@Suite("Where a tap on a face or a name in a group transcript goes")
@MainActor
struct ChatAuthorAvatarTapTests {

    private let author = ChatAuthor(id: UserID(), name: "Kt")
    private let inviter = UserID()

    private var transcript: [ChatItem] {
        let text = "Ada added you"
        return [
            .systemMessage(
                id: "sys-1",
                text: text,
                serverID: MessageID(value: 1),
                userLink: SystemNoticeUserLink(range: NSRange(location: 0, length: 3), userID: inviter)
            ),
            .message(ChatMessage(
                id: "msg-2",
                serverID: MessageID(value: 2),
                text: "hi there",
                sender: .other,
                isContinuationFromPrevious: false,
                isContinuedByNext: false,
                author: author,
                isAttributedTranscript: true
            )),
        ]
    }

    private func host(_ controller: ChatViewController) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 844))
        window.rootViewController = controller
        window.makeKeyAndVisible()
        return window
    }

    private func settle(_ controller: ChatViewController) async {
        for _ in 0..<8 {
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(40))
        }
    }

    private func liveCell<Cell: UICollectionViewCell>(_ type: Cell.Type, in controller: ChatViewController) throws -> Cell {
        try #require(controller.collectionView.visibleCells.compactMap { $0 as? Cell }.first)
    }

    @Test("A face goes to the avatar handler, not the name handler")
    func face_goesToAvatarHandler() async throws {
        let controller = ChatViewController()
        var avatarTaps: [UserID] = []
        var nameTaps: [UserID] = []
        controller.onAuthorTap = { nameTaps.append($0) }
        controller.onAuthorAvatarTap = { avatarTaps.append($0) }
        let window = host(controller)
        defer { window.isHidden = true }

        controller.update(items: transcript)
        await settle(controller)

        let cell = try liveCell(ChatMessageCell.self, in: controller)
        let tap = try #require(cell.onAuthorTap)
        tap(author.id)

        #expect(avatarTaps == [author.id])
        #expect(nameTaps.isEmpty)
    }

    @Test("Without an avatar handler a face still goes to the name handler")
    func face_fallsBackToNameHandler() async throws {
        let controller = ChatViewController()
        var nameTaps: [UserID] = []
        controller.onAuthorTap = { nameTaps.append($0) }
        let window = host(controller)
        defer { window.isHidden = true }

        controller.update(items: transcript)
        await settle(controller)

        let cell = try liveCell(ChatMessageCell.self, in: controller)
        let tap = try #require(cell.onAuthorTap)
        tap(author.id)

        #expect(nameTaps == [author.id])
    }

    @Test("A name in a system line stays with the name handler")
    func systemLink_staysWithNameHandler() async throws {
        let controller = ChatViewController()
        var avatarTaps: [UserID] = []
        var nameTaps: [UserID] = []
        controller.onAuthorTap = { nameTaps.append($0) }
        controller.onAuthorAvatarTap = { avatarTaps.append($0) }
        let window = host(controller)
        defer { window.isHidden = true }

        controller.update(items: transcript)
        await settle(controller)

        let cell = try liveCell(ChatSystemMessageCell.self, in: controller)
        #expect(cell.accessibilityActivate())

        #expect(nameTaps == [inviter])
        #expect(avatarTaps.isEmpty)
    }
}
