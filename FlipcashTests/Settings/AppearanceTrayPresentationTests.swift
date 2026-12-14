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

    @Test("The Appearance tray draws the design's 34pt picker with Save under it, inside the sheet", .enabled(if: AppearanceTrayPresentationTests.sheetFloats))
    func appearanceTrayDrawsAtDesignSize() async throws {
        let host = TrayPresentationHost(.appearance)
        defer { host.tearDown() }
        try await host.present()
        let measured = try host.measurement()
        let picker = try #require(measured.picker)
        let drawnPicker = try #require(measured.pickerInWindow)
        // The floating sheet draws everything in it scaled down; the design measures what is drawn.
        #expect(abs(drawnPicker.height - 34) <= 1, "Picker draws \(drawnPicker.height)pt tall")
        // The control itself grows; SwiftUI's segmented Picker stays at 32pt and pads around it.
        #expect(picker.height > 33, "Picker is \(picker.height)pt tall")
        // The card's height comes from its content, so this checks order and fit, not a height.
        let save = try #require(await host.waitForElement(labeled: "Save"), "No Save button, \(UIAccessibility.hostedTestsState)")
        let saveFrame = save.accessibilityFrame
        #expect(saveFrame.minY >= drawnPicker.maxY, "Save at \(saveFrame.minY) overlaps the picker ending at \(drawnPicker.maxY)")
        #expect(saveFrame.maxY <= measured.sheetFrame.maxY + 0.5, "Save ends at \(saveFrame.maxY), below the sheet's \(measured.sheetFrame.maxY)")
        #expect(abs(saveFrame.width - drawnPicker.width) <= 1, "Save is \(saveFrame.width)pt wide beside a \(drawnPicker.width)pt picker")
    }

    // MARK: - Save and discard -

    @Test("A pick previews with the tray open; Save stores it, closes the tray, and the reopened tray shows it")
    func saveStoresAndCloses() async throws {
        let host = TrayPresentationHost(.appearance)
        defer { host.tearDown() }
        try await host.present()

        try host.pick(.dark)
        #expect(host.window.overrideUserInterfaceStyle == .dark)
        #expect(host.storedTheme == nil, "A preview stored \(host.storedTheme ?? "")")
        #expect(host.isPresented, "A pick closed the tray")

        try await host.tapSave()
        try await host.waitForDismissal()
        #expect(host.storedTheme == "dark")
        #expect(host.window.overrideUserInterfaceStyle == .dark)

        try await host.present()
        #expect(try host.picker().selectedSegmentIndex == AppearanceTheme.allCases.firstIndex(of: .dark))
    }

    @Test("Save is enabled only while the pick differs from the stored choice")
    func saveEnabledOnlyWhenChanged() async throws {
        let host = TrayPresentationHost(.appearance)
        defer { host.tearDown() }
        try await host.present()
        #expect(try await !host.isSaveEnabled(), "Save is enabled on open")

        try host.pick(.light)
        try await host.settle()
        #expect(try await host.isSaveEnabled(), "Save is disabled after a new pick")

        try host.pick(.system)
        try await host.settle()
        #expect(try await !host.isSaveEnabled(), "Save is enabled after picking the stored choice again")
    }

    enum Close: String, CaseIterable { case closeButton, binding, teardown }

    @Test("Closing the tray without Save draws the stored choice again and stores nothing", arguments: Close.allCases)
    func closeWithoutSaveDiscards(close: Close) async throws {
        let host = TrayPresentationHost(.appearance, stored: "dark")
        defer { host.tearDown() }
        try await host.present()
        #expect(host.window.overrideUserInterfaceStyle == .dark)

        // System over a stored Dark: the window follows the OS while the tray is open.
        try host.pick(.system)
        #expect(host.window.overrideUserInterfaceStyle == .unspecified)

        switch close {
        case .closeButton:
            let button = try #require(await host.waitForElement(labeled: "Close"), "No close button, \(UIAccessibility.hostedTestsState)")
            #expect(button.accessibilityActivate())
            try await host.waitForDismissal()
        case .binding:
            try await host.dismiss()
        case .teardown:
            host.window.rootViewController?.dismiss(animated: false)
            try await host.waitForDismissal()
        }

        #expect(host.window.overrideUserInterfaceStyle == .dark)
        #expect(host.storedTheme == "dark")
    }

    @Test("The Appearance card rides its sheet's top edge in, on the first open and on a reopen", .enabled(if: AppearanceTrayPresentationTests.sheetFloats))
    func cardEntersWithItsSheet() async throws {
        try await expectCardRidesItsSheet(.appearance)
    }

    @Test("A fixed-height card rides its sheet's top edge in", .enabled(if: AppearanceTrayPresentationTests.sheetFloats), arguments: [127.0, 200.0, 320.0])
    func blockCardEntersWithItsSheet(height: Double) async throws {
        try await expectCardRidesItsSheet(.block(height))
    }

    /// Opens `content` twice, sampling each slide, and expects the card to keep a fixed distance
    /// from its sheet's top edge as the sheet rises from the bottom of the screen.
    private func expectCardRidesItsSheet(_ content: TrayPresentationHost.Content) async throws {
        let host = TrayPresentationHost(content)
        defer { host.tearDown() }
        let screenBottom = host.window.bounds.maxY
        var sawSlide = false
        for open in 1...2 {
            let samples = try await host.presentSampling()
            try #require(samples.count >= 10, "Open \(open): sampled \(samples.count) frames")
            let rest = try #require(samples.last)
            sawSlide = sawSlide || samples.contains { $0.sheet.minY > rest.sheet.minY + rest.sheet.height / 2 }
            // The presentation sizes the sheet for `.medium` before the card is measured, then
            // shrinks it to the card as it slides; a card hung from the bottom of that sheet trails
            // its top edge, an empty band that closes as the sheet lands.
            let gaps = samples.map { $0.card.minY - $0.sheet.minY }
            let spread = (gaps.max() ?? 0) - (gaps.min() ?? 0)
            #expect(spread <= 1, "Open \(open): card-to-sheet gap runs \(gaps.min() ?? 0)–\(gaps.max() ?? 0)pt")
            let lowestSheet = samples.map(\.sheet.minY).max() ?? 0
            #expect(lowestSheet - screenBottom <= 40, "Open \(open): sheet starts \(lowestSheet - screenBottom)pt below the screen")
            let drops = zip(samples, samples.dropFirst()).filter { $1.card.minY > $0.card.minY + 0.5 }
            #expect(drops.isEmpty, "Open \(open): card moves down on \(drops.count) frames")
            try await host.dismiss()
        }
        // A cold simulator can stall the main thread through a whole slide; one open must show it.
        try #require(sawSlide, "No open sampled the sheet in motion")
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
    let appearance: AppearanceController
    private let defaults: UserDefaults
    private let defaultsSuite = "TrayPresentationHost.\(UUID().uuidString)"

    /// Hosts `content` over a store holding `stored` as the Appearance choice.
    init(_ content: Content, stored: String? = nil) {
        UIAccessibility.enableForHostedTests()
        let size = CGSize(width: 402, height: 874)
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: size)
        } else {
            window = UIWindow(frame: CGRect(origin: .zero, size: size))
        }
        let window = window
        defaults = UserDefaults(suiteName: defaultsSuite)!
        defaults.set(stored, forKey: DefaultsKey.appearanceTheme.rawValue)
        let controller = AppearanceController(defaults: defaults, windows: { [window] })
        appearance = controller
        controller.apply(to: window)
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

    /// Presents the tray and returns the card's and its sheet's frames as drawn, in window space,
    /// on every display frame from before the presentation through its settle.
    func presentSampling() async throws -> [TrayFrameSample] {
        let sampler = TrayCardSampler(window: window)
        sampler.start()
        defer { sampler.stop() }
        try await present()
        return sampler.samples
    }

    func dismiss() async throws {
        state.isPresented = false
        try await waitForDismissal()
    }

    /// Waits until the tray is gone, however it was closed.
    func waitForDismissal() async throws {
        let deadline = Date().addingTimeInterval(5)
        while window.rootViewController?.presentedViewController != nil {
            guard Date() < deadline else {
                Issue.record("The tray never dismissed")
                throw CancellationError()
            }
            try await Task.sleep(for: .milliseconds(16))
        }
        try await Task.sleep(for: .milliseconds(300))
    }

    /// Whether the tray is on screen.
    var isPresented: Bool { window.rootViewController?.presentedViewController != nil }

    /// The Appearance value in the store, nil for System.
    var storedTheme: String? { defaults.string(forKey: DefaultsKey.appearanceTheme.rawValue) }

    /// The tray's segmented control.
    func picker() throws -> UISegmentedControl {
        let sheet = try #require(window.rootViewController?.presentedViewController?.viewIfLoaded)
        return try #require(find(UISegmentedControl.self, in: sheet), "No picker in the tray")
    }

    /// Picks `theme` the way a tap on its segment does.
    func pick(_ theme: AppearanceTheme) throws {
        let control = try picker()
        control.selectedSegmentIndex = try #require(AppearanceTheme.allCases.firstIndex(of: theme))
        control.sendActions(for: .valueChanged)
    }

    func tapSave() async throws {
        let save = try #require(await waitForElement(labeled: "Save"), "No Save button, \(UIAccessibility.hostedTestsState)")
        #expect(save.accessibilityActivate(), "Save didn't activate")
    }

    func isSaveEnabled() async throws -> Bool {
        let save = try #require(await waitForElement(labeled: "Save"), "No Save button, \(UIAccessibility.hostedTestsState)")
        return !save.accessibilityTraits.contains(.notEnabled)
    }

    /// The tray's element with `label`, once the accessibility runtime has built it.
    func waitForElement(labeled label: String) async throws -> NSObject? {
        let deadline = Date().addingTimeInterval(5)
        while Date() < deadline {
            window.layoutIfNeeded()
            if let found = element(labeled: label) { return found }
            try await Task.sleep(for: .milliseconds(50))
        }
        return nil
    }

    /// Lets SwiftUI apply a state change.
    func settle() async throws {
        try await Task.sleep(for: .milliseconds(100))
    }

    /// The tray's accessibility element with `label`, read from SwiftUI's accessibility tree.
    func element(labeled label: String) -> NSObject? {
        guard let sheet = window.rootViewController?.presentedViewController?.viewIfLoaded else { return nil }
        var stack: [NSObject] = [sheet]
        while let node = stack.popLast() {
            if node.isAccessibilityElement, node.accessibilityLabel == label { return node }
            if let view = node as? UIView { stack.append(contentsOf: view.subviews) }
            let count = node.accessibilityElementCount()
            if count != NSNotFound, count > 0 {
                for index in 0..<count {
                    if let child = node.accessibilityElement(at: index) as? NSObject { stack.append(child) }
                }
            }
        }
        return nil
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

/// Where the card and its sheet are drawn on one display frame.
struct TrayFrameSample {
    let card: CGRect
    let sheet: CGRect
}

/// Reads the card's and its sheet's drawn frames from the presentation layers on every display
/// frame.
@MainActor
private final class TrayCardSampler: NSObject {

    private let window: UIWindow
    private var link: CADisplayLink?
    private weak var card: UIView?
    private(set) var samples: [TrayFrameSample] = []

    init(window: UIWindow) {
        self.window = window
    }

    func start() {
        let link = CADisplayLink(target: self, selector: #selector(tick))
        link.preferredFrameRateRange = CAFrameRateRange(minimum: 60, maximum: 120, preferred: 120)
        link.add(to: .main, forMode: .common)
        self.link = link
    }

    func stop() {
        link?.invalidate()
        link = nil
    }

    @objc private func tick() {
        guard let tray = window.rootViewController?.presentedViewController,
              let root = tray.viewIfLoaded, root.window != nil,
              let sheet = tray.sheetPresentationController?.presentedView else {
            card = nil
            return
        }
        if card?.window == nil {
            card = Self.find(TrayCardMarkerView.self, in: root)
        }
        guard let card else { return }
        samples.append(TrayFrameSample(card: drawnFrame(of: card), sheet: drawnFrame(of: sheet)))
    }

    private func drawnFrame(of view: UIView) -> CGRect {
        let layer = view.layer.presentation() ?? view.layer
        let windowLayer = window.layer.presentation() ?? window.layer
        return layer.convert(layer.bounds, to: windowLayer)
    }

    private static func find<T: UIView>(_ type: T.Type, in root: UIView) -> T? {
        var stack: [UIView] = [root]
        while let view = stack.popLast() {
            if let match = view as? T { return match }
            stack.append(contentsOf: view.subviews)
        }
        return nil
    }
}

/// A plain view behind the card, so a test can read where the card is drawn.
private struct TrayCardMarker: UIViewRepresentable {
    func makeUIView(context: Context) -> TrayCardMarkerView {
        let view = TrayCardMarkerView()
        view.isUserInteractionEnabled = false
        return view
    }

    func updateUIView(_ view: TrayCardMarkerView, context: Context) {}
}

private final class TrayCardMarkerView: UIView {}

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
                .background { TrayCardMarker() }
                .onGeometryChange(for: CGFloat.self) { $0.size.height } action: { state.cardHeight = $0 }
            }
    }
}
