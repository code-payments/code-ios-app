//
//  AppearanceThemeSegmentsTests.swift
//  FlipcashTests
//

import SwiftUI
import Testing
import UIKit
@testable import Flipcash
@testable import FlipcashUI

/// The Appearance tray's picker marks the pick by more than the glass thumb.
@MainActor
@Suite("Appearance theme segments", .serialized)
struct AppearanceThemeSegmentsTests {

    @Test("The picked segment's title is semibold in the main text colour and the others regular in the secondary one, in light and dark")
    func pickedSegmentStandsOut() async throws {
        let host = TrayPresentationHost(.appearance)
        defer { host.tearDown() }
        try await host.present()
        let control = try host.picker()
        let picked = try #require(control.titleTextAttributes(for: .selected), "The picked title has the control's default style")
        let others = try #require(control.titleTextAttributes(for: .normal), "The other titles have the control's default style")
        let pickedFont = try #require(picked[.font] as? UIFont)
        let othersFont = try #require(others[.font] as? UIFont)
        // The control's own title size, so the titles fit the 34pt control as they did.
        #expect(pickedFont.pointSize == 13 && othersFont.pointSize == 13)
        #expect(pickedFont.weight == .semibold, "Picked title weighs \(pickedFont.weight.rawValue)")
        #expect(othersFont.weight == .regular, "Other titles weigh \(othersFont.weight.rawValue)")

        let pickedColor = try #require(picked[.foregroundColor] as? UIColor)
        let othersColor = try #require(others[.foregroundColor] as? UIColor)
        for style in [UIUserInterfaceStyle.light, .dark] {
            let traits = UITraitCollection(userInterfaceStyle: style)
            #expect(pickedColor.resolvedColor(with: traits) == UIColor(Color.textMain).resolvedColor(with: traits), "\(style.rawValue)")
            #expect(othersColor.resolvedColor(with: traits) == UIColor(Color.textSecondary).resolvedColor(with: traits), "\(style.rawValue)")
        }

        // The styles belong to the segment's state, so they follow a new pick.
        try host.pick(.dark)
        #expect(control.selectedSegmentIndex == AppearanceTheme.allCases.firstIndex(of: .dark))
        #expect(control.titleTextAttributes(for: .selected)?[.font] as? UIFont == pickedFont)
    }
}

private extension UIFont {
    var weight: UIFont.Weight {
        let traits = fontDescriptor.object(forKey: .traits) as? [UIFontDescriptor.TraitKey: Any]
        return UIFont.Weight((traits?[.weight] as? CGFloat) ?? 0)
    }
}
