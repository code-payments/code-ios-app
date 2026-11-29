//
//  TabBarLargeContentImageTests.swift
//  FlipcashTests
//

import Testing
import UIKit
@testable import Flipcash

@MainActor
@Suite("Tab bar Large Content Viewer image")
struct TabBarLargeContentImageTests {

    @Test("the viewer image is a template the viewer tints", arguments: HomeTab.allCases)
    func image_isTemplate(tab: HomeTab) {
        #expect(TabBarItemStyle.largeContentImage(for: tab).renderingMode == .alwaysTemplate)
    }

    @Test("the viewer image outsizes the bar's own item image", arguments: HomeTab.allCases)
    func image_outsizesBarImage(tab: HomeTab) {
        let viewer = TabBarItemStyle.largeContentImage(for: tab)
        let bar = TabBarItemStyle.itemImages(for: tab, profile: nil, badged: nil, colorScheme: .light).selected

        #expect(viewer.size.width > bar.size.width)
        #expect(viewer.size.height > bar.size.height)
    }
}
