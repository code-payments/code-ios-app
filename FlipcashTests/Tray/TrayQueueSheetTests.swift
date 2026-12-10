//
//  TrayQueueSheetTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import Testing
import UIKit
@testable import FlipcashUI

/// A queued tray in a real `.tray` sheet on a live window: the tray on screen slides off as a
/// dismiss does, and only then does the next one slide up as a present does. The two are never on
/// screen together, and a hand-off never takes down a tray whose send is still out.
@MainActor
@Suite("Tray queue in a sheet", .serialized)
struct TrayQueueSheetTests {

    @Test("A finished tray slides off before the next one slides up", arguments: [false, true])
    func finishedTraySlidesOffBeforeNextPresents(inSheet: Bool) async throws {
        let host = TrayQueueSheetHost(upcoming: ["carol"], inSheet: inSheet)
        defer { host.tearDown() }
        try await host.present()
        let restingTop = try #require(host.top(of: "bob"))
        let screenBottom = host.window.bounds.height

        host.flow.finish { host.finishDismissals += 1 }

        var lowestBobTop = restingTop
        var carolFirstTop: CGFloat?
        var bobBeforeCarol: CGFloat?
        var bobMoved: CFTimeInterval?
        var carolShown: CFTimeInterval?
        let restingDim = host.backdropDim()
        var dimWhileHidden: Float?
        for frame in 0..<TrayQueueSheetHost.maxFrames {
            await host.nextFrame()
            let bob = host.top(of: "bob")
            let carol = host.top(of: "carol")
            if carol == nil, bob.map({ $0 >= screenBottom - 2 }) ?? true {
                dimWhileHidden = min(dimWhileHidden ?? .infinity, host.backdropDim())
            }
            if bobMoved == nil, (bob.map { $0 > restingTop + 1 } ?? true) { bobMoved = CACurrentMediaTime() }
            if carolShown == nil, carol != nil { carolShown = CACurrentMediaTime() }
            if bob != nil, carol != nil {
                Issue.record("Both trays on screen at frame \(frame)")
                break
            }
            if let bob { lowestBobTop = max(lowestBobTop, bob) }
            if let carol, carolFirstTop == nil {
                carolFirstTop = carol
                bobBeforeCarol = lowestBobTop
            }
        }
        await host.settle()

        let firstCarol = try #require(carolFirstTop, "carol's tray never presented")
        let hidden = try #require(carolShown) - (try #require(bobMoved))
        // Past the spring's duration, the slide's settling tail only creeps bob's top edge down in view.
        #expect(hidden < TrayMotion.sheetHandOff.duration + 0.15, "bob's tray lingered \(hidden) s before carol's slid up")
        #expect(try #require(bobBeforeCarol) >= screenBottom - 2, "carol appeared before bob's sheet was hidden")
        #expect(restingDim > 0.1, "the screen behind bob's tray should be dimmed")
        #expect(try #require(dimWhileHidden) < restingDim * 0.1, "the dim stayed up while neither tray was on screen")
        #expect(abs(host.backdropDim() - restingDim) < 0.01, "the dim should come back behind carol's tray")
        #expect(firstCarol >= screenBottom - 2, "carol appeared on screen instead of sliding up")
        let carolTop = try #require(host.top(of: "carol"))
        #expect(abs(carolTop - restingTop) <= 1, "carol's tray should rest where bob's did")
        #expect(host.isPresented)
        #expect(host.sheetDismissals == 0)
        #expect(host.finishDismissals == 0)
    }

