//
//  TicketFlightSettledTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Testing
import UIKit
import SwiftUI
@testable import FlipcashCore
@testable import FlipcashUI

/// `arm(settled:)` ends when the landed row is fully shown, not when `land` returns: the reveal's
/// fades run after it, in normal motion and under Reduce Motion alike. A landing that never reaches
/// a row, or is disarmed, ends at once.
@MainActor
@Suite("Ticket flight settled")
struct TicketFlightSettledTests {

    private let ticket = PaymentRequestTicket(
        audience: .group,
        headline: .amount("$1.00 each"),
        title: "Motion check",
        from: "From you · anyone in the group",
        status: .group(paidCount: 0, paidPayers: []),
        action: .collected(total: "$0.00")
    )

    /// A transcript whose reveal the test finishes by hand.
    @MainActor private final class FakeSlot: TicketFlightSlot {
        var window: UIWindow?
        var card: UIView?
        var holds = 0
        var cancels = 0
        var reveals: [@MainActor @Sendable () -> Void] = []

        var landingWindow: UIWindow? { window }
        func holdForLanding() { holds += 1 }
        func releaseLanding(on spring: ChatSpring) -> UIView? { card }
        func finishLanding(fade: TimeInterval, receiptFade: TimeInterval, completion: (@MainActor @Sendable () -> Void)?) {
            reveals.append(completion ?? {})
        }
        func cancelLandingHold() { cancels += 1 }
    }

    @MainActor private final class Counter { var settled = 0 }

    private func makeSlot(withCard: Bool) throws -> FakeSlot {
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = UIViewController()
        window.makeKeyAndVisible()
        let slot = FakeSlot()
        slot.window = window
        if withCard {
            let card = UIView(frame: CGRect(x: 60, y: 300, width: 280, height: 160))
            window.addSubview(card)
            slot.card = card
        }
        return slot
    }

    private func land(_ flight: TicketFlight, reduceMotion: Bool) async {
        await flight.land(
            ticket: ticket,
            as: ticket,
            from: CGRect(x: 32, y: 520, width: 338, height: 196),
            fill: .white,
            reduceMotion: reduceMotion,
            lift: {},
            exit: { try? await Task.sleep(for: .milliseconds(20)) },
            dismiss: {}
        )
    }

    private func drain() async {
        for _ in 0..<20 { await Task.yield() }
    }

    @Test("normal motion: settled waits for the reveal to finish, then runs once")
    func normalMotionWaitsForReveal() async throws {
        let slot = try makeSlot(withCard: true)
        let flight = TicketFlight()
        flight.slot = slot
        let counter = Counter()
        flight.arm { counter.settled += 1 }

        await land(flight, reduceMotion: false)
        await drain()

        #expect(slot.reveals.count == 1)
        #expect(counter.settled == 0, "settled ran before the row finished showing")
        slot.reveals[0]()
        slot.reveals[0]()
        #expect(counter.settled == 1)
        withExtendedLifetime(slot) {}
    }

    @Test("Reduce Motion: settled waits for the row's fade to finish, then runs once")
    func reducedMotionWaitsForReveal() async throws {
        let slot = try makeSlot(withCard: true)
        let flight = TicketFlight()
        flight.slot = slot
        let counter = Counter()
        flight.arm { counter.settled += 1 }

        await land(flight, reduceMotion: true)
        await drain()

        #expect(slot.reveals.count == 1)
        #expect(counter.settled == 0, "settled ran before the row finished showing")
        slot.reveals[0]()
        #expect(counter.settled == 1)
        withExtendedLifetime(slot) {}
    }

