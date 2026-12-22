//
//  TrayKeyboardResizeTests.swift
//  FlipcashTests
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import Foundation
import Testing
@testable import FlipcashUI

/// The request tray on an iPhone 17 Pro: Amount is 621.45 pt, What's It For? 259.33 pt above a
/// 335 pt keyboard (594.33 pt in all), New Request 350.33 pt.
@Suite("Tray keyboard resize")
struct TrayKeyboardResizeTests {

    private typealias Step = TrayKeyboardResize.Step

    private static let frame: TimeInterval = 1.0 / 60
    private static let amount: CGFloat = 621.45
    private static let title: CGFloat = 259.33
    private static let review: CGFloat = 350.33
    private static let keyboard: CGFloat = 335
    private static let titleOnKeyboard = title + keyboard
    private static let show: TimeInterval = 0.3833

    /// A sheet driven the way the driver drives it: the plan's steps go to the follower, a hold
    /// that runs out is reported back, and each frame's height is kept.
    private struct Sheet {
        var plan: TrayKeyboardResize
        var follower: TrayResizeFollower
        var now: TimeInterval = 0
        var holdEnds: TimeInterval?
        var steps: [Step] = []
        var heights: [CGFloat] = []

        init(card: CGFloat, keyboard overlap: CGFloat = 0) {
            plan = TrayKeyboardResize(card: card, expectsKeyboard: overlap > 0, overlap: overlap)
            follower = TrayResizeFollower(height: card + overlap)
        }

        mutating func card(_ height: CGFloat, keyboard: Bool) {
            apply(plan.cardChanged(to: height, expectsKeyboard: keyboard))
        }

        mutating func keyboard(_ overlap: CGFloat, duration: TimeInterval) {
            apply(plan.keyboardChanged(overlap: overlap, duration: duration, shown: follower.height))
        }

        mutating func run(frames: Int) {
            for _ in 0..<frames {
                if let holdEnds, now >= holdEnds {
                    self.holdEnds = nil
                    apply(plan.holdExpired())
                }
                heights.append(follower.tick(at: now, presenting: now + TrayKeyboardResizeTests.frame))
                now += TrayKeyboardResizeTests.frame
            }
        }

        private mutating func apply(_ step: Step?) {
            guard let step else { return }
            steps.append(step)
            switch step {
            case .hold(let wait):
                follower.hold()
                holdEnds = now + wait
            case .follow(let target, let spring):
                holdEnds = nil
                follower.retarget(to: target, spring: spring)
            case .ride(let target):
                holdEnds = nil
                follower.snap(to: target)
            }
        }
    }

    /// The furthest a critically damped spring moves in one frame of a move `distance` long.
    private static func fastestFrame(_ distance: CGFloat, on spring: ChatSpring) -> CGFloat {
        let omega = 2 * Double.pi / spring.duration
        return abs(distance) * CGFloat(omega / M_E * frame) + 0.01
    }

    private static func expectFalling(_ heights: [CGFloat], from start: CGFloat, to end: CGFloat, on spring: ChatSpring) {
        var previous = start
        for height in heights {
            #expect(height <= previous)
            #expect(previous - height <= fastestFrame(start - end, on: spring))
            previous = height
        }
        #expect(heights.last == end)
    }

    private static func expectRising(_ heights: [CGFloat], from start: CGFloat, to end: CGFloat, on spring: ChatSpring) {
        var previous = start
        for height in heights {
            #expect(height >= previous)
            #expect(height - previous <= fastestFrame(end - start, on: spring))
            previous = height
        }
        #expect(heights.last == end)
    }

    // MARK: - Amount to What's It For?

    @Test("A step that brings a keyboard holds the sheet until the keyboard is announced, then follows on the keyboard's spring")
    func keyboardStepWaitsThenFollowsOnKeyboardSpring() {
        var sheet = Sheet(card: Self.amount)

        sheet.card(Self.title, keyboard: true)
        sheet.run(frames: 6)
        #expect(sheet.steps == [.hold(TrayKeyboardResize.keyboardWait)])
        #expect(sheet.heights.allSatisfy { $0 == Self.amount })

        sheet.keyboard(Self.keyboard, duration: Self.show)
        let spring = TrayMotion.keyboard(duration: Self.show)
        #expect(sheet.steps.last == .follow(to: Self.titleOnKeyboard, spring: spring))

        sheet.heights = []
        sheet.run(frames: 90)
        Self.expectFalling(sheet.heights, from: Self.amount, to: Self.titleOnKeyboard, on: spring)
    }

