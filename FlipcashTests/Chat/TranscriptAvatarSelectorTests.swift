//
//  TranscriptAvatarSelectorTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
import FlipcashCore
@testable import FlipcashUI

/// The gutter face is the only way into the group avatar tray, and a UI driver reaches it by id,
/// since its label repeats the name label above the bubble. Dropping the id, the button trait or
/// the activation path fails here; Android pins the same selector in `TranscriptAvatarSelectorTest`.
@Suite("The gutter face as a UI selector")
@MainActor
struct TranscriptAvatarSelectorTests {

    private let author = ChatAuthor(id: UserID(), name: "Noah Parker")

    private func cell(sender: ChatMessage.Sender, author: ChatAuthor?) -> ChatMessageCell {
        let cell = ChatMessageCell(frame: CGRect(x: 0, y: 0, width: 320, height: 120))
        cell.configure(
            with: ChatMessage(
                id: "1",
                text: "hello",
                sender: sender,
                isContinuationFromPrevious: false,
                isContinuedByNext: false,
                author: author,
                isAttributedTranscript: true
            ),
            maxWidth: 250
        )
        cell.layoutIfNeeded()
        return cell
    }

    /// The visible accessibility elements under `view` carrying the gutter face's id.
    private func faces(in view: UIView) -> [UIView] {
        var found: [UIView] = []
        func walk(_ view: UIView) {
            guard !view.isHidden else { return }
            if view.isAccessibilityElement, view.accessibilityIdentifier == ChatColumnCell.authorAvatarIdentifier {
                found.append(view)
            }
            view.subviews.forEach(walk)
        }
        walk(view)
        return found
    }

    @Test("Another member's face is matchable by id, named, a button, and opens them")
    func otherMembersFace_isMatchableAndOpensThem() throws {
        let cell = self.cell(sender: .other, author: author)
        var tapped: [UserID] = []
        cell.onAuthorTap = { tapped.append($0) }

        let face = try #require(faces(in: cell).first)
        #expect(faces(in: cell).count == 1)
        #expect(face.accessibilityLabel == "Noah Parker")
        #expect(face.accessibilityTraits.contains(.button))
        #expect(face.gestureRecognizers?.contains { $0 is UITapGestureRecognizer && $0.isEnabled } == true)

        #expect(face.accessibilityActivate())
        #expect(tapped == [author.id])
    }

    @Test("Your own row draws no face to match")
    func ownRow_hasNoFaceToMatch() {
        let cell = self.cell(sender: .me, author: nil)
        #expect(faces(in: cell).isEmpty)
    }
}