    @Test("With Reduce Motion, a finished tray fades out in place before the next one fades in")
    func reduceMotionFadesInPlace() async throws {
        let host = TrayQueueSheetHost(upcoming: ["carol"], reduceMotion: true)
        defer { host.tearDown() }
        try await host.present()
        let restingTop = try #require(host.top(of: "bob"))

        host.flow.finish { host.finishDismissals += 1 }

        var bobLowestOpacity: Float = 1
        var carolFirstOpacity: Float?
        var bobFading: CFTimeInterval?
        var carolShown: CFTimeInterval?
        var farthestMove: CGFloat = 0
        for frame in 0..<TrayQueueSheetHost.maxFrames {
            await host.nextFrame()
            let bob = host.top(of: "bob")
            let carol = host.top(of: "carol")
            if bobFading == nil, bob == nil || host.drawnOpacity(of: "bob") < 0.99 { bobFading = CACurrentMediaTime() }
            if carolShown == nil, carol != nil { carolShown = CACurrentMediaTime() }
            for top in [bob, carol].compactMap({ $0 }) {
                farthestMove = max(farthestMove, abs(top - restingTop))
            }
            if bob != nil { bobLowestOpacity = min(bobLowestOpacity, host.drawnOpacity(of: "bob")) }
            if carol != nil, carolFirstOpacity == nil { carolFirstOpacity = host.drawnOpacity(of: "carol") }
            if bob != nil, carol != nil {
                Issue.record("Both trays on screen at frame \(frame)")
                break
            }
        }
        await host.settle()

        let faded = try #require(carolShown) - (try #require(bobFading))
        // Past the spring's duration, the fade's settling tail leaves a blank screen that ignores taps.
        #expect(faded < TrayMotion.sheetHandOff.duration + 0.15, "bob's tray took \(faded) s to fade before carol's came in")
        #expect(farthestMove <= 1, "a tray moved \(farthestMove) pt instead of fading in place")
        #expect(bobLowestOpacity < 0.05, "bob's tray was still showing when carol's took its place")
        #expect(try #require(carolFirstOpacity, "carol's tray never presented") < 0.05, "carol's tray appeared at full strength instead of fading in")
        #expect(host.drawnOpacity(of: "carol") > 0.99, "carol's tray should fade all the way in")
        #expect(host.isPresented)
        #expect(host.sheetDismissals == 0)
        #expect(host.finishDismissals == 0)
    }

    @Test("A taller next tray still slides up from fully off screen")
    func tallerNextTraySlidesUpFromOffScreen() async throws {
        let host = TrayQueueSheetHost(upcoming: ["carol"], tall: ["carol"])
        defer { host.tearDown() }
        try await host.present()
        let restingTop = try #require(host.top(of: "bob"))
        let screenBottom = host.window.bounds.height

        host.flow.finish { host.finishDismissals += 1 }

        var samples: [(time: CFTimeInterval, top: CGFloat)] = []
        for _ in 0..<TrayQueueSheetHost.maxFrames {
            await host.nextFrame()
            if let carol = host.top(of: "carol") { samples.append((CACurrentMediaTime(), carol)) }
        }

        let firstCarol = try #require(samples.first?.top, "carol's tray never presented")
        // A sheet that takes the taller height mid-slide jumps the tray up by the extra height in one
        // frame. The spring's own peak speed bounds a real step, so a slow frame never reads as a jump.
        // Steps from the parked spot below the screen are out of sight.
        let peakSpeed = (firstCarol - (samples.last?.top ?? firstCarol)) * TrayMotion.sheetHandOff.stiffness.squareRoot() / M_E
        for (before, after) in zip(samples, samples.dropFirst()) where before.top <= screenBottom + 1 {
            let rise = before.top - after.top
            let allowed = peakSpeed * (after.time - before.time) * 1.5 + TrayQueueSheetHost.tallExtra / 2
            #expect(rise <= allowed, "carol's tray jumped \(rise) pt in \(after.time - before.time) s")
        }
        #expect(firstCarol >= screenBottom - 2, "carol's taller tray showed its top at \(firstCarol) before sliding up")
        let carolTop = try #require(host.top(of: "carol"))
        #expect(restingTop - carolTop > TrayQueueSheetHost.tallExtra * 0.9, "carol's taller tray should rest taller than bob's")
        #expect(host.sheetDismissals == 0)
    }

    @Test("A queue advance mid-send waits for the send before taking the tray down")
    func advanceMidSendWaitsForSend() async throws {
        let host = TrayQueueSheetHost(upcoming: [])
        defer { host.tearDown() }
        try await host.present()
        let restingTop = try #require(host.top(of: "bob"))

        host.send.isRunning = true
        await host.wait(seconds: 0.1)
        host.flow.replace(with: "carol")
        await host.wait(seconds: 1.5)

        let bobTop = host.top(of: "bob")
        #expect(bobTop.map { abs($0 - restingTop) <= 1 } == true, "bob's tray moved while its send was in flight")
        #expect(host.top(of: "carol") == nil, "carol presented while bob's send was in flight")

        host.send.isRunning = false
        try await host.waitUntil(timeout: 6) {
            host.top(of: "bob") == nil && host.top(of: "carol").map { abs($0 - restingTop) <= 1 } == true
        }
        await host.settle()

        #expect(host.top(of: "bob") == nil)
        let carolTop = try #require(host.top(of: "carol"), "carol's tray never presented")
        #expect(abs(carolTop - restingTop) <= 1, "carol's tray should present once bob's send settled")
        #expect(host.isPresented)
        #expect(host.sheetDismissals == 0)
    }
}