    @Test("A keyboard announced again at the same frame changes nothing")
    func repeatedAnnounceIsIgnored() {
        var sheet = Sheet(card: Self.amount)
        sheet.card(Self.title, keyboard: true)
        sheet.keyboard(Self.keyboard, duration: Self.show)
        sheet.run(frames: 3)
        let steps = sheet.steps

        sheet.keyboard(Self.keyboard, duration: Self.show)
        sheet.keyboard(Self.keyboard, duration: Self.show)

        #expect(sheet.steps == steps)
    }

    // MARK: - What's It For? to New Request

    @Test("A step that drops the keyboard, resized before the keyboard hides, holds and then shrinks on the resize spring")
    func resizeBeforeHide() {
        var sheet = Sheet(card: Self.title, keyboard: Self.keyboard)

        sheet.card(Self.review, keyboard: false)
        sheet.run(frames: 2)
        #expect(sheet.steps == [.hold(TrayKeyboardResize.keyboardWait)])
        #expect(sheet.heights.allSatisfy { $0 == Self.titleOnKeyboard })

        sheet.keyboard(0, duration: 0)
        #expect(sheet.steps.last == .follow(to: Self.review, spring: TrayMotion.resize))

        sheet.heights = []
        sheet.run(frames: 120)
        Self.expectFalling(sheet.heights, from: Self.titleOnKeyboard, to: Self.review, on: TrayMotion.resize)
    }

    @Test("A keyboard that hides before the step's resize holds the sheet, which then shrinks without first moving the other way")
    func hideBeforeResize() {
        var sheet = Sheet(card: Self.title, keyboard: Self.keyboard)

        sheet.keyboard(0, duration: 0)
        sheet.run(frames: 1)
        #expect(sheet.steps == [.hold(TrayKeyboardResize.cardWait)])

        sheet.card(Self.review, keyboard: false)
        #expect(sheet.steps.last == .follow(to: Self.review, spring: TrayMotion.resize))

        sheet.run(frames: 120)
        Self.expectFalling(sheet.heights, from: Self.titleOnKeyboard, to: Self.review, on: TrayMotion.resize)
    }

    @Test("A keyboard that outstays a shrinking step's wait keeps the sheet where it is, and the sheet shrinks once it hides")
    func lateHideAfterShrink() {
        var sheet = Sheet(card: Self.title, keyboard: Self.keyboard)

        // Measured without a resign: the hide is announced 0.5 s after the step, past the wait.
        sheet.card(Self.review, keyboard: false)
        sheet.run(frames: 30)
        #expect(sheet.steps == [.hold(TrayKeyboardResize.keyboardWait)])
        // Not up to New Request above the keyboard, 685.33 pt, before coming down.
        #expect(sheet.heights.allSatisfy { $0 == Self.titleOnKeyboard })

        sheet.keyboard(0, duration: 0)
        #expect(sheet.steps.last == .follow(to: Self.review, spring: TrayMotion.resize))

        sheet.heights = []
        sheet.run(frames: 120)
        Self.expectFalling(sheet.heights, from: Self.titleOnKeyboard, to: Self.review, on: TrayMotion.resize)
    }

    @Test("A keyboard that outstays a growing step's wait keeps the sheet where it is, and the sheet grows once it hides")
    func lateHideAfterGrowth() {
        var sheet = Sheet(card: Self.title, keyboard: Self.keyboard)

        sheet.card(Self.amount, keyboard: false)
        sheet.run(frames: 30)
        // Not past Amount to Amount above the keyboard, 956.45 pt.
        #expect(sheet.heights.allSatisfy { $0 == Self.titleOnKeyboard })

        sheet.keyboard(0, duration: 0)
        sheet.heights = []
        sheet.run(frames: 120)
        Self.expectRising(sheet.heights, from: Self.titleOnKeyboard, to: Self.amount, on: TrayMotion.resize)
    }

