//
//  TrayTextMorphTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import SwiftUI
import Testing
import FlipcashCore
@testable import FlipcashUI

@MainActor
@Suite("Tray text morph: the amount flying between the amount page and the ticket")
struct TrayTextMorphTests {

    // MARK: - Fixtures -

    static func glyphs(_ text: String, ghostSuffix: String = "") -> [TrayMorphGlyph] {
        text.map { TrayMorphGlyph(character: $0, opacity: 1) }
            + ghostSuffix.map { TrayMorphGlyph(character: $0, opacity: 0.2) }
    }

    static func entry(_ text: String, ghostSuffix: String = "", frame: CGRect = CGRect(x: 140, y: 120, width: 64, height: 71.6)) -> TrayMorphEndpoint {
        TrayMorphEndpoint(frame: frame, glyphs: glyphs(text, ghostSuffix: ghostSuffix), pointSize: 60)
    }

    static func headline(_ text: String, frame: CGRect = CGRect(x: 250, y: 90, width: 92, height: 20.3)) -> TrayMorphEndpoint {
        TrayMorphEndpoint(frame: frame, glyphs: glyphs(text), pointSize: 17)
    }

    /// A model whose animations apply at once and whose completions wait until a test runs them.
    @MainActor final class Harness {
        let model = TrayTextMorphModel()
        var completions: [() -> Void] = []

        init() {
            model.animate = { [unowned self] change, completion in
                change()
                completions.append(completion)
            }
        }

        func finishAnimations() {
            let pending = completions
            completions = []
            pending.forEach { $0() }
        }
    }

    // MARK: - Plan -

