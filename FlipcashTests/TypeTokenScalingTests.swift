//
//  TypeTokenScalingTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
import SwiftUI
@testable import FlipcashUI

/// The type tokens draw at the House Standard's sizes at the default text size, and follow the
/// content size category live, in SwiftUI and UIKit.
@MainActor
@Suite("Type token Dynamic Type scaling")
struct TypeTokenScalingTests {

    // MARK: - SwiftUI

    @Test("A SwiftUI token draws as SF at its House Standard size at the default text size", arguments: TypeTokenCase.swiftUI)
    func swiftUITokenMatchesHouseSizeAtDefault(_ token: TypeTokenCase) {
        let tokenImage = Self.png(token.text(), at: .large)
        let reference = Self.png(Text(Self.sample).font(.system(size: token.size, weight: token.weight)), at: .large)
        #expect(tokenImage != nil)
        #expect(tokenImage == reference)
    }

    @Test("A SwiftUI token grows with the content size category on a live host", arguments: TypeTokenCase.swiftUI)
    func swiftUITokenFollowsContentSize(_ token: TypeTokenCase) {
        let hosted = HostedView(token.text())
        defer { hosted.tearDown() }

        hosted.setContentSize(.large)
        #expect(hosted.measure() == Self.referenceSize(token, at: .large))

        hosted.setContentSize(.extraExtraExtraLarge)
        #expect(hosted.measure() == Self.referenceSize(token, at: .extraExtraExtraLarge))

        hosted.setContentSize(.accessibilityExtraExtraExtraLarge)
        #expect(hosted.measure() == Self.referenceSize(token, at: .accessibilityExtraExtraExtraLarge))
        #expect(hosted.measure().height > Self.referenceSize(token, at: .large).height)
    }

    @Test("A token set on a container reaches the text inside it")
    func swiftUITokenOnContainerFollowsContentSize() {
        let hosted = HostedView(VStack { Text(Self.sample) }.font(.appTextMedium))
        defer { hosted.tearDown() }

        hosted.setContentSize(.accessibilityExtraExtraExtraLarge)
        #expect(hosted.measure() == Self.referenceSize(.medium, at: .accessibilityExtraExtraExtraLarge))
    }

    @Test("A dynamicTypeSize clamp above a token holds it at the clamped size")
    func swiftUITokenHonorsDynamicTypeSizeClamp() {
        let hosted = HostedView(Text(Self.sample).font(.appTextMedium).dynamicTypeSize(.large))
        defer { hosted.tearDown() }

        hosted.setContentSize(.accessibilityExtraExtraExtraLarge)
        #expect(hosted.measure() == Self.referenceSize(.medium, at: .large))
    }

    @Test("A fixed token stays at its default size, for text sized to a fixed canvas")
    func swiftUIFixedTokenIgnoresContentSize() {
        let hosted = HostedView(Text(Self.sample).font(AppFont.appTextMedium.fixedFont))
        defer { hosted.tearDown() }

        hosted.setContentSize(.accessibilityExtraExtraExtraLarge)
        #expect(hosted.measure() == Self.referenceSize(.medium, at: .large))
    }

    // MARK: - UIKit

    @Test("A UIKit token is SF at its House Standard size at the default text size", arguments: TypeTokenCase.uiKit)
    func uiKitTokenMatchesHouseSizeAtDefault(_ token: TypeTokenCase) throws {
        let makeFont = try #require(token.uiFont)
        let font = makeFont()
        let reference = UIFont.systemFont(ofSize: token.size, weight: token.uiWeight)
        #expect(font.pointSize == token.size)
        #expect(font.fontName == reference.fontName)
    }

