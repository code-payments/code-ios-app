//
//  AppearanceTrayPresentationTests.swift
//  FlipcashTests
//

import SwiftUI
import Testing
import UIKit
@testable import Flipcash
@testable import FlipcashUI

/// Presents trays through the production `.tray`, sheet driver included, and reads the floating
/// sheet UIKit lays out, which is where a card too tall for its sheet gets its top clipped.
@MainActor
@Suite("Appearance tray presentation", .serialized)
struct AppearanceTrayPresentationTests {

    /// The sheet-height checks assume iOS 26's floating sheet, which keeps no bottom safe area of
    /// its own; iOS 18's sheet adds the home indicator's inset below the card.
    nonisolated static var sheetFloats: Bool {
        if #available(iOS 26, *) { true } else { false }
    }

    @Test("The Appearance tray's header sits inside its sheet, at a regular tray's margins")
    func appearanceTrayFitsItsSheet() async throws {
        let appearance = try await TrayPresentationHost.measure(.appearance)
        let picker = try #require(appearance.picker)
        let header = TrayMetrics.padding + TrayMetrics.closeSize + TrayMetrics.iconToTitle
        // The card hangs from the sheet's bottom edge, so a sheet shorter than the card cuts its top.
        #expect(picker.minY >= header - 0.5, "Sheet \(appearance.sheetHeight)pt tall cuts the header above a picker at \(picker.minY)")

        let regular = try await TrayPresentationHost.measure(.block(200))
        #expect(abs(appearance.sheetFrame.minX - regular.sheetFrame.minX) < 0.5)
        #expect(abs(appearance.sheetFrame.width - regular.sheetFrame.width) < 0.5)
    }

    @Test("The Appearance tray draws at the design's size: a 130pt card, a 34pt picker, 24pt below it", .enabled(if: AppearanceTrayPresentationTests.sheetFloats))
    func appearanceTrayDrawsAtDesignSize() async throws {
        let measured = try await TrayPresentationHost.measure(.appearance)
        let card = try #require(measured.cardHeight)
        let picker = try #require(measured.picker)
        let drawnPicker = try #require(measured.pickerInWindow)
        // The floating sheet draws everything in it scaled down; the design measures what is drawn.
        let scale = measured.sheetFrame.height / measured.sheetHeight
        #expect(abs(card * scale - 130) <= 1, "Card draws \(card * scale)pt tall")
        #expect(abs(drawnPicker.height - 34) <= 1, "Picker draws \(drawnPicker.height)pt tall")
        #expect(abs(measured.sheetFrame.maxY - drawnPicker.maxY - 24) <= 1, "Picker draws \(measured.sheetFrame.maxY - drawnPicker.maxY)pt above the card's bottom")
        // The control itself grows; SwiftUI's segmented Picker stays at 32pt and pads around it.
        #expect(picker.height > 33, "Picker is \(picker.height)pt tall")
    }

    @Test("A short card fits its sheet", .enabled(if: AppearanceTrayPresentationTests.sheetFloats), arguments: [100.0, 120.0, 127.0, 131.0])
    func shortCardFits(height: Double) async throws {
        let measured = try await TrayPresentationHost.measure(.block(height))
        #expect(measured.sheetHeight >= height - 0.5)
    }

    @Test("A taller card's sheet is the card's height", .enabled(if: AppearanceTrayPresentationTests.sheetFloats), arguments: [135.0, 200.0, 320.0])
    func tallCardSheetMatchesCard(height: Double) async throws {
        let measured = try await TrayPresentationHost.measure(.block(height))
        #expect(abs(measured.sheetHeight - height) < 0.5)
    }

    @Test("A card resized in the open sheet gets the sheet it would get presented at that height", .enabled(if: AppearanceTrayPresentationTests.sheetFloats), arguments: [(200.0, 320.0), (127.0, 320.0), (320.0, 127.0), (320.0, 200.0), (200.0, 127.0)])
    func resizedCardMatchesPresentedSheet(from: Double, to: Double) async throws {
        let presented = try await TrayPresentationHost.measure(.block(to))
        let host = TrayPresentationHost(.block(from))
        defer { host.tearDown() }
        try await host.present()
        host.state.content = .block(to)
        // The card's resize spring, then the driver's delayed shrink.
        try await Task.sleep(for: .seconds(2))
        let measured = try host.measurement()
        #expect(measured.sheetHeight >= to - 0.5, "Sheet \(measured.sheetHeight)pt tall clips a \(to)pt card")
        // A sheet that never shrank would still fit the card, so match the presented sheet too.
        #expect(abs(measured.sheetHeight - presented.sheetHeight) < 0.5, "Resized to \(measured.sheetHeight)pt; presented at \(to)pt it is \(presented.sheetHeight)pt")
    }
}

