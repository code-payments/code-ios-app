//
//  TrayTextMorph.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI

// MARK: - Ends

/// The two places a tray shows the same amount: where it's typed, and the ticket headline that
/// repeats it on the later pages. The amount flies between them when the tray changes page.
public enum TrayTextMorphEnd: Hashable, Sendable {
    /// The large amount on the amount page.
    case entry
    /// The amount in the ticket's top row.
    case headline

    /// Where this end sits on the flier's one axis: the entry at 0, the headline at 1. A flight
    /// animates toward its destination's position, so a flight reversed partway turns back
    /// from wherever it got to.
    var position: Double {
        switch self {
        case .entry: 0
        case .headline: 1
        }
    }
}

/// One character an end draws, at the opacity it draws it (a ghost decimal draws at 0.2).
nonisolated struct TrayMorphGlyph: Equatable, Sendable {
    let character: Character
    let opacity: Double
}

/// How one end draws its text, measured in the tray's coordinate space.
nonisolated struct TrayMorphEndpoint: Equatable, Sendable {
    /// The glyph run's frame in ``TrayTextMorph/space``.
    var frame: CGRect
    var glyphs: [TrayMorphGlyph]
    /// The point size the glyphs render at, after any shrink to fit.
    var pointSize: CGFloat
    /// False once the text wraps (large Dynamic Type, a long amount): the flier draws one line,
    /// so a wrapped end doesn't morph.
    var isOneLine = true

    /// Whether a measured frame holds one line of text at `naturalHeight` a line, with room for
    /// layout rounding but not for a second line.
    static func holdsOneLine(measuredHeight: CGFloat, naturalHeight: CGFloat) -> Bool {
        naturalHeight <= 0 || measuredHeight <= naturalHeight * 1.5
    }

    /// The point size an end renders at: `nominal`, unless the measured line is shorter than a
    /// full line, which means the text was shrunk to fit and renders that much smaller.
    static func fittedPointSize(nominal: CGFloat, measuredHeight: CGFloat, naturalHeight: CGFloat) -> CGFloat {
        guard naturalHeight > 0, measuredHeight > 0 else { return nominal }
        let ratio = measuredHeight / naturalHeight
        // A line within 2% of full height is the full size; layout rounding alone moves it that much.
        return ratio < 0.98 ? nominal * ratio : nominal
    }
}

// MARK: - Plan

/// What the flier draws between the entry and the headline: one string covering both ends,
/// cut into runs that fade between each end's opacity, sized and placed between the two
/// measured frames. `nil` when the two strings differ beyond one extending the other (a
/// currency placed after the number, say), so unrelated text never morphs, and when either end
/// wraps onto a second line.
nonisolated struct TrayTextMorphPlan: Equatable, Sendable {

    /// A stretch of the string whose glyphs share an opacity at each end.
    struct Run: Equatable, Sendable {
        var text: String
        /// Opacity at the entry.
        var entry: Double
        /// Opacity at the headline.
        var headline: Double
    }

    /// The flier's state at one position between the ends.
    struct Layout: Equatable, Sendable {
        var pointSize: CGFloat
        var leftX: CGFloat
        var centerY: CGFloat
        var opacities: [Double]
    }

    let runs: [Run]
    let entry: TrayMorphEndpoint
    let headline: TrayMorphEndpoint

    init?(entry: TrayMorphEndpoint, headline: TrayMorphEndpoint) {
        let from = entry.glyphs.map(\.character)
        let to = headline.glyphs.map(\.character)
        guard !from.isEmpty, !to.isEmpty, entry.isOneLine, headline.isOneLine else { return nil }
        let shared = min(from.count, to.count)
        guard Array(from.prefix(shared)) == Array(to.prefix(shared)) else { return nil }

        let longer = from.count >= to.count ? from : to
        var runs: [Run] = []
        for index in longer.indices {
            let atEntry = index < entry.glyphs.count ? entry.glyphs[index].opacity : 0
            let atHeadline = index < headline.glyphs.count ? headline.glyphs[index].opacity : 0
            if let last = runs.last, last.entry == atEntry, last.headline == atHeadline {
                runs[runs.count - 1].text.append(longer[index])
            } else {
                runs.append(Run(text: String(longer[index]), entry: atEntry, headline: atHeadline))
            }
        }
        self.runs = runs
        self.entry = entry
        self.headline = headline
    }

    /// The flier at `position`, 0 at the entry and 1 at the headline, its left edge between the
    /// ends' left edges. Glyphs only one end draws stay hidden while the flier is far from that
    /// end's size, so the large amount never carries the headline's extra text (or the reverse).
    func layout(at position: Double) -> Layout {
        let t = min(max(position, 0), 1)
        func lerp(_ a: CGFloat, _ b: CGFloat) -> CGFloat { a + (b - a) * t }
        func ramp(_ lower: Double, _ upper: Double) -> Double {
            min(max((t - lower) / (upper - lower), 0), 1)
        }
        let opacities = runs.map { run -> Double in
            if run.entry == 0 { return run.headline * ramp(0.4, 1) }
            if run.headline == 0 { return run.entry * (1 - ramp(0, 0.6)) }
            return run.entry + (run.headline - run.entry) * t
        }
        return Layout(
            pointSize: lerp(entry.pointSize, headline.pointSize),
            leftX: lerp(entry.frame.minX, headline.frame.minX),
            centerY: lerp(entry.frame.midY, headline.frame.midY),
            opacities: opacities
        )
    }
}

