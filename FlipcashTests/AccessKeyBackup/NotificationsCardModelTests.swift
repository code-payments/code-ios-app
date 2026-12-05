//
//  NotificationsCardModelTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
@testable import Flipcash

/// Spec B4 as the card's model stores and re-evaluates it.
@Suite("Notifications card model")
@MainActor
struct NotificationsCardModelTests {

    private final class Clock {
        var now = Date(timeIntervalSince1970: 1_800_000_000)
    }

    private let defaults: UserDefaults
    private let clock = Clock()

    init() {
        let suite = "NotificationsCardModelTests.\(UUID().uuidString)"
        defaults = UserDefaults(suiteName: suite)!
        defaults.removePersistentDomain(forName: suite)
    }

    private func makeModel() -> NotificationsCardModel {
        NotificationsCardModel(defaults: defaults, now: { [clock] in clock.now })
    }

    @Test("B4 row 22: a denial just observed shows no card")
    func row22() {
        let model = makeModel()
        model.observe(.denied)
        clock.now += NotificationsCardCadence.standard.afterDenial - 1
        model.refresh()
        #expect(!model.isVisible(status: .denied, allowsPushAsk: true, cadence: .standard))
    }

    @Test("B4 row 23: the card shows once the denial wait passes, after a re-evaluation")
    func row23() {
        let model = makeModel()
        model.observe(.denied)
        clock.now += NotificationsCardCadence.standard.afterDenial
        #expect(!model.isVisible(status: .denied, allowsPushAsk: true, cadence: .standard))

        model.refresh()
        #expect(model.isVisible(status: .denied, allowsPushAsk: true, cadence: .standard))
    }

    @Test("B4 row 24: X hides the card until the dismissal wait passes")
    func row24() {
        let model = makeModel()
        model.observe(.denied)
        clock.now += NotificationsCardCadence.standard.afterDenial
        model.refresh()

        model.dismiss()
        #expect(!model.isVisible(status: .denied, allowsPushAsk: true, cadence: .standard))
        #expect(model.dueDate(cadence: .standard) == clock.now + NotificationsCardCadence.standard.afterDismissal)

        clock.now += NotificationsCardCadence.standard.afterDismissal
        model.refresh()
        #expect(model.isVisible(status: .denied, allowsPushAsk: true, cadence: .standard))
    }

    @Test("B4 row 25: the card hides once notifications are on")
    func row25() {
        let model = makeModel()
        model.observe(.denied)
        clock.now += NotificationsCardCadence.standard.afterDenial
        model.observe(.authorized)
        #expect(!model.isVisible(status: .authorized, allowsPushAsk: true, cadence: .standard))
    }

    @Test("B4 row 27: the debug cadence shows after 3 minutes and returns 7 minutes after X")
    func row27() {
        let model = makeModel()
        model.observe(.denied)
        clock.now += 3 * 60
        model.refresh()
        #expect(model.isVisible(status: .denied, allowsPushAsk: true, cadence: .debug))

        model.dismiss()
        clock.now += 7 * 60 - 1
        model.refresh()
        #expect(!model.isVisible(status: .denied, allowsPushAsk: true, cadence: .debug))

        clock.now += 1
        model.refresh()
        #expect(model.isVisible(status: .denied, allowsPushAsk: true, cadence: .debug))
    }

    @Test("B4 row 28: the card waits while push asks are held")
    func row28() {
        let model = makeModel()
        model.observe(.denied)
        clock.now += NotificationsCardCadence.standard.afterDenial
        model.refresh()
        #expect(!model.isVisible(status: .denied, allowsPushAsk: false, cadence: .standard))
    }

    @Test("B4: the denial and dismissal dates persist per install")
    func persists() {
        let first = makeModel()
        first.observe(.denied)
        let deniedAt = clock.now
        clock.now += 60
        first.dismiss()

        let relaunched = makeModel()
        #expect(relaunched.deniedAt == deniedAt)
        #expect(relaunched.dismissedAt == clock.now)
    }

    @Test("B4: a later denial keeps the first observed date")
    func keepsFirstDenial() {
        let model = makeModel()
        model.observe(.denied)
        let first = clock.now
        clock.now += 60
        model.observe(.authorized)
        model.observe(.denied)
        #expect(model.deniedAt == first)
    }
}