/// A window that presents one tray over a signed-out root.
@MainActor
final class TrayPresentationHost {

    enum Content {
        case appearance
        /// A card exactly this tall.
        case block(Double)
    }

    struct Measurement {
        /// The sheet's height in its own, unscaled space, any bottom safe area it keeps included.
        let sheetHeight: CGFloat
        /// The sheet as drawn, in window space.
        let sheetFrame: CGRect
        /// The theme picker in the sheet's own space, when the tray has one.
        let picker: CGRect?
        /// The theme picker as drawn, in window space.
        let pickerInWindow: CGRect?
        /// The card's laid-out height, before the sheet scales it.
        let cardHeight: CGFloat?
    }

    let window: UIWindow
    let state: TrayPresentationHostState
    private let defaultsSuite = "TrayPresentationHost.\(UUID().uuidString)"

    init(_ content: Content) {
        let size = CGSize(width: 402, height: 874)
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size)
        } else {
            window = UIWindow(frame: CGRect(origin: .zero, size: size))
        }
        let window = window
        let controller = AppearanceController(defaults: UserDefaults(suiteName: defaultsSuite)!, windows: { [window] })
        state = TrayPresentationHostState(content: content)
        window.windowLevel = .alert + 1
        window.rootViewController = UIHostingController(rootView: TrayPresentationHostRoot(state: state, controller: controller))
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
    }

    /// Presents `content`, lets the presentation settle, and reads the sheet.
    static func measure(_ content: Content) async throws -> Measurement {
        let host = TrayPresentationHost(content)
        defer { host.tearDown() }
        try await host.present()
        return try host.measurement()
    }

    func present() async throws {
        state.isPresented = true
        let deadline = Date().addingTimeInterval(5)
        while window.rootViewController?.presentedViewController == nil {
            guard Date() < deadline else {
                Issue.record("The tray never presented")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(16))
        }
        // The present animation, then the driver's settle pass.
        try await Task.sleep(for: .seconds(1.5))
    }

    func measurement() throws -> Measurement {
        let presented = try #require(window.rootViewController?.presentedViewController)
        let sheet = try #require(presented.viewIfLoaded)
        let control = find(UISegmentedControl.self, in: sheet)
        return Measurement(
            sheetHeight: sheet.bounds.height,
            sheetFrame: sheet.convert(sheet.bounds, to: window),
            picker: control.map { $0.convert($0.bounds, to: sheet) },
            pickerInWindow: control.map { $0.convert($0.bounds, to: window) },
            cardHeight: state.cardHeight
        )
    }

    func tearDown() {
        window.rootViewController?.dismiss(animated: false)
        window.isHidden = true
        window.rootViewController = nil
        UserDefaults().removePersistentDomain(forName: defaultsSuite)
    }

    private func find<T: UIView>(_ type: T.Type, in root: UIView) -> T? {
        var stack: [UIView] = [root]
        while let view = stack.popLast() {
            if let match = view as? T { return match }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }
}

@MainActor @Observable
final class TrayPresentationHostState {
    var content: TrayPresentationHost.Content
    var isPresented = false
    var cardHeight: CGFloat?

    init(content: TrayPresentationHost.Content) {
        self.content = content
    }
}

private struct TrayPresentationHostRoot: View {

    @Bindable var state: TrayPresentationHostState
    let controller: AppearanceController

    var body: some View {
        Color.black
            .ignoresSafeArea()
            .tray(isPresented: $state.isPresented) {
                Group {
                    switch state.content {
                    case .appearance:
                        AppearanceTray()
                            .environment(controller)
                    case .block(let height):
                        Color.red.frame(height: height)
                    }
                }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { state.cardHeight = $0 }
            }
    }
}
