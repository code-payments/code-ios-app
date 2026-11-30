//
//  ControlSizingTests.swift
//  FlipcashTests
//

import Testing
import UIKit
import SwiftUI
@testable import FlipcashUI

@MainActor
@Suite("Control sizing across text sizes")
struct ControlSizingTests {

    private static let longTitle = "Create a New Account With a Longer Title"

    nonisolated private static let sizes: [DynamicTypeSize] = [.xSmall, .large, .xxxLarge, .accessibility5]

    @Test("Up to the default size a control keeps its designed height", arguments: [DynamicTypeSize.xSmall, .large])
    func atOrBelowDefault_keepsDesignedHeight(_ size: DynamicTypeSize) {
        let sizing = ControlSizing(height: Metrics.buttonHeightThin, font: .appTextMedium, dynamicTypeSize: size)

        #expect(!sizing.grows)
        #expect(sizing.verticalPadding == 0)
        #expect(sizing.minimumHeight == Metrics.buttonHeightThin)
    }

    @Test("Above the default size a control carries the default inset around the larger line")
    func aboveDefault_carriesDefaultInset() {
        let defaultLine = AppFont.appTextMedium.lineHeight(at: .large)
        let largeLine = AppFont.appTextMedium.lineHeight(at: .accessibility5)
        let sizing = ControlSizing(height: Metrics.buttonHeightThin, font: .appTextMedium, dynamicTypeSize: .accessibility5)
        let inset = ((Metrics.buttonHeightThin - defaultLine) / 2).rounded(.down)

        #expect(sizing.grows)
        #expect(sizing.verticalPadding == inset)
        #expect(sizing.minimumHeight == largeLine + 2 * inset)
    }

    @Test("A filled or subtle button keeps its designed height at every text size", arguments: sizes)
    func capsuleButtons_keepDesignedHeight(_ size: DynamicTypeSize) {
        #expect(Self.height(of: .filled, Self.longTitle, at: size) == Metrics.buttonHeight)
        #expect(Self.height(of: .filledCompact, Self.longTitle, at: size) == Metrics.buttonHeightThin)
        #expect(Self.height(of: .subtle, Self.longTitle, at: size) == Metrics.buttonHeight)
        #expect(Self.height(of: .subtleCompact, Self.longTitle, at: size) == Metrics.buttonHeightThin)
    }

    @Test("A text link keeps its designed height at the default size and grows for a title that wraps at AX5")
    func textLink_growsAboveDefault() {
        #expect(Self.height(of: .textLink, "Cancel", at: .large) == Metrics.buttonHeightThin)
        #expect(Self.height(of: .textLink, Self.longTitle, at: .accessibility5) > 2 * AppFont.appTextMedium.lineHeight(at: .accessibility5))
    }

    /// The height of a full-width button in `style` titled `title` on a 362 pt wide screen at `size`.
    private static func height<S: ButtonStyle>(of style: S, _ title: String, at size: DynamicTypeSize) -> CGFloat {
        let host = UIHostingController(
            rootView: Button(title) {}
                .buttonStyle(style)
                .environment(\.dynamicTypeSize, size)
        )
        return host.sizeThatFits(in: CGSize(width: 362, height: 4000)).height
    }
}
