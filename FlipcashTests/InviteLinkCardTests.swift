//
//  InviteLinkCardTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
import SwiftUI
@testable import Flipcash
@testable import FlipcashUI

@MainActor
@Suite("Invite link card")
struct InviteLinkCardTests {

    private static let link = URL(string: "https://app.flipcash.com/chat/invite/0123456789abcdef")!

    /// One state the card shows in the sheet.
    struct Content {
        let pill: InviteLinkCard.Pill
        let caption: String?
        let isApproving: Bool
    }

    /// The states the sheet moves to once it is open, by name: the link with its count and expiry,
    /// and Approve New Members turned on, before or after the first load ends.
    private static func resolved(_ name: String) -> Content {
        switch name {
        case "approving":
            Content(pill: .link(link), caption: InviteLinkCopy.plainLinkCaption, isApproving: true)
        case "approving while loading":
            Content(pill: .loading, caption: InviteLinkCopy.plainLinkCaption, isApproving: true)
        default:
            Content(pill: .link(link), caption: "0 joined · Expires Nov 3", isApproving: false)
        }
    }

    private static func height(of content: Content) -> CGFloat {
        let card = InviteLinkCard(
            title: InviteLinkCopy.sheetTitle(groupName: "Red Envelope Bot"),
            pill: content.pill,
            caption: content.caption,
            buttonState: .normal,
            isApproving: .constant(content.isApproving),
            onShare: {},
            onManageInvites: {},
            onClose: {}
        )
        .fixedSize(horizontal: false, vertical: true)
        .dynamicTypeSize(.large)
        let host = UIHostingController(rootView: card)
        return host.sizeThatFits(in: CGSize(width: 402, height: CGFloat.greatestFiniteMagnitude)).height
    }

    @Test(
        "The caption arriving with the link keeps the card's height",
        arguments: ["link with caption", "approving", "approving while loading"]
    )
    func captionKeepsHeight(_ name: String) {
        let loading = Self.height(of: Content(pill: .loading, caption: nil, isApproving: false))
        #expect(loading > 0)
        #expect(Self.height(of: Self.resolved(name)) == loading)
    }

    private static func components(_ color: Color, _ style: UIUserInterfaceStyle) -> (white: CGFloat, alpha: CGFloat) {
        let resolved = UIColor(color).resolvedColor(with: UITraitCollection(userInterfaceStyle: style))
        var white: CGFloat = 0
        var alpha: CGFloat = 0
        resolved.getWhite(&white, alpha: &alpha)
        return (white, alpha)
    }

    @Test("Card, pill and secondary text are dark enough to show on the light sheet")
    func lightAppearanceIsNotWhite() {
        for color in [InviteLinkCard.cardFill, InviteLinkCard.pillFill, InviteLinkCard.secondaryText] {
            #expect(Self.components(color, .light).white < 0.6)
        }
    }

    @Test("Dark keeps frame 1m's white 8%, 6% and 68%")
    func darkAppearanceMatchesFrame() {
        let expected: [(Color, CGFloat)] = [
            (InviteLinkCard.cardFill, 0.08),
            (InviteLinkCard.pillFill, 0.06),
            (InviteLinkCard.secondaryText, 0.68),
        ]
        for (color, alpha) in expected {
            let dark = Self.components(color, .dark)
            #expect(abs(dark.white - 1) < 0.01)
            #expect(abs(dark.alpha - alpha) < 0.01)
        }
    }
}
