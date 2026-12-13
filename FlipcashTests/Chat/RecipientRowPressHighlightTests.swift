//
//  RecipientRowPressHighlightTests.swift
//  FlipcashTests
//

import SwiftUI
import Testing
import UIKit
@testable import Flipcash

@MainActor
@Suite("Recipient row press highlight")
struct RecipientRowPressHighlightTests {

    @Test("A recipient row outside a highlighting list row keeps the plain button")
    func environment_default_noPressHandler() {
        #expect(EnvironmentValues().recipientRowPressHandler == nil)
    }

    @Test("Pressing a row draws the fill, and lifting the finger without a tap clears it")
    func showsFill_pressed() {
        #expect(RecipientRowPressHighlight.showsFill(isPressed: true, isOpening: false, isEnabled: true))
        #expect(!RecipientRowPressHighlight.showsFill(isPressed: false, isOpening: false, isEnabled: true))
    }

    @Test("A row opening its chat keeps the fill after the finger lifts")
    func showsFill_opening() {
        #expect(RecipientRowPressHighlight.showsFill(isPressed: false, isOpening: true, isEnabled: true))
    }

    @Test("Select mode never draws the press fill")
    func showsFill_selecting() {
        #expect(!RecipientRowPressHighlight.showsFill(isPressed: true, isOpening: false, isEnabled: false))
        #expect(!RecipientRowPressHighlight.showsFill(isPressed: false, isOpening: true, isEnabled: false))
    }

    @Test("Only a scroll, a swipe, or a context-menu hold ends the press before the finger lifts")
    func touchDown_preventedOnlyByPanAndLongPress() {
        let recognizer = RecipientRowTouchDownRecognizer { _ in }

        #expect(recognizer.canBePrevented(by: UIPanGestureRecognizer()))
        #expect(recognizer.canBePrevented(by: UILongPressGestureRecognizer()))
        #expect(!recognizer.canBePrevented(by: UITapGestureRecognizer()))
        #expect(!recognizer.canPrevent(UIPanGestureRecognizer()))
    }

    @Test("The touch-down recognizer never takes touches from the row or the list")
    func touchDown_passesTouchesThrough() {
        let recognizer = RecipientRowTouchDownRecognizer { _ in }

        #expect(!recognizer.cancelsTouchesInView)
        #expect(!recognizer.delaysTouchesBegan)
        #expect(!recognizer.delaysTouchesEnded)
    }

    @Test("Tapping a row keeps its fill on while the chat opens")
    func handler_setsOpening() {
        let press = RecipientRowPress(clock: GateClock())
        let handler = RecipientRowPressHandler(press: press, isEnabled: true)

        handler()

        #expect(press.isOpening)
    }

    @Test("Leaving the row clears both the press and the open")
    func press_clear() {
        let press = RecipientRowPress(clock: GateClock())
        press.isPressed = true
        press.open()

        press.clear()

        #expect(!press.isPressed)
        #expect(!press.isOpening)
    }

    @Test("The open ends on its own when the row never reports leaving or coming back")
    func open_expiresWithoutLifecycle() async {
        let clock = GateClock()
        let press = RecipientRowPress(clock: clock)

        press.open()
        #expect(press.isOpening)
        clock.releaseNext()
        await press.openingExpiry?.value

        #expect(!press.isOpening)
    }

    @Test("Tapping again restarts the hold, and the first tap's expiry can't end it")
    func open_retapKeepsNewHold() async {
        let clock = GateClock()
        let press = RecipientRowPress(clock: clock)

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
        let press = RecipientRowPress(clock: clock)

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

    @Test("Resetting the recognizer releases the press")
    func touchDown_resetReleases() {
        var presses: [Bool] = []
        let recognizer = RecipientRowTouchDownRecognizer { presses.append($0) }

        recognizer.reset()

        #expect(presses == [false])
    }

    @Test("Lifting the finger releases the press without waiting for the recognizer to reset")
    func touchDown_endedReleases() {
        var presses: [Bool] = []
        let recognizer = RecipientRowTouchDownRecognizer { presses.append($0) }

        recognizer.touchesEnded([], with: UIEvent())

        #expect(presses == [false])
    }

    @Test("A cancelled touch releases the press without waiting for the recognizer to reset")
    func touchDown_cancelledReleases() {
        var presses: [Bool] = []
        let recognizer = RecipientRowTouchDownRecognizer { presses.append($0) }

        recognizer.touchesCancelled([], with: UIEvent())

        #expect(presses == [false])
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
