//
//  RowPressHighlightTests.swift
//  FlipcashTests
//

import SwiftUI
import Testing
import UIKit
@testable import FlipcashUI

@MainActor
@Suite("Row press highlight")
struct RowPressHighlightTests {

    @Test("A row outside a highlighted row keeps the plain button")
    func environment_default_noPressHandler() {
        #expect(EnvironmentValues().rowPressHandler == nil)
    }

    @Test("Pressing a row draws the fill, and lifting the finger without a tap clears it")
    func showsFill_pressed() {
        #expect(RowPressHighlight.showsFill(isPressed: true, isOpening: false, isEnabled: true))
        #expect(!RowPressHighlight.showsFill(isPressed: false, isOpening: false, isEnabled: true))
    }

    @Test("A row opening its chat keeps the fill after the finger lifts")
    func showsFill_opening() {
        #expect(RowPressHighlight.showsFill(isPressed: false, isOpening: true, isEnabled: true))
    }

    @Test("Select mode never draws the press fill")
    func showsFill_selecting() {
        #expect(!RowPressHighlight.showsFill(isPressed: true, isOpening: false, isEnabled: false))
        #expect(!RowPressHighlight.showsFill(isPressed: false, isOpening: true, isEnabled: false))
    }

    @Test("Only a scroll, a swipe, or a context-menu hold ends the press before the finger lifts")
    func touchDown_preventedOnlyByPanAndLongPress() {
        let recognizer = RowTouchDownRecognizer { _ in }

        #expect(recognizer.canBePrevented(by: UIPanGestureRecognizer()))
        #expect(recognizer.canBePrevented(by: UILongPressGestureRecognizer()))
        #expect(!recognizer.canBePrevented(by: UITapGestureRecognizer()))
        #expect(!recognizer.canPrevent(UIPanGestureRecognizer()))
    }

    @Test("The touch-down recognizer never takes touches from the row or the list")
    func touchDown_passesTouchesThrough() {
        let recognizer = RowTouchDownRecognizer { _ in }

        #expect(!recognizer.cancelsTouchesInView)
        #expect(!recognizer.delaysTouchesBegan)
        #expect(!recognizer.delaysTouchesEnded)
    }

    @Test("Tapping a row keeps its fill on while the chat opens")
    func handler_setsOpening() {
        let press = RowPress(clock: GateClock())
        let handler = RowPressHandler(press: press, isEnabled: true)
        defer { press.clear() }

        handler()

        #expect(press.isOpening)
    }

