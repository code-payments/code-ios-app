//
//  FontBook.swift
//  CodeUI
//
//  Created by Dima Bart.
//  Copyright © 2021 Code Inc. All rights reserved.
//

import SwiftUI

public enum FontBook {
    
    private static let bundle = Bundle.flipcashUI
    
    public static func registerApplicationFonts() {
        registerFont(named: "RobotoMono-Regular", extension: "ttf")
    }

    @discardableResult
    private static func registerFont(named name: String, extension ext: String) -> Bool {
        guard let url = bundle.url(forResource: name, withExtension: ext) else {
            print("[FontBook] Failed to register font. Font not found: \(name).\(ext)")
            return false
        }
        
        guard let dataProvider = CGDataProvider(url: url as CFURL) else {
            print("[FontBook] Failed to register font. Failed to create data provider for font: \(name).\(ext)")
            return false
        }
        
        guard let font = CGFont(dataProvider) else {
            print("[FontBook] Failed to register font. Failed to create font: \(name).\(ext)")
            return false
        }
        
        if CTFontManagerRegisterGraphicsFont(font, nil) {
            return true
        } else {
            print("[FontBook] Failed to register font: \(name).\(ext)")
            return false
        }
    }
}

#if canImport(UIKit)

import UIKit

// MARK: - UIKit -

extension UIFont {

    public static func roboto(size: CGFloat) -> UIFont {
        UIFont(name: "RobotoMono-Regular", size: size)!
    }
    
    /// The app face at `size` for the current trait environment, scaled the way ``AppFont`` scales:
    /// exactly `size` at the default text size. For text built by hand, which is rebuilt when the
    /// text size changes; a label takes an ``AppFont``'s `uiFont` instead, which UIKit keeps live.
    public static func `default`(size: CGFloat, weight: Weight = .regular) -> UIFont {
        let category = UITraitCollection.current.preferredContentSizeCategory
        return .default(fixedSize: AppFont.scaledSize(size, for: category), weight: weight)
    }

    /// The app face at exactly `size` at every text size, for canvases whose geometry doesn't grow.
    public static func `default`(fixedSize size: CGFloat, weight: Weight = .regular) -> UIFont {
        .systemFont(ofSize: size, weight: appWeight(weight))
    }

    /// The app face at exactly `size` and `weight`, slanted to stand in for an italic.
    public static func defaultOblique(fixedSize size: CGFloat, weight: Weight = .regular) -> UIFont {
        oblique(.default(fixedSize: size, weight: weight), size: size)
    }

    fileprivate static func oblique(_ font: UIFont, size: CGFloat) -> UIFont {
        // Skia's fake-italic skew, so the slant matches what Compose synthesizes on Android.
        let skew = CGAffineTransform(a: 1, b: 0, c: 0.25, d: 1, tx: 0, ty: 0)
        let descriptor = font.fontDescriptor.withMatrix(skew)
        return UIFont(descriptor: descriptor, size: size)
    }

    /// The app's three steps on SF: the bold weights land on Semibold.
    private static func appWeight(_ weight: Weight) -> Weight {
        switch weight {
        case .ultraLight, .thin, .light, .regular: .regular
        case .medium: .medium
        default: .semibold
        }
    }
}

#endif

// MARK: - SwiftUI -

extension Font {

    public static func roboto(size: CGFloat) -> Font {
        .custom("RobotoMono-Regular", size: size)
    }
}

/// The app face (SF) at a size and weight that follow the user's text size: exactly `size` at the
/// default text size, scaled the way the body text style scales at every other size.
public struct AppFont: Hashable, Sendable {

    /// The point size at the default text size.
    public let size: CGFloat

    /// The SF weight.
    public let weight: Font.Weight

    /// The app face at `size`, with the bold weights landing on Semibold.
    public static func `default`(size: CGFloat, weight: Font.Weight = .regular) -> AppFont {
        AppFont(size: size, weight: appWeight(weight))
    }

    /// The same size at exactly `weight`.
    public func weight(_ weight: Font.Weight) -> AppFont {
        AppFont(size: size, weight: weight)
    }

    /// The same size at the bold weight.
    public func bold() -> AppFont {
        weight(.bold)
    }

    /// The point size at `dynamicTypeSize`.
    public func pointSize(at dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        Self.scaledSize(size, for: UIContentSizeCategory(dynamicTypeSize))
    }