    @Test("A card that changes height while the keyboard outstays its step stays where it is")
    func cardChangesWhileKeyboardOutstays() {
        var sheet = Sheet(card: Self.title, keyboard: Self.keyboard)
        sheet.card(Self.review, keyboard: false)
        sheet.run(frames: 30)

        sheet.card(Self.review + 20, keyboard: false)
        sheet.run(frames: 60)
        #expect(sheet.heights.allSatisfy { $0 == Self.titleOnKeyboard })

        sheet.keyboard(0, duration: 0)
        #expect(sheet.steps.last == .follow(to: Self.review + 20, spring: TrayMotion.resize))
    }

    @Test("A keyboard raised on a step that declares none is taken once the wait for a step runs out")
    func keyboardRaisedInPlace() {
        var sheet = Sheet(card: Self.amount)

        sheet.keyboard(Self.keyboard, duration: Self.show)
        sheet.run(frames: 120)

        let spring = TrayMotion.keyboard(duration: Self.show)
        #expect(sheet.steps == [
            .hold(TrayKeyboardResize.cardWait),
            .follow(to: Self.amount + Self.keyboard, spring: spring),
        ])
        Self.expectRising(sheet.heights, from: Self.amount, to: Self.amount + Self.keyboard, on: spring)
    }

    // MARK: - New Request to What's It For?

    @Test("A sheet too short to stay put above the arriving keyboard rides the keyboard to its new height")
    func shortSheetRidesTheKeyboard() {
        var sheet = Sheet(card: Self.review)

        sheet.card(Self.title, keyboard: true)
        sheet.run(frames: 5)
        #expect(sheet.steps == [.hold(TrayKeyboardResize.keyboardWait)])
        // The card got shorter, and the sheet did not follow it down before the keyboard.
        #expect(sheet.heights.allSatisfy { $0 == Self.review })

        sheet.keyboard(Self.keyboard, duration: Self.show)
        #expect(sheet.steps.last == .ride(to: Self.titleOnKeyboard))

        sheet.heights = []
        sheet.run(frames: 30)
        #expect(sheet.heights.allSatisfy { $0 == Self.titleOnKeyboard })
        #expect(sheet.steps.count == 2)
    }

    // MARK: - What's It For? to Amount

    @Test("A keyboard that hides before a growing step's resize holds the sheet, which then grows on the resize spring")
    func hideBeforeGrowth() {
        var sheet = Sheet(card: Self.title, keyboard: Self.keyboard)

        sheet.keyboard(0, duration: 0)
        sheet.run(frames: 1)
        sheet.card(Self.amount, keyboard: false)
        #expect(sheet.steps == [
            .hold(TrayKeyboardResize.cardWait),
            .follow(to: Self.amount, spring: TrayMotion.resize),
        ])

        sheet.run(frames: 120)
        Self.expectRising(sheet.heights, from: Self.titleOnKeyboard, to: Self.amount, on: TrayMotion.resize)
    }

    @Test("A growing step resized before the keyboard hides holds, then grows")
    func growthBeforeHide() {
        var sheet = Sheet(card: Self.title, keyboard: Self.keyboard)

        sheet.card(Self.amount, keyboard: false)
        sheet.run(frames: 1)
        sheet.keyboard(0, duration: 0)
        #expect(sheet.steps == [
            .hold(TrayKeyboardResize.keyboardWait),
            .follow(to: Self.amount, spring: TrayMotion.resize),
        ])

        sheet.run(frames: 120)
        Self.expectRising(sheet.heights, from: Self.titleOnKeyboard, to: Self.amount, on: TrayMotion.resize)
    }

    @Test("A keyboard that hides over a duration lends its spring to the resize that follows")
    func timedHideUsesKeyboardSpring() {
        var sheet = Sheet(card: Self.title, keyboard: Self.keyboard)

        sheet.keyboard(0, duration: 0.25)
        sheet.card(Self.amount, keyboard: false)

        #expect(sheet.steps.last == .follow(to: Self.amount, spring: TrayMotion.keyboard(duration: 0.25)))
    }

    // MARK: - Orders and waits

    @Test("A step's keyboard change that arrives before its height waits for the height")
    func expectationBeforeCard() {
        var sheet = Sheet(card: Self.title, keyboard: Self.keyboard)

        // The step changed, and the card still reads What's It For?'s height.
        sheet.card(Self.title, keyboard: false)
        sheet.keyboard(0, duration: 0)
        sheet.run(frames: 2)
        #expect(sheet.steps == [
            .hold(TrayKeyboardResize.keyboardWait),
            .hold(TrayKeyboardResize.cardWait),
        ])
        // Not on its way to What's It For? without its keyboard, 259.33 pt.
        #expect(sheet.heights.allSatisfy { $0 == Self.titleOnKeyboard })

        sheet.card(Self.review, keyboard: false)
        #expect(sheet.steps.last == .follow(to: Self.review, spring: TrayMotion.resize))

        sheet.heights = []
        sheet.run(frames: 120)
        Self.expectFalling(sheet.heights, from: Self.titleOnKeyboard, to: Self.review, on: TrayMotion.resize)
    }

    @Test("A step whose height never changes follows the keyboard once the wait for the height runs out")
    func cardNeverChanges() {
        var sheet = Sheet(card: Self.title, keyboard: Self.keyboard)

        sheet.card(Self.title, keyboard: false)
        sheet.keyboard(0, duration: 0)
        sheet.run(frames: 120)

        #expect(sheet.steps.last == .follow(to: Self.title, spring: TrayMotion.resize))
        #expect(sheet.heights.last == Self.title)
    }

    @Test("A keyboard that never arrives stops being waited for, and the sheet takes the card's height")
    func keyboardNeverArrives() {
        var sheet = Sheet(card: Self.amount)

        sheet.card(Self.title, keyboard: true)
        let held = Int((TrayKeyboardResize.keyboardWait / Self.frame).rounded(.down)) - 1
        sheet.run(frames: held)
        #expect(sheet.heights.allSatisfy { $0 == Self.amount })

        sheet.heights = []
        sheet.run(frames: 150)
        #expect(sheet.steps.last == .follow(to: Self.title, spring: TrayMotion.resize))
        Self.expectFalling(sheet.heights, from: Self.amount, to: Self.title, on: TrayMotion.resize)

        // It arrives after all: the sheet is now too short to stay put, so it rides.
        sheet.keyboard(Self.keyboard, duration: Self.show)
        #expect(sheet.steps.last == .ride(to: Self.titleOnKeyboard))
    }

    @Test("A keyboard dismissed with no step change is taken as it is once the wait for a step runs out")
    func keyboardDismissedInPlace() {
        var sheet = Sheet(card: Self.title, keyboard: Self.keyboard)

        sheet.keyboard(0, duration: 0.25)
        sheet.run(frames: 120)

        #expect(sheet.steps == [
            .hold(TrayKeyboardResize.cardWait),
            .follow(to: Self.title, spring: TrayMotion.keyboard(duration: 0.25)),
        ])
        Self.expectFalling(sheet.heights, from: Self.titleOnKeyboard, to: Self.title, on: TrayMotion.keyboard(duration: 0.25))
    }

    @Test("A card that changes height with the keyboard as its step expects follows at once on the resize spring")
    func plainResizeFollowsAtOnce() {
        var above = Sheet(card: Self.title, keyboard: Self.keyboard)
        above.card(283, keyboard: true)
        #expect(above.steps == [.follow(to: 283 + Self.keyboard, spring: TrayMotion.resize)])

        var plain = Sheet(card: Self.review)
        plain.card(420, keyboard: false)
        #expect(plain.steps == [.follow(to: 420, spring: TrayMotion.resize)])

        plain.run(frames: 120)
        Self.expectRising(plain.heights, from: Self.review, to: 420, on: TrayMotion.resize)
    }

    @Test("The same card and keyboard again change nothing")
    func unchangedCardIsIgnored() {
        var sheet = Sheet(card: Self.review)

        sheet.card(Self.review, keyboard: false)

        #expect(sheet.steps.isEmpty)
    }

    @Test("The keyboard's spring is spent on one resize")
    func keyboardSpringIsSpentOnce() {
        var sheet = Sheet(card: Self.amount)
        sheet.card(Self.title, keyboard: true)
        sheet.keyboard(Self.keyboard, duration: Self.show)

        sheet.card(283, keyboard: true)

        #expect(sheet.steps.last == .follow(to: 283 + Self.keyboard, spring: TrayMotion.resize))
    }
}