// MARK: - Model

/// Tracks the two ends, decides when the amount flies, and keeps the flight's state.
///
/// An end is measured only while its page is the active one: once the tray leaves a page, that
/// page's view is retired and its reports (it keeps reporting while it collapses) are ignored,
/// so the source frame is the last settled one. A flight starts once the incoming end has
/// reported its frame, and lands when its animation is removed.
@MainActor @Observable
final class TrayTextMorphModel {

    struct Flight: Equatable {
        var plan: TrayTextMorphPlan
        var destination: TrayTextMorphEnd
        var generation: Int
    }

    /// False under Reduce Motion: pages swap with their plain fade and nothing flies. Turning it
    /// off mid-flight drops the flight and shows the current page's own amount.
    var isEnabled = true {
        didSet {
            guard !isEnabled, let active else { return }
            flight = nil
            settled = active
            position = active.position
        }
    }

    /// Where the flier sits: ``TrayTextMorphEnd/position`` of the end it last rested at.
    private(set) var position: Double = 0
    private(set) var flight: Flight?
    /// The end currently shown on its own, with nothing in flight toward the other.
    private(set) var settled: TrayTextMorphEnd?

    /// Animates `position` toward a target and calls back once it lands. Tests swap it for a
    /// plain assignment, since no animation completes without a render.
    @ObservationIgnored
    var animate: (_ change: @escaping () -> Void, _ completion: @escaping () -> Void) -> Void = { change, completion in
        withAnimation(TrayMotion.textMorph.animation, completionCriteria: .removed, change, completion: completion)
    }

    @ObservationIgnored private var active: TrayTextMorphEnd?
    /// Each end's latest measurement. A left end keeps its last one: it is the next flight's source.
    @ObservationIgnored private var endpoints: [TrayTextMorphEnd: TrayMorphEndpoint] = [:]
    /// Ends measured by a live view since the tray last left them.
    @ObservationIgnored private var fresh: Set<TrayTextMorphEnd> = []
    @ObservationIgnored private var reporters: [TrayTextMorphEnd: UUID] = [:]
    /// Views on pages the tray has left. They keep reporting while they collapse.
    @ObservationIgnored private var retired: Set<UUID> = []
    @ObservationIgnored private var generation = 0

    /// The ends that must not draw: both while the flier carries the text, and the incoming
    /// one while it waits for its first measurement. `active` is the container's current end,
    /// read directly so the incoming end hides on its first frame.
    func hidden(active: TrayTextMorphEnd) -> Set<TrayTextMorphEnd> {
        guard isEnabled else { return [] }
        if flight != nil { return [.entry, .headline] }
        if let settled, settled != active { return [active] }
        return []
    }

