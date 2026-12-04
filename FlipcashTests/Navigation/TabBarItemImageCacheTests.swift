//
//  TabBarItemImageCacheTests.swift
//  FlipcashTests
//

import Testing
import UIKit
@testable import Flipcash

@MainActor
@Suite("Tab bar item image cache")
struct TabBarItemImageCacheTests {

    @Test("the same inputs return the images already drawn")
    func sameInputs_reuseImages() {
        let first = TabBarItemStyle.itemImages(for: .chat, profile: nil, badged: nil, colorScheme: .light)
        let second = TabBarItemStyle.itemImages(for: .chat, profile: nil, badged: nil, colorScheme: .light)

        #expect(first.normal === second.normal)
        #expect(first.selected === second.selected)
    }

    @Test("alternating colour schemes keeps each scheme's images")
    func colorScheme_alternating_keepsEach() throws {
        let badge = try #require(TabBarBadgedIcon.itemImages(for: .chat, count: 2))
        let light = TabBarItemStyle.itemImages(for: .chat, profile: nil, badged: badge, colorScheme: .light)
        let dark = TabBarItemStyle.itemImages(for: .chat, profile: nil, badged: badge, colorScheme: .dark)
        let lightAgain = TabBarItemStyle.itemImages(for: .chat, profile: nil, badged: badge, colorScheme: .light)
        let darkAgain = TabBarItemStyle.itemImages(for: .chat, profile: nil, badged: badge, colorScheme: .dark)

        #expect(light.normal !== dark.normal)
        #expect(lightAgain.normal === light.normal)
        #expect(darkAgain.normal === dark.normal)
    }

    @Test("each layout keeps its own images")
    func layout_keepsEach() {
        let standard = TabBarItemStyle.itemImages(for: .chat, layout: .standard, profile: nil, badged: nil, colorScheme: .light)
        let groupMoney = TabBarItemStyle.itemImages(for: .chat, layout: .groupMoney, profile: nil, badged: nil, colorScheme: .light)
        let standardAgain = TabBarItemStyle.itemImages(for: .chat, layout: .standard, profile: nil, badged: nil, colorScheme: .light)

        #expect(groupMoney.normal.pngData() != standard.normal.pngData())
        #expect(standardAgain.normal === standard.normal)
    }

    @Test("a new badge rendition redraws, and dropping it returns to the glyph")
    func newRendition_redraws() throws {
        let plain = TabBarItemStyle.itemImages(for: .chat, profile: nil, badged: nil, colorScheme: .light)
        let three = try #require(TabBarBadgedIcon.itemImages(for: .chat, count: 3))
        let badged = TabBarItemStyle.itemImages(for: .chat, profile: nil, badged: three, colorScheme: .light)
        let four = try #require(TabBarBadgedIcon.itemImages(for: .chat, count: 4))
        let rebadged = TabBarItemStyle.itemImages(for: .chat, profile: nil, badged: four, colorScheme: .light)
        let cleared = TabBarItemStyle.itemImages(for: .chat, profile: nil, badged: nil, colorScheme: .light)

        #expect(badged.normal !== plain.normal)
        #expect(rebadged.normal !== badged.normal)
        #expect(cleared.normal !== rebadged.normal)
        #expect(cleared.normal.pngData() == plain.normal.pngData())
    }

    @Test("the Large Content Viewer image is drawn once per tab", arguments: HomeTab.allCases)
    func largeContentImage_reused(tab: HomeTab) {
        #expect(TabBarItemStyle.largeContentImage(for: tab) === TabBarItemStyle.largeContentImage(for: tab))
    }
}