    @Test("The fill comes on at once and fades out when it lets go")
    func fillAnimation_instantInEaseOut() {
        #expect(RowPressHighlight.fillAnimation(showsFill: true, fades: true) == nil)
        #expect(
            RowPressHighlight.fillAnimation(showsFill: false, fades: true)
                == .easeOut(duration: RowPressHighlight.fadeOut / .seconds(1))
        )
        #expect(RowPressHighlight.fadeOut > .zero)
    }

    @Test("A cleared row drops its fill at once instead of fading")
    func fillAnimation_clearCuts() {
        #expect(RowPressHighlight.fillAnimation(showsFill: false, fades: false) == nil)
    }

    @Test("The hold and fade durations add up to less than a push")
    func holdAndFade_fitPush() {
        // A push from the chat list covers the row in about 250ms on the simulator. The hold counts
        // from the tap, but the push's own work holds the main thread, so the fade's first frame can
        // still land later than these durations add up to.
        #expect(RowPress.openingHold + RowPressHighlight.fadeOut <= .milliseconds(250))
    }

    @Test("A clear stops the next release fading, and the next touch or tap fades again")
    func press_fadesAfterClearOnlyOnceTouchedAgain() {
        let press = RowPress(clock: GateClock())
        defer { press.clear() }
        #expect(press.fades)

        press.clear()
        #expect(!press.fades)

        press.isPressed = true
        #expect(press.fades)

        press.clear()
        press.open()
        #expect(press.fades)
    }

    @Test("An open that ends on its timer fades out")
    func open_expiryFades() async {
        let clock = GateClock()
        let press = RowPress(clock: clock)

        press.open()
        clock.releaseNext()
        await press.openingExpiry?.value

        #expect(!press.isOpening)
        #expect(press.fades)
    }

    @Test("Leaving the row clears both the press and the open")
    func press_clear() {
        let press = RowPress(clock: GateClock())
        press.isPressed = true
        press.open()

        press.clear()

        #expect(!press.isPressed)
        #expect(!press.isOpening)
    }

    @Test("The open ends on its own when the row never reports leaving or coming back")
    func open_expiresWithoutLifecycle() async {
        let clock = GateClock()
        let press = RowPress(clock: clock)

        press.open()
        #expect(press.isOpening)
        clock.releaseNext()
        await press.openingExpiry?.value

        #expect(!press.isOpening)
    }

    @Test("Tapping again restarts the hold, and the first tap's expiry can't end it")
    func open_retapKeepsNewHold() async {
        let clock = GateClock()
        let press = RowPress(clock: clock)

        press.open()
        let first = press.openingExpiry
        press.open()
        let second = press.openingExpiry
        await first?.value

        #expect(press.isOpening)

        clock.releaseNext()
        await second?.value

        #expect(!press.isOpening)
    }

    @Test("A tap after a clear keeps its hold when the cleared tap's expiry comes due")
    func open_afterClearKeepsNewHold() async {
        let clock = GateClock()
        let press = RowPress(clock: clock)

        press.open()
        let cleared = press.openingExpiry
        press.clear()
        press.open()
        let current = press.openingExpiry
        await cleared?.value

        #expect(press.isOpening)

        clock.releaseNext()
        await current?.value

        #expect(!press.isOpening)
    }

    @Test("A hold whose timer starts late, behind the push's work, still ends a hold after the tap")
    func open_lateStartEndsOnTapDeadline() async {
        let clock = DeadlineClock()
        let tap = clock.now
        let press = RowPress(clock: clock)

        press.open()
        // The push holds the main thread past the whole hold before the hold's task first runs.
        clock.advance(by: .milliseconds(200))
        await press.openingExpiry?.value

        #expect(clock.deadlines == [tap.advanced(by: RowPress.openingHold)])
        #expect(!press.isOpening)
    }

    @Test("Resetting the recognizer releases the press")
    func touchDown_resetReleases() {
        var presses: [Bool] = []
        let recognizer = RowTouchDownRecognizer { presses.append($0) }

        recognizer.reset()

        #expect(presses == [false])
    }

    @Test("Lifting the finger releases the press without waiting for the recognizer to reset")
    func touchDown_endedReleases() {
        var presses: [Bool] = []
        let recognizer = RowTouchDownRecognizer { presses.append($0) }

        recognizer.touchesEnded([], with: UIEvent())

        #expect(presses == [false])
    }

    @Test("A cancelled touch releases the press without waiting for the recognizer to reset")
    func touchDown_cancelledReleases() {
        var presses: [Bool] = []
        let recognizer = RowTouchDownRecognizer { presses.append($0) }

        recognizer.touchesCancelled([], with: UIEvent())

        #expect(presses == [false])
    }

    @Test("A disabled row never draws the press fill, pressed or opening")
    func showsFill_disabled() {
        #expect(!RowPressHighlight.showsFill(isPressed: true, isOpening: false, isEnabled: false))
        #expect(!RowPressHighlight.showsFill(isPressed: false, isOpening: true, isEnabled: false))
        #expect(!RowPressHighlight.showsFill(isPressed: true, isOpening: true, isEnabled: false))
    }

    @Test("Only a whole-row highlight watches the row's touches; a manual one leaves it to its source")
    func installsRowRecognizer_onlyForRowSource() {
        #expect(RowPressHighlight.installsRowRecognizer(.row))
        #expect(!RowPressHighlight.installsRowRecognizer(.manual))
    }

    @Test("Tapping a disabled row starts its hold but draws no fill")
    func handler_disabledShowsNoFill() {
        let press = RowPress(clock: GateClock())
        let handler = RowPressHandler(press: press, isEnabled: false)
        defer { press.clear() }

        handler()

        #expect(press.isOpening)
        #expect(!RowPressHighlight.showsFill(
            isPressed: press.isPressed,
            isOpening: press.isOpening,
            isEnabled: handler.isEnabled
        ))
    }

    @Test("Clearing an opening row cuts its fill instead of fading it")
    func press_clearWhileOpeningCuts() {
        let press = RowPress(clock: GateClock())
        press.open()
        #expect(press.fades)

        press.clear()

        #expect(!press.isOpening)
        #expect(!press.fades)
        #expect(RowPressHighlight.fillAnimation(showsFill: false, fades: press.fades) == nil)
    }
}

/// A clock whose time moves only when the test advances it. A sleep records the deadline it was
/// asked for and returns at once.
private final class DeadlineClock: Clock, @unchecked Sendable {

    typealias Instant = ContinuousClock.Instant

    private let lock = NSLock()
    private var current = ContinuousClock.now
    private var requested: [Instant] = []

    var now: Instant { lock.withLock { current } }

    var minimumResolution: Duration { .zero }

    /// The deadlines sleeps asked for, oldest first.
    var deadlines: [Instant] { lock.withLock { requested } }

    func advance(by duration: Duration) {
        lock.withLock { current = current.advanced(by: duration) }
    }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        lock.withLock { requested.append(deadline) }
    }
}

/// A clock whose sleeps return only when the test releases them, oldest first, or when their task
/// is cancelled. Either way a sleep returns normally rather than throwing, as a sleep that ended
/// just before its task was cancelled would, so the code after it must check for itself.
private final class GateClock: Clock, @unchecked Sendable {

    typealias Instant = ContinuousClock.Instant

    private let lock = NSLock()
    private var waiting: [(id: UUID, continuation: CheckedContinuation<Void, Never>)] = []
    private var cancelled: Set<UUID> = []
    private var permits = 0

    var now: Instant { .now }

    var minimumResolution: Duration { .zero }

    func sleep(until deadline: Instant, tolerance: Duration?) async throws {
        let id = UUID()
        await withTaskCancellationHandler {
            await withCheckedContinuation { continuation in
                let returnsNow = lock.withLock {
                    if cancelled.contains(id) { return true }
                    if permits > 0 {
                        permits -= 1
                        return true
                    }
                    waiting.append((id, continuation))
                    return false
                }
                if returnsNow { continuation.resume() }
            }
        } onCancel: {
            let continuation = lock.withLock {
                cancelled.insert(id)
                return waiting.firstIndex { $0.id == id }.map { waiting.remove(at: $0).continuation }
            }
            continuation?.resume()
        }
    }

    /// Lets the oldest waiting sleep return, or the next one to start if none is waiting.
    func releaseNext() {
        let continuation = lock.withLock {
            if waiting.isEmpty {
                permits += 1
                return nil as CheckedContinuation<Void, Never>?
            }
            return waiting.removeFirst().continuation
        }
        continuation?.resume()
    }
}