    /// Records an end's measurement from the view `instance`.
    func report(_ end: TrayTextMorphEnd, _ endpoint: TrayMorphEndpoint, from instance: UUID) {
        if retired.contains(instance) {
            // A left page collapsing. The same view showing its end again is live once more.
            guard end == active else { return }
            retired.remove(instance)
        }
        endpoints[end] = endpoint
        reporters[end] = instance
        fresh.insert(end)

        if var flight, flight.destination == end {
            // The destination settles while the card resizes: aim at where it is now.
            if let plan = makePlan() {
                flight.plan = plan
                self.flight = flight
            } else {
                // It no longer matches the other end (a digit typed during the flight back):
                // drop the flier and show the end as it is now.
                self.flight = nil
                settled = end
                position = end.position
            }
            return
        }
        if isEnabled, flight == nil, let settled, let active, settled != active, end == active {
            fly(to: active)
        }
    }

    /// The tray moved to a page showing `end`.
    func setActive(_ end: TrayTextMorphEnd) {
        let previous = active
        active = end
        guard let previous else {
            settled = end
            position = end.position
            return
        }
        guard previous != end else { return }

        // The page being left keeps its last settled frame as the source; its view is retired.
        if let reporter = reporters[previous] { retired.insert(reporter) }
        reporters[previous] = nil
        fresh.remove(previous)

        guard isEnabled else {
            settled = end
            position = end.position
            return
        }
        if var flight {
            // Turned back partway: the same flier heads home from wherever it is.
            generation += 1
            flight.destination = end
            flight.generation = generation
            self.flight = flight
            launch(flight)
            return
        }
        if settled == end { return }
        if fresh.contains(end) { fly(to: end) }
        // Otherwise the flight starts once the new page measures its end.
    }

    /// Ends flight `generation`, unless a later flight replaced it.
    func land(generation: Int) {
        guard let flight, flight.generation == generation else { return }
        settled = flight.destination
        self.flight = nil
    }

    // MARK: - Flight

    private func makePlan() -> TrayTextMorphPlan? {
        guard let entry = endpoints[.entry], let headline = endpoints[.headline] else { return nil }
        return TrayTextMorphPlan(entry: entry, headline: headline)
    }

    private func fly(to end: TrayTextMorphEnd) {
        guard let plan = makePlan() else {
            // Different text: no flight, the page's own fade carries the change.
            settled = end
            position = end.position
            return
        }
        generation += 1
        let flight = Flight(plan: plan, destination: end, generation: generation)
        self.flight = flight
        launch(flight)
    }

    private func launch(_ flight: Flight) {
        let generation = flight.generation
        let target = flight.destination.position
        animate({ [weak self] in
            self?.position = target
        }, { [weak self] in
            self?.land(generation: generation)
        })
    }
}

// MARK: - Views

/// The shared coordinate space a morph measures and draws in.
enum TrayTextMorph {
    static let space = "TrayTextMorph"
}

extension EnvironmentValues {
    @Entry var trayTextMorph: TrayTextMorphModel? = nil
    @Entry var trayTextMorphHidden: Set<TrayTextMorphEnd> = []
}

extension View {

    /// Flies the amount between its ``TrayTextMorphEnd`` views inside this tray when `active`
    /// changes. Mark the ends with `AmountField.morphs(as:)` and the ticket top row's `morph`.
    /// With `isEnabled` false (Reduce Motion) the ends show as they are and nothing flies.
    public func trayTextMorph(active: TrayTextMorphEnd, isEnabled: Bool) -> some View {
        modifier(TrayTextMorphContainer(active: active, isEnabled: isEnabled))
    }

    /// Marks this text as `end` of a tray's morph: measured, and hidden while the flier carries
    /// it. Does nothing outside a ``View/trayTextMorph(active:isEnabled:)`` or with no `end`.
    func trayTextMorphEnd(_ end: TrayTextMorphEnd?, glyphs: [TrayMorphGlyph], font: AppFont) -> some View {
        modifier(TrayTextMorphTag(end: end, glyphs: glyphs, font: font))
    }
}

private struct TrayTextMorphContainer: ViewModifier {
    let active: TrayTextMorphEnd
    let isEnabled: Bool

    @State private var model = TrayTextMorphModel()

    func body(content: Content) -> some View {
        content
            .environment(\.trayTextMorph, model)
            .environment(\.trayTextMorphHidden, model.hidden(active: active))
            .coordinateSpace(.named(TrayTextMorph.space))
            .overlay(alignment: .topLeading) {
                TrayTextMorphFlier(position: model.position, plan: model.flight?.plan)
                    .allowsHitTesting(false)
                    .accessibilityHidden(true)
            }
            .onChange(of: isEnabled, initial: true) { model.isEnabled = isEnabled }
            .onChange(of: active, initial: true) { model.setActive(active) }
    }
}

