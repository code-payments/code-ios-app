//
//  TabBarBadgedIcon.swift
//  Flipcash
//

import SwiftUI
import FlipcashUI

/// A tab glyph with its unread count drawn into the image, for the iOS 26 bar.
///
/// The system badge lives in a layer under the item image, so the Liquid Glass
/// lens that follows a drag draws the glyph over it. A count that is part of the
/// image stays on top in every state, lens included.
@MainActor
enum TabBarBadgedIcon {

    /// The slot every tab glyph is drawn into.
    private static let glyphSize: CGFloat = TabBarItemStyle.glyphSize

    /// How far the bubble reaches past the glyph's top-right corner, matching
    /// the legacy pill's badge (node 8966:1846).
    private static let bubbleOverhang: CGFloat = 2

    /// Both item images for `tab` with `count` in the corner, drawn for
    /// `colorScheme`, or nil for a count of zero, which leaves the bar its plain
    /// template glyphs. `layout` picks the glyph: Groups wears its own with the
    /// Group Money layout.
    ///
    /// Memoized on the last tab, count, layout and appearance because this is read
    /// from a view body and each call would otherwise run two `ImageRenderer` passes.
    static func itemImages(
        for tab: HomeTab,
        count: Int,
        layout: HomeTabLayout = .groupMoney,
        colorScheme: ColorScheme = .dark
    ) -> TabBarProfilePhoto.ItemImages? {
        guard count > 0 else { return nil }
        if let memoized, memoized.tab == tab, memoized.count == count, memoized.layout == layout,
           memoized.colorScheme == colorScheme {
            return memoized.images
        }

        guard let normal = image(of: icon(layout.icon(for: tab, isSelected: false), count: count, isSelected: false, colorScheme: colorScheme)),
              let selected = image(of: icon(layout.icon(for: tab, isSelected: true), count: count, isSelected: true, colorScheme: colorScheme))
        else { return nil }

        let images = TabBarProfilePhoto.ItemImages(normal: normal, selected: selected)
        memoized = (tab, count, layout, colorScheme, images)
        return images
    }

    private static var memoized: (tab: HomeTab, count: Int, layout: HomeTabLayout, colorScheme: ColorScheme, images: TabBarProfilePhoto.ItemImages)?

    /// The glyph colored as the bar would tint it for the state, since an
    /// original-rendered image is not tinted (dimmed when unselected), with the
    /// bubble at full strength.
    private static func icon(_ glyph: Icon, count: Int, isSelected: Bool, colorScheme: ColorScheme) -> some View {
        Image.icon(glyph)
            .renderingMode(.template)
            .resizable()
            .scaledToFit()
            .foregroundStyle(Color.textMain)
            .frame(width: glyphSize, height: glyphSize)
            .opacity(isSelected ? 1 : TabBarItemStyle.unselectedOpacity(for: colorScheme))
            .overlay(alignment: .topTrailing) {
                Bubble(size: .regular, count: count, color: .unreadIndicator)
                    .fixedSize()
                    .offset(x: bubbleOverhang, y: -bubbleOverhang)
            }
            .padding(.top, bubbleOverhang)
            .padding(.trailing, bubbleOverhang)
            .environment(\.colorScheme, colorScheme)
    }

    private static func image(of icon: some View) -> UIImage? {
        let renderer = ImageRenderer(content: icon)
        renderer.scale = UIScreen.main.scale
        // The overhang is room for the bubble, not part of the glyph, so the
        // bar lines the glyph up with its neighbours rather than the canvas.
        let overhang = UIEdgeInsets(top: bubbleOverhang, left: 0, bottom: 0, right: bubbleOverhang)
        return renderer.uiImage?
            .withAlignmentRectInsets(overhang)
            .withRenderingMode(.alwaysOriginal)
    }
}