// MARK: - Host

/// A `.tray` sheet presented over a live window, showing one invite tray per queued name, each page
/// carrying a probe that reports where it is on screen.
@MainActor
final class TrayQueueSheetHost {

    /// Five seconds of 8 ms samples: the slide off and the slide up, with room to spare.
    static let maxFrames = 5_000 / 8
    /// How much taller a `tall` tray's page is than the others.
    static let tallExtra: CGFloat = 200

    let window: UIWindow
    let flow: TrayFlow<String>
    let probes = TrayQueueProbes()
    /// The send on bob's tray, which the test starts and finishes by hand.
    let send = TrayQueueSend()
    private let state = TrayQueueSheetState()
    private var dimsBeforeTray: Set<ObjectIdentifier> = []

    var finishDismissals = 0
    var isPresented: Bool { state.isPresented }
    var sheetDismissals: Int { state.dismissals }

    /// A host whose tray presents from inside a sheet when `inSheet`, rather than from the window's
    /// root, and whose trays run with Reduce Motion on when `reduceMotion`.
    init(upcoming: [String], tall: Set<String> = [], inSheet: Bool = false, reduceMotion: Bool = false) {
        flow = TrayFlow(root: "bob", then: upcoming)
        state.inSheet = inSheet
        let root = TrayQueueSheetRoot(state: state, flow: flow, probes: probes, send: send, tall: tall, reduceMotion: reduceMotion)
        if let scene = UIApplication.shared.connectedScenes.compactMap({ $0 as? UIWindowScene }).first {
            window = UIWindow(windowScene: scene)
            window.frame = CGRect(origin: .zero, size: CGSize(width: 402, height: 874))
        } else {
            window = UIWindow(frame: CGRect(origin: .zero, size: CGSize(width: 402, height: 874)))
        }
        window.windowLevel = .alert + 1
        window.rootViewController = UIHostingController(rootView: root)
        window.makeKeyAndVisible()
        window.layoutIfNeeded()
    }

    /// Presents the sheet and waits for bob's tray to come to rest.
    func present() async throws {
        if state.inSheet {
            state.isSheetPresented = true
            await settle()
        }
        dimsBeforeTray = Set(dimmingViews().map(ObjectIdentifier.init))
        state.isPresented = true
        try await waitUntil { self.top(of: "bob") != nil }
        await settle()
    }

    func tearDown() {
        window.rootViewController?.dismiss(animated: false)
        window.isHidden = true
        window.rootViewController = nil
    }

    /// The window-space top of `name`'s page as drawn this frame, or nil when it isn't in the window.
    func top(of name: String) -> CGFloat? {
        probes.drawnTop(of: name, in: window)
    }

    /// How opaque `name`'s page draws this frame, or 0 when it isn't in the window.
    func drawnOpacity(of name: String) -> Float {
        probes.drawnOpacity(of: name, in: window)
    }

    /// How dark the tray's dim draws this frame: the strongest of the dimming views that came with
    /// the tray, by drawn opacity times the alpha of their color. A sheet under the tray keeps its own.
    func backdropDim() -> Float {
        var strongest: Float = 0
        for view in dimmingViews() where !view.isHidden && !dimsBeforeTray.contains(ObjectIdentifier(view)) {
            var alpha: CGFloat = 0
            view.backgroundColor?.getWhite(nil, alpha: &alpha)
            strongest = max(strongest, (view.layer.presentation() ?? view.layer).opacity * Float(alpha))
        }
        return strongest
    }

    private func dimmingViews() -> [UIView] {
        var found: [UIView] = []
        var stack: [UIView] = [window]
        while let view = stack.popLast() {
            stack.append(contentsOf: view.subviews)
            if NSStringFromClass(type(of: view)).hasSuffix("DimmingView") { found.append(view) }
        }
        return found
    }

    func nextFrame() async {
        try? await Task.sleep(for: .milliseconds(8))
    }

    func wait(seconds: Double) async {
        try? await Task.sleep(for: .seconds(seconds))
    }

    /// Lets every animation in flight finish.
    func settle() async {
        await wait(seconds: 1.2)
    }