private struct TrayTextMorphTag: ViewModifier {
    let end: TrayTextMorphEnd?
    let glyphs: [TrayMorphGlyph]
    let font: AppFont

    @Environment(\.trayTextMorph) private var model
    @Environment(\.trayTextMorphHidden) private var hidden
    @Environment(\.dynamicTypeSize) private var dynamicTypeSize
    @State private var instance = UUID()
    @State private var lastReport = TrayTextMorphLastReport()

    @ViewBuilder
    func body(content: Content) -> some View {
        // Untagged text (every ticket in a chat transcript) and text outside a tray measure nothing.
        if let end, let model {
            let isHidden = hidden.contains(end)
            content
                .opacity(isHidden ? 0 : 1)
                .animation(nil, value: isHidden)
                .onGeometryChange(for: TrayMorphEndpoint.self) { proxy in
                    let frame = proxy.frame(in: .named(TrayTextMorph.space))
                    let natural = font.lineHeight(at: dynamicTypeSize)
                    return TrayMorphEndpoint(
                        frame: frame,
                        glyphs: glyphs,
                        pointSize: TrayMorphEndpoint.fittedPointSize(
                            nominal: font.pointSize(at: dynamicTypeSize),
                            measuredHeight: frame.height,
                            naturalHeight: natural
                        ),
                        isOneLine: TrayMorphEndpoint.holdsOneLine(measuredHeight: frame.height, naturalHeight: natural)
                    )
                } action: { endpoint in
                    lastReport.endpoint = endpoint
                    model.report(end, endpoint, from: instance)
                }
                .onChange(of: isHidden) { _, isHidden in
                    // Hidden while the model waits for this end's measurement. A view that comes
                    // back unmoved (its page reversed partway through fading out) reports no new
                    // geometry, so it repeats its last one rather than staying hidden.
                    guard isHidden, let endpoint = lastReport.endpoint else { return }
                    model.report(end, endpoint, from: instance)
                }
        } else {
            content
        }
    }
}

/// A tag's latest measurement, kept outside view state so recording it doesn't redraw the tag.
private final class TrayTextMorphLastReport {
    var endpoint: TrayMorphEndpoint?
}

extension View {

    /// Places this text with its left edge at `leftX` and its vertical centre at `centerY` of the
    /// morph's space. The ends measure their frames left to right whatever the layout direction,
    /// so the placement is pinned left to right too; the text inside keeps the tray's direction.
    func trayTextMorphPlaced(leftX: CGFloat, centerY: CGFloat) -> some View {
        modifier(TrayTextMorphPlacement(leftX: leftX, centerY: centerY))
    }
}

private struct TrayTextMorphPlacement: ViewModifier {
    let leftX: CGFloat
    let centerY: CGFloat

    @Environment(\.layoutDirection) private var layoutDirection

    func body(content: Content) -> some View {
        content
            .environment(\.layoutDirection, layoutDirection)
            .fixedSize()
            .frame(width: 0, height: 0, alignment: .leading)
            .position(x: leftX, y: centerY)
            .environment(\.layoutDirection, .leftToRight)
    }
}

/// Draws the text in flight: the plan's string at the size and place `position` gives,
/// leading edge and vertical centre pinned so it grows and shrinks in place.
private struct TrayTextMorphFlier: View, Animatable {
    var position: Double
    let plan: TrayTextMorphPlan?

    nonisolated var animatableData: Double {
        get { position }
        set { position = newValue }
    }

    var body: some View {
        if let plan {
            let layout = plan.layout(at: position)
            Text(attributed(plan: plan, layout: layout))
                .font(.system(size: layout.pointSize, weight: .semibold))
                .lineLimit(1)
                .trayTextMorphPlaced(leftX: layout.leftX, centerY: layout.centerY)
        }
    }

    private func attributed(plan: TrayTextMorphPlan, layout: TrayTextMorphPlan.Layout) -> AttributedString {
        var string = AttributedString()
        for (run, opacity) in zip(plan.runs, layout.opacities) {
            var part = AttributedString(run.text)
            part.foregroundColor = Color.textMain.opacity(opacity)
            string += part
        }
        return string
    }
}