    /// A fixed SwiftUI font for `dynamicTypeSize`, for places that need a `Font` value, such as
    /// an `AttributedString` run; read `dynamicTypeSize` from the environment so it stays live.
    public func font(at dynamicTypeSize: DynamicTypeSize) -> Font {
        .system(size: pointSize(at: dynamicTypeSize), weight: weight)
    }

    /// This token at exactly its default size at every text size, for text sized to a fixed
    /// canvas, such as an avatar's monogram or a card's name.
    public var fixedFont: Font {
        .system(size: size, weight: weight)
    }

    /// The app's three steps on SF: the bold weights land on Semibold.
    private static func appWeight(_ weight: Font.Weight) -> Font.Weight {
        switch weight {
        case .ultraLight, .thin, .light, .regular: .regular
        case .medium: .medium
        default: .semibold
        }
    }

    /// `size` scaled the way the body text style scales at `category`, on whole points as UIKit's
    /// scaled fonts land; exactly `size` at the default text size, keeping sizes such as 33.05.
    fileprivate static func scaledSize(_ size: CGFloat, for category: UIContentSizeCategory) -> CGFloat {
        guard category != .large, category != .unspecified else { return size }
        let traits = UITraitCollection(preferredContentSizeCategory: category)
        return UIFontMetrics(forTextStyle: .body).scaledValue(for: size, compatibleWith: traits).rounded()
    }
}

extension View {

    /// Sets the app face for text in this view, following the user's text size live.
    public func font(_ font: AppFont) -> some View {
        modifier(AppFontModifier(font: font))
    }
}

private struct AppFontModifier: ViewModifier {

    @Environment(\.dynamicTypeSize) private var dynamicTypeSize

    let font: AppFont

    func body(content: Content) -> some View {
        content.font(font.font(at: dynamicTypeSize))
    }
}

extension Font {

    /// ``UIFont/defaultOblique(size:weight:)`` for SwiftUI, scaled for `dynamicTypeSize` the way
    /// ``AppFont`` scales with the body text style.
    public static func defaultOblique(size: CGFloat, weight: Weight = .regular, dynamicTypeSize: DynamicTypeSize) -> Font {
        // A `Font` built from a `UIFont` doesn't track Dynamic Type, so the size is scaled here.
        let scaledSize = AppFont.scaledSize(size, for: UIContentSizeCategory(dynamicTypeSize))
        let uiWeight: UIFont.Weight = switch weight {
        case .medium: .medium
        case .semibold, .bold, .heavy, .black: .semibold
        default: .regular
        }
        return Font(UIFont.defaultOblique(fixedSize: scaledSize, weight: uiWeight))
    }
}

// MARK: - UIKit -

extension AppFont {

    /// This token as a UIKit font for a label, scaled for the current trait environment on whole
    /// points. A label that sets `adjustsFontForContentSizeCategory` keeps following the user's
    /// text size live.
    public var uiFont: UIFont {
        UIFontMetrics(forTextStyle: .body).scaledFont(for: .systemFont(ofSize: size, weight: uiWeight))
    }

    /// This token at exactly its default size at every text size, for UIKit text that is set once
    /// and never rebuilt, such as the bar button appearance.
    public var fixedUIFont: UIFont {
        .systemFont(ofSize: size, weight: uiWeight)
    }

    /// This token as a UIKit font scaled for `traits`, for text drawn or measured by hand; rebuild
    /// it when `UITraitPreferredContentSizeCategory` changes.
    public func uiFont(compatibleWith traits: UITraitCollection) -> UIFont {
        .systemFont(ofSize: Self.scaledSize(size, for: traits.preferredContentSizeCategory), weight: uiWeight)
    }

    /// The height of one line of this token at `dynamicTypeSize`.
    public func lineHeight(at dynamicTypeSize: DynamicTypeSize) -> CGFloat {
        uiFont(compatibleWith: UITraitCollection(preferredContentSizeCategory: UIContentSizeCategory(dynamicTypeSize))).lineHeight
    }

    private var uiWeight: UIFont.Weight {
        switch weight {
        case .ultraLight: .ultraLight
        case .thin: .thin
        case .light: .light
        case .regular: .regular
        case .medium: .medium
        case .semibold: .semibold
        case .bold: .bold
        case .heavy: .heavy
        case .black: .black
        default: .regular
        }
    }
}
