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

    @Test("Up to the default size a control keeps its designed height and capsule", arguments: [DynamicTypeSize.xSmall, .large])
    func atOrBelowDefault_keepsDesignedHeight(_ size: DynamicTypeSize) {
        let sizing = ControlSizing(height: Metrics.buttonHeight, font: .appTextMedium, dynamicTypeSize: size)

        #expect(!sizing.grows)
        #expect(sizing.verticalPadding == 0)
        #expect(sizing.minimumHeight == Metrics.buttonHeight)
        #expect(sizing.cornerRadius == Metrics.buttonHeight / 2)
    }

    @Test("Above the default size a control carries the default inset around the larger line")
    func aboveDefault_carriesDefaultInset() {
        let defaultLine = AppFont.appTextMedium.lineHeight(at: .large)
        let largeLine = AppFont.appTextMedium.lineHeight(at: .accessibility5)
        let sizing = ControlSizing(height: Metrics.buttonHeight, font: .appTextMedium, dynamicTypeSize: .accessibility5)
        let inset = ((Metrics.buttonHeight - defaultLine) / 2).rounded(.down)

        #expect(sizing.grows)
        #expect(sizing.verticalPadding == inset)
        #expect(sizing.minimumHeight == largeLine + 2 * inset)
        #expect(sizing.cornerRadius == (largeLine + 2 * inset) / 2)
    }

    @Test("A filled button is exactly its designed height up to the default size", arguments: [DynamicTypeSize.xSmall, .large])
    func filledButton_atOrBelowDefault_isDesignedHeight(_ size: DynamicTypeSize) {
        #expect(Self.filledHeight(Self.longTitle, at: size) == Metrics.buttonHeight)
    }

    @Test("A filled button grows past its designed height for a title that wraps at AX5")
    func filledButton_atAX5_grows() {
        let oneLine = AppFont.appTextMedium.lineHeight(at: .accessibility5)

        #expect(Self.filledHeight(Self.longTitle, at: .accessibility5) > Metrics.buttonHeight)
        #expect(Self.filledHeight(Self.longTitle, at: .accessibility5) > 2 * oneLine)
    }

    @Test("The fill is a capsule around one line and keeps that radius when taller")
    func controlCapsule_keepsOneLineRadius() {
        let sizing = ControlSizing(height: Metrics.buttonHeight, font: .appTextMedium, dynamicTypeSize: .large)
        let shape = ControlCapsule(sizing)
        let oneLine = CGRect(x: 0, y: 0, width: 300, height: Metrics.buttonHeight)
        let wrapped = CGRect(x: 0, y: 0, width: 300, height: 3 * Metrics.buttonHeight)

        #expect(shape.path(in: oneLine) == Capsule().path(in: oneLine))
        #expect(shape.path(in: wrapped) == RoundedRectangle(cornerRadius: sizing.cornerRadius, style: .circular).path(in: wrapped))
    }

    /// The height of a full-width `.filled` button titled `title` on a 362 pt wide screen at `size`.
    private static func filledHeight(_ title: String, at size: DynamicTypeSize) -> CGFloat {
        let host = UIHostingController(
            rootView: Button(title) {}
                .buttonStyle(.filled)
                .environment(\.dynamicTypeSize, size)
        )
        return host.sizeThatFits(in: CGSize(width: 362, height: 4000)).height
    }
}