    @Test("a flight released while its reveal fades still settles when the fade ends")
    func settlesAfterTheFlightIsReleased() async throws {
        let slot = try makeSlot(withCard: true)
        var flight: TicketFlight? = TicketFlight()
        flight?.slot = slot
        let counter = Counter()
        flight?.arm { counter.settled += 1 }
        await land(try #require(flight), reduceMotion: true)
        await drain()
        #expect(slot.reveals.count == 1)

        // The screen that owned the flight goes away mid-fade.
        flight = nil
        slot.reveals[0]()

        #expect(counter.settled == 1, "a released flight dropped its settle, leaving the ask held")
        withExtendedLifetime(slot) {}
    }

    @Test("arming again while the last reveal fades neither ends it early nor lets it settle the new arming")
    func overlappingEpisodesStaySeparate() async throws {
        let slot = try makeSlot(withCard: true)
        let flight = TicketFlight()
        flight.slot = slot
        let first = Counter(), second = Counter()
        flight.arm { first.settled += 1 }
        await land(flight, reduceMotion: true)
        await drain()

        #expect(flight.arm { second.settled += 1 })
        #expect(first.settled == 0, "arming ended the earlier landing before its row finished showing")

        slot.reveals[0]()
        #expect(first.settled == 1)
        #expect(second.settled == 0, "the earlier reveal settled the new arming")

        flight.disarm()
        #expect(second.settled == 1)
        withExtendedLifetime(slot) {}
    }

    @Test("arming is refused while a landing is under way, so the caller does not wait for a settle that never comes")
    func armRefusedDuringFlight() async throws {
        let slot = try makeSlot(withCard: true)
        let flight = TicketFlight()
        flight.slot = slot
        let counter = Counter()
        #expect(flight.arm { counter.settled += 1 })

        let landing = Task { await land(flight, reduceMotion: true) }
        await Task.yield()
        let late = Counter()
        #expect(!flight.arm { late.settled += 1 })

        await landing.value
        await drain()
        slot.reveals[0]()
        #expect(counter.settled == 1)
        #expect(late.settled == 0)
        withExtendedLifetime(slot) {}
    }

    @Test("a late disarm during the reveal does not end it early")
    func disarmDuringRevealWaits() async throws {
        let slot = try makeSlot(withCard: true)
        let flight = TicketFlight()
        flight.slot = slot
        let counter = Counter()
        flight.arm { counter.settled += 1 }
        await land(flight, reduceMotion: true)

        flight.disarm()
        #expect(counter.settled == 0)

        slot.reveals[0]()
        #expect(counter.settled == 1)
        withExtendedLifetime(slot) {}
    }

    @Test("a landing with no row to fly to ends the arming once the landing returns", arguments: [false, true])
    func noCardEndsOnReturn(reduceMotion: Bool) async throws {
        let slot = try makeSlot(withCard: false)
        let flight = TicketFlight()
        flight.slot = slot
        let counter = Counter()
        flight.arm { counter.settled += 1 }

        await land(flight, reduceMotion: reduceMotion)

        #expect(slot.reveals.isEmpty)
        #expect(counter.settled == 1)
        withExtendedLifetime(slot) {}
    }

    @Test("a landing with no transcript ends the arming once the landing returns")
    func noSlotEndsOnReturn() async {
        let flight = TicketFlight()
        let counter = Counter()
        flight.arm { counter.settled += 1 }

        await land(flight, reduceMotion: false)

        #expect(counter.settled == 1)
    }

    @Test("disarm without a landing ends the arming once, and a second disarm is a no-op")
    func disarmEnds() throws {
        let slot = try makeSlot(withCard: true)
        let flight = TicketFlight()
        flight.slot = slot
        let counter = Counter()
        flight.arm { counter.settled += 1 }
        #expect(counter.settled == 0)

        flight.disarm()
        flight.disarm()

        #expect(counter.settled == 1)
        #expect(slot.cancels == 2)
    }

    @Test("arming again after an unresolved arming ends the first one, not the second")
    func rearmEndsPrevious() throws {
        let slot = try makeSlot(withCard: true)
        let flight = TicketFlight()
        flight.slot = slot
        let first = Counter(), second = Counter()
        flight.arm { first.settled += 1 }

        flight.arm { second.settled += 1 }

        #expect(first.settled == 1)
        #expect(second.settled == 0)
        flight.disarm()
        #expect(second.settled == 1)
    }

    @Test("a landing that was never armed runs nothing")
    func unarmedLandingIsQuiet() async throws {
        let slot = try makeSlot(withCard: true)
        let flight = TicketFlight()
        flight.slot = slot

        await land(flight, reduceMotion: true)

        #expect(slot.reveals.count == 1)
        slot.reveals[0]()
    }

    // MARK: Real transcript

    private let above: [ChatItem] = (0..<30).map { i in
        .message(ChatMessage(id: "msg-\(i)", text: "message \(i)", sender: i.isMultiple(of: 2) ? .me : .other))
    }

    private var request: ChatItem {
        .message(ChatMessage(
            id: "request",
            content: .paymentRequest(ChatPaymentRequestContent(requestID: Data([1]), card: nil, placeholderTitle: "Motion check")),
            sender: .me,
            receipt: nil,
            reservesReceipt: true
        ))
    }

    @Test("a real transcript reports the landing settled only after its fades, in both motions", arguments: [false, true])
    func realTranscriptSettlesAfterFades(reduceMotion: Bool) async throws {
        let controller = ChatViewController(rowHeights: ChatRowHeightCache(capacity: 200))
        let scene = try #require(UIApplication.shared.connectedScenes.compactMap { $0 as? UIWindowScene }.first)
        let window = UIWindow(windowScene: scene)
        window.frame = CGRect(x: 0, y: 0, width: 402, height: 874)
        window.rootViewController = controller
        window.makeKeyAndVisible()
        controller.update(items: above)
        for _ in 0..<20 {
            controller.view.layoutIfNeeded()
            try? await Task.sleep(for: .milliseconds(16))
        }

        let flight = TicketFlight()
        flight.slot = controller
        let events = EventLog()
        flight.arm { events.append("settled") }
        controller.update(items: above + [request])

        await land(flight, reduceMotion: reduceMotion)
        events.append("landed")
        try await waitUntil { events.entries.contains("settled") }

        #expect(events.entries == ["landed", "settled"])
        withExtendedLifetime(window) {}
    }

    @MainActor private final class EventLog {
        var entries: [String] = []
        func append(_ entry: String) { entries.append(entry) }
    }
}