    func waitUntil(timeout: Double = 4, _ condition: () -> Bool) async throws {
        let deadline = Date().addingTimeInterval(timeout)
        while !condition() {
            guard Date() < deadline else {
                Issue.record("Timed out waiting")
                throw CancellationError()
            }
            await nextFrame()
        }
    }
}

@MainActor @Observable
final class TrayQueueSheetState {
    var inSheet = false
    var isSheetPresented = false
    var isPresented = false
    var dismissals = 0
}

private struct TrayQueueSheetRoot: View {

    @Bindable var state: TrayQueueSheetState
    let flow: TrayFlow<String>
    let probes: TrayQueueProbes
    let send: TrayQueueSend
    let tall: Set<String>
    let reduceMotion: Bool

    var body: some View {
        if state.inSheet {
            Color.black
                .ignoresSafeArea()
                .sheet(isPresented: $state.isSheetPresented) { trayPresenter }
        } else {
            trayPresenter
        }
    }

    private var trayPresenter: some View {
        Color.black
            .ignoresSafeArea()
            .tray(isPresented: $state.isPresented, onDismiss: { state.dismissals += 1 }) {
                TrayQueueInvite(flow: flow, probes: probes, send: send, tall: tall)
                    .environment(\._accessibilityReduceMotion, reduceMotion)
            }
    }
}

private struct TrayQueueInvite: View {

    let flow: TrayFlow<String>
    let probes: TrayQueueProbes
    let send: TrayQueueSend
    let tall: Set<String>

    var body: some View {
        TrayStack(flow: flow, actions: { _ in
            [TrayAction(swipe: "Swipe to Invite", action: {})]
        }) { name in
            TrayPage(title: "Invite @\(name)") {
                VStack(spacing: 0) {
                    TrayQueueProbe(name: name, probes: probes)
                        .frame(height: 20)
                    Color.clear
                        .frame(height: tall.contains(name) ? TrayQueueSheetHost.tallExtra : 0)
                }
            }
            // Stands in for the swipe's commit, which a hosted test can't drag.
            .preference(key: SwipeControlHoldsTrayKey.self, value: send.isRunning)
        }
    }
}

// MARK: - Probes

/// The probe views in the window, by the name of the tray each one sits in.
@MainActor
final class TrayQueueProbes {

    private var views: [String: [TrayQueueProbeView]] = [:]

    func register(_ view: TrayQueueProbeView, as name: String) {
        views[name, default: []].append(view)
    }

    /// The top of the highest of `name`'s probes that is in `window`, read from what Core Animation
    /// draws this frame rather than from where the views will end up.
    func drawnTop(of name: String, in window: UIWindow) -> CGFloat? {
        let tops = (views[name] ?? [])
            .filter { $0.window === window }
            .map { Self.drawnOrigin(of: $0.layer, in: window.layer).y }
        return tops.min()
    }

    /// The drawn opacity of the most opaque of `name`'s probes in `window`: each layer's opacity this
    /// frame, multiplied up to the window.
    func drawnOpacity(of name: String, in window: UIWindow) -> Float {
        let opacities = (views[name] ?? [])
            .filter { $0.window === window }
            .map { probe in
                var opacity: Float = 1
                var layer: CALayer? = probe.layer
                while let current = layer, current !== window.layer {
                    opacity *= (current.presentation() ?? current).opacity
                    layer = current.superlayer
                }
                return opacity
            }
        return opacities.max() ?? 0
    }

    private static func drawnOrigin(of layer: CALayer, in root: CALayer) -> CGPoint {
        var point = layer.bounds.origin
        var current = layer
        while let parent = current.superlayer {
            // Each hop moves by the drawn frame, a transform included, and the parent's scroll.
            let drawn = current.presentation() ?? current
            point.x += drawn.frame.minX - drawn.bounds.minX
            point.y += drawn.frame.minY - drawn.bounds.minY
            if parent === root { break }
            current = parent
        }
        return point
    }
}

private struct TrayQueueProbe: UIViewRepresentable {

    let name: String
    let probes: TrayQueueProbes

    func makeUIView(context: Context) -> TrayQueueProbeView {
        let view = TrayQueueProbeView()
        probes.register(view, as: name)
        return view
    }

    func updateUIView(_ view: TrayQueueProbeView, context: Context) {}
}

final class TrayQueueProbeView: UIView {}

// MARK: - Send

/// A send the test starts and finishes by hand, reported the way a swipe reports a send that holds
/// its tray.
@MainActor @Observable
final class TrayQueueSend {
    var isRunning = false
}
