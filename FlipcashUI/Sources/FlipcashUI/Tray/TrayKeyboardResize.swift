//
//  TrayKeyboardResize.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI

/// How a tray's sheet follows a card whose steps bring a keyboard up and take it away.
///
/// The sheet is the card's height plus what the keyboard covers, so its bottom edge stays on the
/// screen's and the card runs on under the keyboard. A step change and its keyboard are announced
/// apart, in either order, and a sheet that moved on the first would head for a height it never
/// rests at: What's It For? without its keyboard, or Amount above one. So the sheet holds until it
/// has both, then makes one move.
nonisolated struct TrayKeyboardResize: Equatable, Sendable {

    enum Step: Equatable, Sendable {
        /// Stay at this height, and report ``holdExpired()`` if nothing else arrives in this long.
        case hold(TimeInterval)
        /// Move to a height along a spring.
        case follow(to: CGFloat, spring: ChatSpring)
        /// Take a height inside the keyboard's own animation.
        case ride(to: CGFloat)
    }

    /// How long a step that brings a keyboard waits for the keyboard's announcement. A hardware
    /// keyboard never sends one, and the sheet then takes the card's height this much late.
    static let keyboardWait: TimeInterval = 0.4

    /// How long a keyboard that changed waits for the step change behind it.
    static let cardWait: TimeInterval = 0.1

    /// The least height the sheet keeps above the keyboard while it stays put. A shorter one takes
    /// the floating sheet into its compact style, which drops its bottom safe area and moves the
    /// card's top edge by that much in one frame.
    static let shortestHeldCard: CGFloat = 176

    private(set) var card: CGFloat
    private(set) var expectsKeyboard: Bool
    /// How much of the window the keyboard covers.
    private(set) var overlap: CGFloat

    /// The step's keyboard change has arrived and its height has not.
    private var awaitsCard = false
    /// The keyboard is not as the step expects, and the wait for it ran out.
    private var acceptsKeyboard = false
    /// The step dropped its keyboard and the keyboard is still up. The sheet can't rest on either:
    /// the card's height puts it under the keyboard, and the card's height above the keyboard is
    /// further from where it ends than where it is now.
    private var keyboardOutstays = false
    /// The spring for the next move: the keyboard's after it changed over a duration.
    private var spring = TrayMotion.resize

    init(card: CGFloat, expectsKeyboard: Bool, overlap: CGFloat = 0) {
        self.card = card
        self.expectsKeyboard = expectsKeyboard
        self.overlap = overlap
    }

    /// The height the sheet rests at.
    var target: CGFloat { card + overlap }

    private var keyboardIsUp: Bool { overlap > 0 }

    /// The card is `card` tall and its step does or doesn't bring a keyboard.
    mutating func cardChanged(to card: CGFloat, expectsKeyboard: Bool) -> Step? {
        let flipped = expectsKeyboard != self.expectsKeyboard
        let moved = card != self.card
        guard flipped || moved else { return nil }
        if flipped {
            acceptsKeyboard = false
            awaitsCard = !moved
            keyboardOutstays = !expectsKeyboard && keyboardIsUp
        } else {
            awaitsCard = false
        }
        self.card = card
        self.expectsKeyboard = expectsKeyboard
        return settle()
    }

    /// The keyboard announced that it will cover `overlap` of the window, over `duration`, while
    /// the sheet is `shown` tall.
    mutating func keyboardChanged(overlap: CGFloat, duration: TimeInterval, shown: CGFloat) -> Step? {
        guard overlap != self.overlap else { return nil }
        self.overlap = overlap
        acceptsKeyboard = false
        if !keyboardIsUp { keyboardOutstays = false }
        guard shown - overlap >= Self.shortestHeldCard else {
            awaitsCard = false
            spring = TrayMotion.resize
            return .ride(to: target)
        }
        spring = duration > 0 ? TrayMotion.keyboard(duration: duration) : TrayMotion.resize
        // The step that changed the keyboard hasn't said so yet.
        guard expectsKeyboard == keyboardIsUp else { return .hold(Self.cardWait) }
        return settle()
    }

    /// The wait a hold asked for ran out. Nothing moves while a keyboard outstays its step: the
    /// sheet goes once the keyboard says it is leaving.
    mutating func holdExpired() -> Step? {
        guard !keyboardOutstays else { return nil }
        awaitsCard = false
        acceptsKeyboard = expectsKeyboard != keyboardIsUp
        return settle()
    }

    private mutating func settle() -> Step {
        if expectsKeyboard != keyboardIsUp, !acceptsKeyboard {
            return .hold(Self.keyboardWait)
        }
        if awaitsCard {
            return .hold(Self.cardWait)
        }
        defer { spring = TrayMotion.resize }
        return .follow(to: target, spring: spring)
    }
}