    @Test("A UIKit label set from a token grows with the content size category", arguments: TypeTokenCase.uiKit)
    func uiKitLabelFollowsContentSize(_ token: TypeTokenCase) throws {
        let makeFont = try #require(token.uiFont)
        let controller = UIViewController()
        let label = UILabel()
        label.text = Self.sample
        label.font = makeFont()
        label.adjustsFontForContentSizeCategory = true
        controller.view.addSubview(label)
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 400, height: 800))
        window.rootViewController = controller
        window.isHidden = false
        defer { window.isHidden = true }

        controller.traitOverrides.preferredContentSizeCategory = .large
        controller.view.layoutIfNeeded()
        #expect(label.font.pointSize == token.size)

        controller.traitOverrides.preferredContentSizeCategory = .accessibilityExtraExtraExtraLarge
        controller.view.layoutIfNeeded()
        #expect(label.font.pointSize == Self.scaled(token.size, at: .accessibilityExtraExtraExtraLarge))
    }

    @Test(
        "Hand-built UIKit text takes the text size of the traits it is built under",
        arguments: [UIContentSizeCategory.large, .extraExtraExtraLarge, .accessibilityExtraExtraExtraLarge]
    )
    func uiKitHandBuiltFontFollowsCurrentTraits(_ category: UIContentSizeCategory) {
        var font = UIFont()
        UITraitCollection(preferredContentSizeCategory: category).performAsCurrent {
            font = .default(size: 12, weight: .bold)
        }
        #expect(font.pointSize == Self.scaled(12, at: category))
        // The app's bold lands on SF Semibold.
        #expect(font.fontName == UIFont.systemFont(ofSize: 12, weight: .semibold).fontName)
    }

    // MARK: - Support

    private static let sample = "Hamburgefonstiv 0123"

    /// `size` scaled the way the body text style scales at `category`, on whole points as UIKit's
    /// scaled fonts land, and exactly `size` at the default text size.
    private static func scaled(_ size: CGFloat, at category: UIContentSizeCategory) -> CGFloat {
        guard category != .large else { return size }
        return UIFontMetrics(forTextStyle: .body)
            .scaledValue(for: size, compatibleWith: UITraitCollection(preferredContentSizeCategory: category))
            .rounded()
    }

    /// The size of the sample in plain SF at the token's weight and its expected size at `category`.
    private static func referenceSize(_ token: TypeTokenCase, at category: UIContentSizeCategory) -> CGSize {
        let reference = HostedView(Text(sample).font(.system(size: scaled(token.size, at: category), weight: token.weight)))
        defer { reference.tearDown() }
        return reference.measure()
    }

    private static func png(_ view: some View, at size: DynamicTypeSize) -> Data? {
        let renderer = ImageRenderer(content: view.fixedSize().environment(\.dynamicTypeSize, size))
        renderer.scale = 3
        return renderer.uiImage?.pngData()
    }
}

/// A SwiftUI view in a hosting controller in a window, so trait changes reach it the way they
/// reach a running screen.
@MainActor
private final class HostedView {

    private let host: UIHostingController<AnyView>
    private let window: UIWindow

    init(_ view: some View) {
        host = UIHostingController(rootView: AnyView(view.fixedSize()))
        host.safeAreaRegions = []
        window = UIWindow(frame: CGRect(x: 0, y: 0, width: 2000, height: 2000))
        window.rootViewController = host
        window.isHidden = false
    }

    func setContentSize(_ category: UIContentSizeCategory) {
        host.traitOverrides.preferredContentSizeCategory = category
        host.view.setNeedsLayout()
        host.view.layoutIfNeeded()
    }

    func measure() -> CGSize {
        host.sizeThatFits(in: CGSize(width: 4000, height: 4000))
    }

    func tearDown() {
        window.isHidden = true
    }
}

/// One type token: its House Standard size and SF weight, and how each framework spells it.
struct TypeTokenCase: Sendable, CustomTestStringConvertible {

    let name: String
    let size: CGFloat
    let weight: Font.Weight
    let text: @MainActor @Sendable () -> AnyView
    let uiFont: (@MainActor @Sendable () -> UIFont)?

    var testDescription: String { name }

