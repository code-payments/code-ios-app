//
//  TrayButtonEdgeTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import Testing
@testable import FlipcashUI

/// Which tray capsules draw a separator edge, and in which appearance it resolves.
struct TrayButtonEdgeTests {

    @Test("A primary forced dark on a light tray keeps an edge in the light appearance")
    func forcedPrimaryOnLightTray() {
        #expect(TrayButtonStyle.edge(for: .primary, primary: .dark, tray: .light) == .light)
    }

    @Test("A primary forced dark on a dark tray draws no edge")
    func forcedPrimaryOnDarkTray() {
        #expect(TrayButtonStyle.edge(for: .primary, primary: .dark, tray: .dark) == nil)
    }

    @Test("A primary in the tray's own appearance draws no edge")
    func unforcedPrimary() {
        #expect(TrayButtonStyle.edge(for: .primary, primary: nil, tray: .light) == nil)
        #expect(TrayButtonStyle.edge(for: .primary, primary: nil, tray: .dark) == nil)
    }

    @Test("Secondary, destructive and swipe capsules draw no edge", arguments: [TrayAction.Role.secondary, .destructive, .swipe])
    func otherRoles(role: TrayAction.Role) {
        #expect(TrayButtonStyle.edge(for: role, primary: .dark, tray: .light) == nil)
    }
}