    @Test("A group's \"$5\" extends to \"$5.00 each\": the shared digits carry, the rest fades in")
    func planExtendsEntry() throws {
        let plan = try #require(TrayTextMorphPlan(entry: Self.entry("$5"), headline: Self.headline("$5.00 each")))
        #expect(plan.runs == [
            .init(text: "$5", entry: 1, headline: 1),
            .init(text: ".00 each", entry: 0, headline: 1),
        ])
    }

    @Test("A ghost decimal starts at its 0.2 and fills in as it lands")
    func planCarriesGhosts() throws {
        let plan = try #require(TrayTextMorphPlan(entry: Self.entry("$5.5", ghostSuffix: "0"), headline: Self.headline("$5.50 each")))
        #expect(plan.runs == [
            .init(text: "$5.5", entry: 1, headline: 1),
            .init(text: "0", entry: 0.2, headline: 1),
            .init(text: " each", entry: 0, headline: 1),
        ])
    }

    @Test("A DM's \"$12.5\" with its ghost lands on \"$12.50\" with nothing extra")
    func planForDirectMessage() throws {
        let plan = try #require(TrayTextMorphPlan(entry: Self.entry("$12.5", ghostSuffix: "0"), headline: Self.headline("$12.50")))
        #expect(plan.runs == [
            .init(text: "$12.5", entry: 1, headline: 1),
            .init(text: "0", entry: 0.2, headline: 1),
        ])
    }

    @Test("Text that differs beyond one extending the other doesn't morph", arguments: [
        ("5 €", "5,00 €"),
        ("$5", "CA$5.00"),
        ("$6", "$5.00 each"),
    ])
    func planSkipsDifferentText(entry: String, headline: String) {
        #expect(TrayTextMorphPlan(entry: Self.entry(entry), headline: Self.headline(headline)) == nil)
    }

    @Test("An empty end has nothing to carry")
    func planSkipsEmpty() {
        #expect(TrayTextMorphPlan(entry: Self.entry(""), headline: Self.headline("$5.00 each")) == nil)
        #expect(TrayTextMorphPlan(entry: Self.entry("$5"), headline: Self.headline("")) == nil)
    }

    @Test("At each end the flier sits exactly on that end's measured text, at its size and opacities")
    func layoutMatchesEnds() throws {
        let entry = Self.entry("$5")
        let headline = Self.headline("$5.00 each")
        let plan = try #require(TrayTextMorphPlan(entry: entry, headline: headline))

        let start = plan.layout(at: 0)
        #expect(start.pointSize == 60)
        #expect(start.leftX == entry.frame.minX)
        #expect(start.centerY == entry.frame.midY)
        #expect(start.opacities == [1, 0])

        let end = plan.layout(at: 1)
        #expect(end.pointSize == 17)
        #expect(end.leftX == headline.frame.minX)
        #expect(end.centerY == headline.frame.midY)
        #expect(end.opacities == [1, 1])
    }

    @Test("Text only one end has stays clear while the flier is still large, then fades in")
    func layoutHoldsTailBackEarly() throws {
        let plan = try #require(TrayTextMorphPlan(entry: Self.entry("$5"), headline: Self.headline("$5.00 each")))
        #expect(plan.layout(at: 0.3).opacities[1] == 0)
        let late = plan.layout(at: 0.8).opacities[1]
        #expect(late > 0 && late < 1)
        // The carried digits never dim.
        #expect(plan.layout(at: 0.5).opacities[0] == 1)
    }

    @Test("Halfway, size and place are halfway between the ends")
    func layoutInterpolates() throws {
        let entry = Self.entry("$5")
        let headline = Self.headline("$5.00 each")
        let plan = try #require(TrayTextMorphPlan(entry: entry, headline: headline))
        let mid = plan.layout(at: 0.5)
        #expect(mid.pointSize == (entry.pointSize + headline.pointSize) / 2)
        #expect(mid.leftX == (entry.frame.minX + headline.frame.minX) / 2)
        #expect(mid.centerY == (entry.frame.midY + headline.frame.midY) / 2)
    }

    // MARK: - Size -

    @Test("A full-height line is its nominal size; a line shrunk to fit is that much smaller")
    func fittedPointSize() {
        #expect(TrayMorphEndpoint.fittedPointSize(nominal: 60, measuredHeight: 71.6, naturalHeight: 71.6) == 60)
        #expect(TrayMorphEndpoint.fittedPointSize(nominal: 60, measuredHeight: 71, naturalHeight: 71.6) == 60)
        #expect(TrayMorphEndpoint.fittedPointSize(nominal: 60, measuredHeight: 35.8, naturalHeight: 71.6) == 30)
    }

    @Test("An unshrunk amount lays out a full line, so it morphs at its nominal size")
    func textLaysOutAFullLine() {
        let font = AppFont.default(size: 60, weight: .bold)
        let host = UIHostingController(rootView: Text("$5").font(font))
        let height = host.sizeThatFits(in: CGSize(width: 1000, height: 1000)).height
        let natural = font.lineHeight(at: .large)
        #expect(TrayMorphEndpoint.fittedPointSize(nominal: 60, measuredHeight: height, naturalHeight: natural) == 60)
    }

    // MARK: - Model -

    @Test("Amount to title: the headline hides until measured, then both ends hide while the amount flies, and the headline shows once it lands")
    func flightLifecycle() throws {
        let harness = Harness()
        let model = harness.model
        model.setActive(.entry)
        model.report(.entry, Self.entry("$5"), from: UUID())
        #expect(model.hidden(active: .entry).isEmpty)

        // The tray has moved on; the container reads the new end before its change handler runs.
        #expect(model.hidden(active: .headline) == [.headline])
        model.setActive(.headline)
        #expect(model.flight == nil)
        #expect(model.hidden(active: .headline) == [.headline])

        model.report(.headline, Self.headline("$5.00 each"), from: UUID())
        let flight = try #require(model.flight)
        #expect(flight.destination == .headline)
        #expect(model.position == 1)
        #expect(model.hidden(active: .headline) == [.entry, .headline])

        harness.finishAnimations()
        #expect(model.flight == nil)
        #expect(model.settled == .headline)
        #expect(model.hidden(active: .headline).isEmpty)
    }

    @Test("The source is the amount as it last settled, not the collapsing page's later frames")
    func retiredViewIsIgnored() throws {
        let harness = Harness()
        let model = harness.model
        let amountView = UUID()
        let settledFrame = CGRect(x: 140, y: 120, width: 64, height: 71.6)
        model.setActive(.entry)
        model.report(.entry, Self.entry("$5", frame: settledFrame), from: amountView)
        model.setActive(.headline)
        model.report(.entry, Self.entry("$5", frame: CGRect(x: 140, y: 0, width: 64, height: 0)), from: amountView)
        model.report(.headline, Self.headline("$5.00 each"), from: UUID())

        let flight = try #require(model.flight)
        #expect(flight.plan.entry.frame == settledFrame)
    }

    @Test("A new page measured before the tray's change lands still flies")
    func destinationReportedFirst() throws {
        let harness = Harness()
        let model = harness.model
        model.setActive(.entry)
        model.report(.entry, Self.entry("$5"), from: UUID())
        model.report(.headline, Self.headline("$5.00 each"), from: UUID())
        model.setActive(.headline)
        #expect(try #require(model.flight).destination == .headline)
    }

    @Test("Title to review keeps the same ticket, so nothing flies")
    func sameEndDoesNotFly() {
        let harness = Harness()
        let model = harness.model
        model.setActive(.entry)
        model.report(.entry, Self.entry("$5"), from: UUID())
        model.setActive(.headline)
        model.report(.headline, Self.headline("$5.00 each"), from: UUID())
        harness.finishAnimations()

        model.setActive(.headline)
        model.report(.headline, Self.headline("$5.00 each", frame: CGRect(x: 250, y: 92, width: 92, height: 20.3)), from: UUID())
        #expect(model.flight == nil)
        #expect(model.hidden(active: .headline).isEmpty)
    }

    @Test("Reduce Motion: nothing flies and nothing hides")
    func reduceMotionSkipsFlight() {
        let harness = Harness()
        let model = harness.model
        model.isEnabled = false
        model.setActive(.entry)
        model.report(.entry, Self.entry("$5"), from: UUID())
        #expect(model.hidden(active: .headline).isEmpty)
        model.setActive(.headline)
        model.report(.headline, Self.headline("$5.00 each"), from: UUID())
        #expect(model.flight == nil)
        #expect(model.hidden(active: .headline).isEmpty)
        #expect(harness.completions.isEmpty)
    }

    @Test("Different text: the pages swap with their plain fade and the headline shows straight away")
    func differentTextSettles() {
        let harness = Harness()
        let model = harness.model
        model.setActive(.entry)
        model.report(.entry, Self.entry("5 €"), from: UUID())
        model.setActive(.headline)
        model.report(.headline, Self.headline("5,00 €"), from: UUID())
        #expect(model.flight == nil)
        #expect(model.settled == .headline)
        #expect(model.hidden(active: .headline).isEmpty)
    }

    @Test("Going back partway turns the flight around; the first flight's landing is ignored")
    func reversalRetargets() throws {
        let harness = Harness()
        let model = harness.model
        model.setActive(.entry)
        model.report(.entry, Self.entry("$5"), from: UUID())
        model.setActive(.headline)
        model.report(.headline, Self.headline("$5.00 each"), from: UUID())
        let outbound = try #require(model.flight)

        model.setActive(.entry)
        let inbound = try #require(model.flight)
        #expect(inbound.destination == .entry)
        #expect(inbound.generation != outbound.generation)
        #expect(model.position == 0)

        model.land(generation: outbound.generation)
        #expect(model.flight != nil)
        model.land(generation: inbound.generation)
        #expect(model.flight == nil)
        #expect(model.settled == .entry)
        #expect(model.hidden(active: .entry).isEmpty)
    }

    @Test("Back from the ticket to the amount flies the other way")
    func flightBack() throws {
        let harness = Harness()
        let model = harness.model
        model.setActive(.entry)
        model.report(.entry, Self.entry("$5"), from: UUID())
        model.setActive(.headline)
        model.report(.headline, Self.headline("$5.00 each"), from: UUID())
        harness.finishAnimations()

        model.setActive(.entry)
        #expect(model.hidden(active: .entry) == [.entry])
        model.report(.entry, Self.entry("$5"), from: UUID())
        #expect(try #require(model.flight).destination == .entry)
        #expect(model.position == 0)
        harness.finishAnimations()
        #expect(model.settled == .entry)
    }

    // MARK: - Review round 1 -

    @Test("A wrapped end doesn't morph: the flier draws one line")
    func planSkipsWrappedEnd() {
        var wrapped = Self.headline("$5.00 each")
        wrapped.isOneLine = false
        #expect(TrayTextMorphPlan(entry: Self.entry("$5"), headline: wrapped) == nil)
        var wrappedEntry = Self.entry("$5")
        wrappedEntry.isOneLine = false
        #expect(TrayTextMorphPlan(entry: wrappedEntry, headline: Self.headline("$5.00 each")) == nil)
    }

    @Test("One line holds layout rounding; a second line doesn't")
    func holdsOneLine() {
        #expect(TrayMorphEndpoint.holdsOneLine(measuredHeight: 20.3, naturalHeight: 20.3))
        #expect(TrayMorphEndpoint.holdsOneLine(measuredHeight: 21, naturalHeight: 20.3))
        #expect(!TrayMorphEndpoint.holdsOneLine(measuredHeight: 40.6, naturalHeight: 20.3))
        #expect(TrayMorphEndpoint.holdsOneLine(measuredHeight: 40.6, naturalHeight: 0))
    }

    @Test("Text only the entry has fades out early on the way to the headline")
    func planEntryLongerThanHeadline() throws {
        let plan = try #require(TrayTextMorphPlan(entry: Self.entry("$12.50"), headline: Self.headline("$12.5")))
        #expect(plan.runs == [
            .init(text: "$12.5", entry: 1, headline: 1),
            .init(text: "0", entry: 1, headline: 0),
        ])
        #expect(plan.layout(at: 0).opacities == [1, 1])
        let early = plan.layout(at: 0.3).opacities[1]
        #expect(early > 0 && early < 1)
        #expect(plan.layout(at: 0.6).opacities[1] == 0)
        #expect(plan.layout(at: 1).opacities == [1, 0])
    }

    @Test("A digit typed during the flight back that breaks the match drops the flier and shows the amount")
    func incompatibleEditMidFlightSettles() throws {
        let harness = Harness()
        let model = harness.model
        model.setActive(.entry)
        model.report(.entry, Self.entry("$5"), from: UUID())
        model.setActive(.headline)
        model.report(.headline, Self.headline("$5.00 each"), from: UUID())
        harness.finishAnimations()

        model.setActive(.entry)
        model.report(.entry, Self.entry("$5"), from: UUID())
        #expect(try #require(model.flight).destination == .entry)

        model.report(.entry, Self.entry("$56"), from: UUID())
        #expect(model.flight == nil)
        #expect(model.settled == .entry)
        #expect(model.position == 0)
        #expect(model.hidden(active: .entry).isEmpty)
    }

    @Test("A destination that moves mid-flight retargets the same flight")
    func destinationMovesMidFlight() throws {
        let harness = Harness()
        let model = harness.model
        model.setActive(.entry)
        model.report(.entry, Self.entry("$5"), from: UUID())
        model.setActive(.headline)
        let ticket = UUID()
        model.report(.headline, Self.headline("$5.00 each"), from: ticket)
        let first = try #require(model.flight)

        let moved = CGRect(x: 250, y: 300, width: 92, height: 20.3)
        model.report(.headline, Self.headline("$5.00 each", frame: moved), from: ticket)
        let retargeted = try #require(model.flight)
        #expect(retargeted.generation == first.generation)
        #expect(retargeted.plan.headline.frame == moved)
    }

    @Test("Reduce Motion turned on mid-flight drops the flier and shows the current page's amount")
    func reduceMotionMidFlight() throws {
        let harness = Harness()
        let model = harness.model
        model.setActive(.entry)
        model.report(.entry, Self.entry("$5"), from: UUID())
        model.setActive(.headline)
        model.report(.headline, Self.headline("$5.00 each"), from: UUID())
        _ = try #require(model.flight)

        model.isEnabled = false
        #expect(model.flight == nil)
        #expect(model.settled == .headline)
        #expect(model.position == 1)
        #expect(model.hidden(active: .headline).isEmpty)
    }

    @Test("Back from a title the amount didn't fly to: the amount page's own view shows again")
    func backAfterUnmatchedTextShowsAmount() {
        let harness = Harness()
        let model = harness.model
        let amountView = UUID()
        model.setActive(.entry)
        model.report(.entry, Self.entry("5 €"), from: amountView)
        model.setActive(.headline)
        model.report(.headline, Self.headline("5,00 €"), from: UUID())
        #expect(model.settled == .headline)

        // The amount page reversed before it finished fading out: the same view, unmoved.
        model.setActive(.entry)
        #expect(model.hidden(active: .entry) == [.entry])
        model.report(.entry, Self.entry("5 €"), from: amountView)
        #expect(model.flight == nil)
        #expect(model.settled == .entry)
        #expect(model.hidden(active: .entry).isEmpty)
    }

    // MARK: - Amount field glyphs -

    static func amountGlyphs(_ content: String) -> (text: String, opacities: [Double]) {
        let field = AmountField(
            content: .constant(content),
            defaultValue: .number("0"),
            prefix: .none,
            formatter: .fiat(currency: .usd, minimumFractionDigits: 0),
            suffix: nil,
            font: .default(size: 60, weight: .bold),
            height: 70
        )
        let glyphs = field.morphGlyphs
        return (String(glyphs.map(\.character)), glyphs.map(\.opacity))
    }

    @Test("The amount field's glyphs: ghost decimals at 0.2, grouping drawn as shown", arguments: [
        ("5", "$5", [1, 1] as [Double]),
        ("5.", "$5.00", [1, 1, 1, 0.2, 0.2]),
        ("5.5", "$5.50", [1, 1, 1, 1, 0.2]),
        ("1234", "$1,234", [1, 1, 1, 1, 1, 1]),
    ])
    func amountFieldGlyphs(content: String, text: String, opacities: [Double]) {
        let glyphs = Self.amountGlyphs(content)
        #expect(glyphs.text == text)
        #expect(glyphs.opacities == opacities)
    }

    @Test("\"5.5\" as the amount field draws it extends to the ticket's \"$5.50 each\"")
    func amountFieldGlyphsExtendHeadline() throws {
        let field = AmountField(
            content: .constant("5.5"),
            defaultValue: .number("0"),
            prefix: .none,
            formatter: .fiat(currency: .usd, minimumFractionDigits: 0),
            suffix: nil,
            font: .default(size: 60, weight: .bold),
            height: 70
        )
        let entry = TrayMorphEndpoint(frame: CGRect(x: 140, y: 120, width: 120, height: 71.6), glyphs: field.morphGlyphs, pointSize: 60)
        let plan = try #require(TrayTextMorphPlan(entry: entry, headline: Self.headline("$5.50 each")))
        #expect(plan.runs.map(\.text).joined() == "$5.50 each")
    }

    // MARK: - Hosted -

    @MainActor final class Probe {
        var frames: [String: CGRect] = [:]
        var hidden: Set<TrayTextMorphEnd>? { history.last }
        /// Every hidden set the tray handed its ends, in order.
        var history: [Set<TrayTextMorphEnd>] = []
    }

    @MainActor @Observable final class Driver {
        var active: TrayTextMorphEnd = .entry
    }

    static func host(_ view: some View) -> UIWindow {
        let window = UIWindow(frame: CGRect(x: 0, y: 0, width: 390, height: 400))
        window.rootViewController = UIHostingController(rootView: view)
        window.isHidden = false
        window.layoutIfNeeded()
        return window
    }

    /// Lets the hosted views lay out and run their change handlers, up to a bound.
    static func render(until condition: () -> Bool) async {
        for _ in 0..<100 {
            if condition() { return }
            try? await Task.sleep(for: .milliseconds(10))
        }
    }

    struct HiddenProbe: View {
        let probe: Probe
        @Environment(\.trayTextMorphHidden) private var hidden
        var body: some View {
            Color.clear.frame(width: 1, height: 1)
                .onChange(of: hidden, initial: true) { probe.history.append(hidden) }
        }
    }

    struct TwoEnds: View {
        let driver: Driver
        let probe: Probe
        var body: some View {
            VStack(alignment: .leading, spacing: 20) {
                Text("5 €").trayTextMorphEnd(.entry, glyphs: TrayTextMorphTests.glyphs("5 €"), font: .default(size: 60, weight: .bold))
                Text("5,00 €").trayTextMorphEnd(.headline, glyphs: TrayTextMorphTests.glyphs("5,00 €"), font: .default(size: 17, weight: .semibold))
                HiddenProbe(probe: probe)
            }
            .trayTextMorph(active: driver.active, isEnabled: true)
        }
    }

    @Test("Ends that never move still show once their page is active, forward and back")
    func unmovedEndsShowAgain() async {
        let driver = Driver()
        let probe = Probe()
        let window = Self.host(TwoEnds(driver: driver, probe: probe))
        await Self.render { probe.hidden == [] }
        #expect(probe.hidden == [])

        // Each step waits for the tray to hide the incoming end, then for it to show.
        driver.active = .headline
        var before = probe.history.count
        await Self.render { probe.history.count > before && probe.hidden == [] }
        #expect(probe.history.count > before)
        #expect(probe.hidden == [])

        driver.active = .entry
        before = probe.history.count
        await Self.render { probe.history.count > before && probe.hidden == [] }
        #expect(probe.history.count > before)
        #expect(probe.hidden == [])
        window.isHidden = true
    }

    struct Placement: View {
        let probe: Probe
        let place: CGRect?
        var body: some View {
            ZStack(alignment: .topLeading) {
                Color.clear
                Text("$5.00")
                    .font(.system(size: 17, weight: .semibold))
                    .fixedSize()
                    .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(TrayTextMorph.space)) } action: { probe.frames["end"] = $0 }
                    .padding(.leading, 40)
                    .padding(.top, 60)
            }
            .overlay(alignment: .topLeading) {
                if let place {
                    Text("$5.00")
                        .font(.system(size: 17, weight: .semibold))
                        .onGeometryChange(for: CGRect.self) { $0.frame(in: .named(TrayTextMorph.space)) } action: { probe.frames["flier"] = $0 }
                        .trayTextMorphPlaced(leftX: place.minX, centerY: place.midY)
                }
            }
            .frame(width: 390, height: 300)
            .coordinateSpace(.named(TrayTextMorph.space))
        }
    }

    @Test("The flier lands on the end's measured text in either layout direction", arguments: [LayoutDirection.leftToRight, .rightToLeft])
    func placementMatchesEnd(direction: LayoutDirection) async throws {
        let probe = Probe()
        let measuring = Self.host(Placement(probe: probe, place: nil).environment(\.layoutDirection, direction))
        await Self.render { probe.frames["end"] != nil }
        let end = try #require(probe.frames["end"])
        measuring.isHidden = true

        let placing = Self.host(Placement(probe: probe, place: end).environment(\.layoutDirection, direction))
        await Self.render { probe.frames["flier"] != nil }
        let flier = try #require(probe.frames["flier"])
        #expect(abs(flier.minX - end.minX) < 0.5)
        #expect(abs(flier.midY - end.midY) < 0.5)
        placing.isHidden = true
    }
}