    var uiWeight: UIFont.Weight {
        switch weight {
        case .regular: .regular
        case .medium: .medium
        default: .semibold
        }
    }

    static let medium = TypeTokenCase(
        name: "appTextMedium", size: 16, weight: .semibold,
        text: { AnyView(Text(sample).font(.appTextMedium)) },
        uiFont: { .appTextMedium }
    )

    static let swiftUI: [TypeTokenCase] = [
        .init(name: "appDisplayExtraLarge", size: 74, weight: .semibold, text: { AnyView(Text(sample).font(.appDisplayExtraLarge)) }, uiFont: { .appDisplayExtraLarge }),
        .init(name: "appDisplayLarge", size: 55, weight: .semibold, text: { AnyView(Text(sample).font(.appDisplayLarge)) }, uiFont: { .appDisplayLarge }),
        .init(name: "appDisplayMedium", size: 40, weight: .semibold, text: { AnyView(Text(sample).font(.appDisplayMedium)) }, uiFont: { .appDisplayMedium }),
        .init(name: "appDisplayCompact", size: 30, weight: .semibold, text: { AnyView(Text(sample).font(.appDisplayCompact)) }, uiFont: nil),
        .init(name: "appDisplaySmall", size: 24, weight: .semibold, text: { AnyView(Text(sample).font(.appDisplaySmall)) }, uiFont: { .appDisplaySmall }),
        .init(name: "appDisplayXS", size: 20, weight: .semibold, text: { AnyView(Text(sample).font(.appDisplayXS)) }, uiFont: { .appDisplayXS }),
        .init(name: "appTitleLarge", size: 33.05, weight: .semibold, text: { AnyView(Text(sample).font(.appTitleLarge)) }, uiFont: nil),
        .init(name: "appKeyboard", size: 30, weight: .regular, text: { AnyView(Text(sample).font(.appKeyboard)) }, uiFont: { .appKeyboard }),
        .init(name: "appTitle", size: 20, weight: .semibold, text: { AnyView(Text(sample).font(.appTitle)) }, uiFont: { .appTitle }),
        .init(name: "appBarButton", size: 18, weight: .semibold, text: { AnyView(Text(sample).font(.appBarButton)) }, uiFont: { .appBarButton }),
        .init(name: "appTextXL", size: 22, weight: .semibold, text: { AnyView(Text(sample).font(.appTextXL)) }, uiFont: { .appTextXL }),
        .init(name: "appTextMenu", size: 22, weight: .medium, text: { AnyView(Text(sample).font(.appTextMenu)) }, uiFont: { .appTextMenu }),
        .init(name: "appTextLarge", size: 20, weight: .semibold, text: { AnyView(Text(sample).font(.appTextLarge)) }, uiFont: { .appTextLarge }),
        medium,
        .init(name: "appTextSmall", size: 14, weight: .semibold, text: { AnyView(Text(sample).font(.appTextSmall)) }, uiFont: { .appTextSmall }),
        .init(name: "appTextMessage", size: 16, weight: .medium, text: { AnyView(Text(sample).font(.appTextMessage)) }, uiFont: { .appTextMessage }),
        .init(name: "appTextBody", size: 16, weight: .regular, text: { AnyView(Text(sample).font(.appTextBody)) }, uiFont: { .appTextBody }),
        .init(name: "appTextHeading", size: 12, weight: .semibold, text: { AnyView(Text(sample).font(.appTextHeading)) }, uiFont: { .appTextHeading }),
        .init(name: "appTextCaption", size: 12, weight: .medium, text: { AnyView(Text(sample).font(.appTextCaption)) }, uiFont: { .appTextCaption }),
        .init(name: "appTextAccessKey", size: 9, weight: .semibold, text: { AnyView(Text(sample).font(.appTextAccessKey)) }, uiFont: { .appTextAccessKey }),
    ]

    static var uiKit: [TypeTokenCase] { swiftUI.filter { $0.uiFont != nil } }

    private static let sample = "Hamburgefonstiv 0123"
}
