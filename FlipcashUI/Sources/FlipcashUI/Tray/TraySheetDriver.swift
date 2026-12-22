//
//  TraySheetDriver.swift
//  FlipcashUI
//
//  Copyright © 2026 Code Inc. All rights reserved.
//

import SwiftUI
import UIKit

/// The UIKit seam that keeps a tray's sheet invisible and at least as tall as the tray's card.
///
/// The tray draws its own card in SwiftUI, so the card, its content and its actions resize on one
/// clock. The system sheet is only the invisible container that presents, drags and dims: the
/// driver reaches its `UISheetPresentationController`, gives it a custom detent that reads a
/// height the driver controls, and clears the detent's background effect so the system glass
/// never shows. The sheet grows at once when the card grows and shrinks once the card's resize has
/// settled, so its edge is never on screen.
///
/// A tray that says which of its steps bring the keyboard up is sized differently (see
/// ``follow(card:expectsKeyboard:)``): its card fills the sheet, and the sheet's height runs on one
/// spring that the driver steps itself. Its detent keeps the system glass, which then lies exactly
/// under the card in place of the card's own (see ``keepsSheetGlass``).
///
/// Measured (simulator, 3 runs each): a sheet resized on its own curve, on a UIKit spring or on a
/// SwiftUI animation bridged to UIKit leaves a CTA inside the content 6–18 pt off during resizes,
/// because Core Animation and SwiftUI start the two motions on different frames. A card drawn in
/// SwiftUI inside an invisible sheet holds the CTA within 0.02 pt.
@MainActor
final class TraySheetDriver {

    private static let detentIdentifier = UISheetPresentationController.Detent.Identifier("com.flipcash.tray")

    private weak var sheet: UISheetPresentationController?
    private var cardHeight: CGFloat = 0
    private var dimsBackground = true
    /// The bottom safe area the system gives the floating sheet's content, read once before the
    /// driver cancels it, since it reads high while the cancellation lands.
    private var systemBottomInset: CGFloat = 0
    /// The tallest height whose sheet laid out shorter than the card; it and any shorter height
    /// keep the bottom safe area in the detent (see ``fitShortSheet()``).
    private var tallestShortSheet: CGFloat = 0
    /// The tallest the detent can be, as the sheet last said.
    private var maximumDetentValue: CGFloat = .infinity

    /// The height the detent shows: the card's, or the taller height a shrinking card is leaving.
    private var shownHeight: CGFloat = 0
    /// A held shrink, or a growth waiting for the keyboard to leave.
    private var pendingResize: DispatchWorkItem?

    /// Which resize follows each change of card and keyboard, for a tray that declares its
    /// keyboard steps; nil for every other tray.
    private var keyboardResize: TrayKeyboardResize?
    /// Whether the detent leaves the sheet's own glass in place: for a tray that declares its
    /// keyboard steps, whose card then draws no glass of its own (`TrayFill`).
    ///
    /// The system puts that glass back under the card whenever the keyboard is up, whatever the
    /// detent's effect, and takes it away in one frame once the sheet settles with the keyboard
    /// gone. Measured (iPhone 17 Pro simulator, iOS 26.2, What's It For? to New Request): it went
    /// in the frame the resize settled, 0.43 s after the keyboard started down, and the card
    /// darkened from 32.4 to 29.8 (owner's device: 45.8 to 37.0). Kept on every step, the card
    /// looks the same on each and in both directions.
    private var keepsSheetGlass = false
    /// The ``keepsSheetGlass`` the sheet's detent was last built with.
    private var detentKeepsSheetGlass = false
    /// The spring the sheet's height runs on in such a tray.
    private var follower = TrayResizeFollower(height: 0)
    private var displayLink: CADisplayLink?
    /// Ends a wait for the keyboard, or for the card, that nothing answered.
    private var holdTimer: DispatchWorkItem?
    /// How much of the window the keyboard covers, as its last frame change said.
    private var keyboardOverlap: CGFloat = 0

    /// Told the tallest the card can be whenever the sheet's limit changes.
    var onMaximumCardHeight: ((CGFloat) -> Void)?
    private var maximumCardHeight: CGFloat = 0

    /// Finds the sheet presenting `controller` and takes its detents over once the card has a
    /// height.
    func attach(from controller: UIViewController) {
        guard sheet == nil, let found = Self.sheet(presenting: controller) else { return }
        sheet = found
        reclaimIfNeeded()
    }

    /// Sizes the sheet for a card `cardHeight` tall: taller at once, shorter once the card's resize
    /// spring has settled. A tray that passes `expectsKeyboard`, whether its current step brings
    /// the keyboard up, has its sheet follow the card on one spring instead.
    func update(cardHeight: CGFloat, dimsBackground: Bool, expectsKeyboard: Bool? = nil) {
        let restyled = dimsBackground != self.dimsBackground
        let previousHeight = self.cardHeight
        self.cardHeight = cardHeight
        self.dimsBackground = dimsBackground
        // Set before the guard: a claim from `attach` builds the detent with it too.
        keepsSheetGlass = expectsKeyboard != nil && Self.sheetFloats

        guard let sheet, cardHeight > 0 else { return }
        if !owns(sheet) || restyled || detentKeepsSheetGlass != keepsSheetGlass {
            claim(sheet)
        }
        // Should SwiftUI configure the sheet again later in this pass and put its own detent back,
        // the check after the pass takes it over again.
        DispatchQueue.main.async { [weak self] in self?.reclaimIfNeeded() }
        if let expectsKeyboard, Self.sheetFloats {
            follow(card: cardHeight, expectsKeyboard: expectsKeyboard)
        } else {
            if keyboardResize != nil {
                stopFollowing()
                show(cardHeight)
            } else if cardHeight != previousHeight {
                resize(to: cardHeight, from: previousHeight)
            }
        }
        fitShortSheet()
    }

    /// Takes the sheet's detents back if something else replaced them.
    func reclaimIfNeeded() {
        guard let sheet, cardHeight > 0, !owns(sheet) else { return }
        if shownHeight == 0 { shownHeight = cardHeight }
        claim(sheet)
    }

    /// Puts the detent in with animations off, so the detent change doesn't run as its own animation
    /// on top of the presentation's slide.
    ///
    /// When `attach` claims the sheet, the presentation has already laid it out for SwiftUI's
    /// `.medium` detent. Content that SwiftUI re-lays out in this pass, such as the Appearance card,
    /// then rides the sheet's top edge in. Content that SwiftUI moves only inside the slide's
    /// animation still starts below the screen.
    private func claim(_ sheet: UISheetPresentationController) {
        UIView.performWithoutAnimation {
            takeOver(sheet)
            sheet.invalidateDetents()
            sheet.containerView?.layoutIfNeeded()
        }
        // The sheet first lays out at the claimed detent inside the transition's alongside
        // animation, which runs this block after that layout and before the first frame commits.
        // A short sheet is found there, so its card starts at the inset it rests at.
        sheet.presentedViewController.transitionCoordinator?.animate(alongsideTransition: { [weak self] _ in
            self?.fitShortSheet()
        })
    }

    // MARK: - Resizing

    /// Grows the sheet in this pass and shrinks it once the card's spring has settled. The sheet's
    /// edge never animates: it is invisible, and the card moves on its own spring inside it.
    private func resize(to height: CGFloat, from previousHeight: CGFloat) {
        pendingResize?.cancel()
        pendingResize = nil
        let isOnScreen = sheet?.presentedViewController.viewIfLoaded?.window != nil
        guard isOnScreen, previousHeight > 0 else {
            show(height)
            return
        }
        let spring = TrayMotion.resize.spring
        // A bouncy resize carries a growing card past its new height, and the sheet clips the card.
        let growth = max(0, height - previousHeight)
        let overshoot = growth > 0 && spring.bounce > 0 ? growth * Self.overshoot(of: spring) : 0
        let plan = TraySheetResize.plan(
            to: height,
            overshoot: overshoot.rounded(.up),
            shown: shownHeight,
            keyboardIsUp: keyboardIsUp
        )
        if let now = plan.showNow {
            show(now)
        }
        if let grow = plan.growOnKeyboardHide {
            // The keyboard's will-hide follows within a frame or two. If it stays up, grow anyway.
            let fallback = DispatchWorkItem { [weak self] in self?.show(grow) }
            pendingResize = fallback
            DispatchQueue.main.asyncAfter(deadline: .now() + Self.keyboardHideWait, execute: fallback)
        }
        guard let later = plan.shrinkLater else { return }
        let shrink = DispatchWorkItem { [weak self] in self?.show(later) }
        pendingResize = shrink
        DispatchQueue.main.asyncAfter(deadline: .now() + spring.settlingDuration, execute: shrink)
    }

    /// Whether the keyboard covers part of the window, as its last frame change said.
    private var keyboardIsUp = false

    /// How long a growing card waits for the keyboard to leave before the sheet grows anyway.
    private static let keyboardHideWait: TimeInterval = 0.08

    /// Follows the keyboard to its frame `endFrame`, in screen coordinates, which it reaches over
    /// `duration`. A keyboard arriving while a shrink is held, or leaving while a growth waits,
    /// takes the sheet to the card's height at once.
    func keyboardWillChange(to endFrame: CGRect, duration announced: TimeInterval = 0) {
        guard let window = sheet?.presentedViewController.viewIfLoaded?.window else { return }
        // A keyboard asked to leave announces no duration and still animates: the announcement
        // is posted inside that animation.
        let duration = max(announced, UIView.inheritedAnimationDuration)
        let frame = window.convert(endFrame, from: window.screen.coordinateSpace)
        let overlap = window.bounds.intersection(frame).height
        keyboardIsUp = overlap > 0
        if keyboardResize != nil {
            followKeyboard(overlap: overlap, duration: duration)
            return
        }
        keyboardOverlap = overlap
        guard let height = TraySheetResize.heightOnKeyboard(card: cardHeight, shown: shownHeight, isUp: keyboardIsUp) else { return }
        pendingResize?.cancel()
        pendingResize = nil
        show(height)
    }

    /// How far past its target `spring` carries a move, as a share of the move.
    private static func overshoot(of spring: Spring) -> CGFloat {
        let duration = spring.settlingDuration
        let peak = (1...60).reduce(1.0) { peak, sample in
            max(peak, spring.value(target: 1.0, time: duration * Double(sample) / 60))
        }
        return peak - 1
    }

    private func show(_ height: CGFloat) {
        guard let sheet, height != shownHeight else { return }
        shownHeight = height
        moveBottomInset(sheet)
        sheet.invalidateDetents()
        sheet.containerView?.layoutIfNeeded()
        fitShortSheet()
    }

    // MARK: - One spring

    /// Whether the sheet floats, as it does from iOS 26, where its bottom safe area and the
    /// keyboard both sit under the card.
    private static var sheetFloats: Bool {
        if #available(iOS 26, *) { true } else { false }
    }

    /// Sizes the sheet for a card `card` tall in a tray that declares its keyboard steps.
    ///
    /// The card fills the sheet down to the screen's bottom edge, under the keyboard, so the
    /// height shown is the card's plus the keyboard's, and the sheet's edge is the card's edge.
    /// One spring owns that height: the driver steps it on the display's clock and lays the sheet
    /// out at each value, so the edge can't run on a second clock beside the card's.
    ///
    /// Measured (iPhone 17 Pro simulator, iOS 26.2): a sheet whose rect differs from the card's
    /// while the keyboard is up shows the system's glass behind the card, as a frosted band above
    /// it or below it, for as long as the two differ.
    private func follow(card: CGFloat, expectsKeyboard: Bool) {
        let isOnScreen = sheet?.presentedViewController.viewIfLoaded?.window != nil
        guard var plan = keyboardResize, isOnScreen, shownHeight > 0 else {
            stopFollowing()
            keyboardResize = TrayKeyboardResize(card: card, expectsKeyboard: expectsKeyboard, overlap: keyboardOverlap)
            follower.snap(to: card + keyboardOverlap)
            show(card + keyboardOverlap)
            return
        }
        let dropsKeyboard = plan.expectsKeyboard && !expectsKeyboard && keyboardOverlap > 0
        let step = plan.cardChanged(to: card, expectsKeyboard: expectsKeyboard)
        keyboardResize = plan
        if dropsKeyboard {
            // Left alone, the keyboard goes when the step's field leaves the hierarchy, once the
            // step's transition ends: 0.5 s later, measured. This runs inside SwiftUI's update.
            DispatchQueue.main.async { [weak self] in
                self?.sheet?.presentedViewController.viewIfLoaded?.endEditing(true)
            }
        }
        if let step { run(step) }
    }

    /// Takes the keyboard's new `overlap` into the detent and starts the resize that follows it.
    private func followKeyboard(overlap: CGFloat, duration: TimeInterval) {
        guard var plan = keyboardResize, let sheet else { return }
        let step = plan.keyboardChanged(overlap: overlap, duration: duration, shown: follower.height)
        keyboardResize = plan
        guard let step else { return }
        keyboardOverlap = overlap
        if case .ride = step {
            run(step)
        } else {
            // The height shown includes the keyboard's, so the sheet keeps its rect: the detent
            // gives up what the sheet's own lift above the keyboard adds. Both changes have to
            // land in the keyboard's animation, or one of them shows for a frame.
            sheet.invalidateDetents()
            sheet.containerView?.layoutIfNeeded()
            run(step)
        }
    }

    private func run(_ step: TrayKeyboardResize.Step) {
        holdTimer?.cancel()
        holdTimer = nil
        switch step {
        case .hold(let wait):
            follower.hold()
            stopDisplayLink()
            let timer = DispatchWorkItem { [weak self] in self?.holdExpired() }
            holdTimer = timer
            DispatchQueue.main.asyncAfter(deadline: .now() + wait, execute: timer)
        case .follow(let height, let spring):
            follower.retarget(to: height, spring: spring)
            startDisplayLink()
        case .ride(let height):
            // Called from the keyboard's own animation, which carries the sheet to its new rect.
            follower.snap(to: height)
            stopDisplayLink()
            place(height)
        }
    }

    private func holdExpired() {
        holdTimer = nil
        guard var plan = keyboardResize else { return }
        let step = plan.holdExpired()
        keyboardResize = plan
        if let step { run(step) }
    }

    private func startDisplayLink() {
        guard displayLink == nil else { return }
        let target = TrayDisplayLinkTarget { [weak self] link in
            // A link outlives a driver that went away mid-resize unless it ends itself.
            guard let self else { return link.invalidate() }
            self.tick(link)
        }
        let link = CADisplayLink(target: target, selector: #selector(TrayDisplayLinkTarget.tick(_:)))
        link.add(to: .main, forMode: .common)
        displayLink = link
    }

    private func stopDisplayLink() {
        displayLink?.invalidate()
        displayLink = nil
    }

    private func tick(_ link: CADisplayLink) {
        let height = follower.tick(at: link.timestamp, presenting: link.targetTimestamp)
        UIView.performWithoutAnimation { place(height) }
        fitShortSheet()
        if follower.isSettled { stopDisplayLink() }
    }

    /// Lays the sheet out `height` tall, inside whatever animation the caller is in.
    private func place(_ height: CGFloat) {
        guard let sheet, height != shownHeight else { return }
        shownHeight = height
        moveBottomInset(sheet)
        sheet.invalidateDetents()
        sheet.containerView?.layoutIfNeeded()
    }

    /// Ends the spring and any wait where they are.
    private func stopFollowing() {
        holdTimer?.cancel()
        holdTimer = nil
        stopDisplayLink()
        follower.hold()
        keyboardResize = nil
    }

    // MARK: - Hand-off

    private static let slideKey = "com.flipcash.tray.handOff.slide"
    private static let fadeKey = "com.flipcash.tray.handOff.fade"
    private static let dimKey = "com.flipcash.tray.handOff.dim"
    private static let clockKey = "com.flipcash.tray.handOff.clock"

    /// Slides the sheet off as a dismiss does while its dim fades, runs `swap` while it is hidden,
    /// then slides it back up as a present does; with `reduceMotion`, the sheet fades out and back in
    /// where it is instead. Returns once the sheet reads as at rest. The sheet stays presented
    /// throughout: only what Core Animation draws changes, so the dim keeps blocking taps behind the
    /// sheet and a resize during the swap lands out of sight.
    func cycle(reduceMotion: Bool, swap: () -> Void) async {
        guard let sheet, let container = sheet.containerView, let card = sheet.presentedView,
              card.window != nil else {
            swap()
            return
        }
        let dims = Self.dims(of: sheet, card: card, container: container)
        let spring = TrayMotion.sheetHandOff
        if reduceMotion {
            await fadeCycle(card: card, dims: dims, container: container, spring: spring, swap: swap)
            return
        }
        let distance = Self.clearing(container.bounds.height - card.frame.minY, with: spring)

        // Cut off at the spring's duration: its settling tail would creep the card's top edge down the
        // last few points in view, so the tray would seem to linger at the bottom of the screen.
        await run {
            card.layer.add(Self.endingAtDuration(Self.slide(spring, from: 0, to: distance, holds: true), spring), forKey: Self.slideKey)
            for dim in dims {
                let fade = Self.fade(spring, from: dim.layer.opacity, to: 0, holds: true)
                dim.layer.add(Self.endingAtDuration(fade, spring), forKey: Self.dimKey)
            }
        }
        // A full screen down, so a taller next tray grows the sheet out of sight.
        card.layer.add(Self.parked(at: container.bounds.height), forKey: Self.slideKey)
        swap()
        // The next tray lays out in one pass and the sheet takes its height in the next.
        await run {}
        await run {}
        container.layoutIfNeeded()
        let rise = container.bounds.height - card.frame.minY
        await settle(card) {
            card.layer.add(Self.slide(spring, from: rise, to: 0, holds: false), forKey: Self.slideKey)
            for dim in dims {
                dim.layer.add(Self.fade(spring, from: 0, to: dim.layer.opacity, holds: false), forKey: Self.dimKey)
            }
        }
    }

    /// Carries the sheet off for good on `TrayMotion.exit`: slides it down while its dim fades, or
    /// with `reduceMotion` fades both where they are. Returns once both are out of sight, with the
    /// sheet still presented, for the caller to dismiss without an animation of its own. The dim's
    /// own alpha goes to zero too, so a dismissal that animates anyway fades it from nothing.
    func exit(reduceMotion: Bool) async {
        guard let sheet, let container = sheet.containerView, let card = sheet.presentedView,
              card.window != nil else { return }
        pendingResize?.cancel()
        pendingResize = nil
        holdTimer?.cancel()
        holdTimer = nil
        stopDisplayLink()
        let dims = Self.dims(of: sheet, card: card, container: container)
        let spring = TrayMotion.exit
        let distance = Self.clearing(container.bounds.height - card.frame.minY, with: spring)
        var standIn: UIView?
        await run {
            if reduceMotion {
                standIn = Self.fadingStandIn(for: card, in: container)
                let faded = standIn ?? card
                let fade = Self.fade(spring, from: faded.layer.opacity, to: 0, holds: true)
                faded.layer.add(Self.endingAtDuration(fade, spring), forKey: Self.fadeKey)
            } else {
                card.layer.add(Self.endingAtDuration(Self.slide(spring, from: 0, to: distance, holds: true), spring), forKey: Self.slideKey)
            }
            for dim in dims {
                let fade = Self.fade(spring, from: dim.layer.opacity, to: 0, holds: true)
                dim.layer.add(Self.endingAtDuration(fade, spring), forKey: Self.dimKey)
                dim.alpha = 0
            }
        }
        // The dismissal that follows drops held animations, so the faded card stays clear on its
        // own rather than flashing back in place. Set once the fade is done: setting it alongside
        // the fade cuts the fade short.
        if reduceMotion {
            card.alpha = 0
            standIn?.removeFromSuperview()
        }
    }

    /// A still copy of `card`, laid over it in `container`, with `card` itself hidden, for Reduce
    /// Motion to fade in its place. The card's glass stops drawing as soon as an ancestor's opacity
    /// drops below 1, so fading the card itself clears the sheet within a few frames and leaves its
    /// text fading over the thread; the copy fades as one image. It is a flat bitmap: a
    /// `snapshotView` still draws the glass live, and its glass clears early in the same way.
    private static func fadingStandIn(for card: UIView, in container: UIView) -> UIView? {
        guard card.bounds.width > 0, card.bounds.height > 0 else { return nil }
        let format = UIGraphicsImageRendererFormat(for: card.traitCollection)
        format.opaque = false
        var drawn = false
        let image = UIGraphicsImageRenderer(bounds: card.bounds, format: format).image { _ in
            drawn = card.drawHierarchy(in: card.bounds, afterScreenUpdates: false)
        }
        guard drawn else { return nil }
        let copy = UIImageView(image: image)
        copy.frame = container.convert(card.bounds, from: card)
        copy.isUserInteractionEnabled = false
        container.addSubview(copy)
        card.layer.opacity = 0
        return copy
    }

    /// Reduce Motion's cycle: the card and its dim fade out in place, `swap` runs while they are
    /// clear, and both fade back in.
    private func fadeCycle(card: UIView, dims: [UIView], container: UIView, spring: ChatSpring, swap: () -> Void) async {
        // Cut off at the spring's duration, as the slide is: the settling tail is all but invisible,
        // and the screen ignores taps until the next tray comes in.
        await run {
            let fade = Self.fade(spring, from: card.layer.opacity, to: 0, holds: true)
            card.layer.add(Self.endingAtDuration(fade, spring), forKey: Self.fadeKey)
            for dim in dims {
                let dimFade = Self.fade(spring, from: dim.layer.opacity, to: 0, holds: true)
                dim.layer.add(Self.endingAtDuration(dimFade, spring), forKey: Self.dimKey)
            }
        }
        swap()
        await run {}
        await run {}
        container.layoutIfNeeded()
        await settle(card) {
            card.layer.add(Self.fade(spring, from: 0, to: card.layer.opacity, holds: false), forKey: Self.fadeKey)
            for dim in dims {
                dim.layer.add(Self.fade(spring, from: 0, to: dim.layer.opacity, holds: false), forKey: Self.dimKey)
            }
        }
    }

    /// Starts the animations `add` makes and returns at `TrayMotion.sheetHandOff`'s duration, when
    /// they read as at rest, leaving their settling tails to finish on their own.
    private func settle(_ card: UIView, _ add: () -> Void) async {
        CATransaction.begin()
        add()
        CATransaction.commit()
        // Times the wait on the same clock as the animations; a zero, additive move draws nothing.
        let clock = CABasicAnimation(keyPath: "transform.translation.x")
        clock.fromValue = 0
        clock.toValue = 0
        clock.isAdditive = true
        clock.duration = TrayMotion.sheetHandOff.duration
        await run { card.layer.add(clock, forKey: Self.clockKey) }
    }

    /// The views that dim the screen behind the sheet: those beside it in its container, and the one
    /// UIKit lays over the presenting view, which is the dim a person sees.
    private static func dims(of sheet: UISheetPresentationController, card: UIView, container: UIView) -> [UIView] {
        let own = container.subviews.filter { $0 !== card }
        guard let presenting = sheet.presentingViewController.viewIfLoaded,
              let behind = presenting.superview, behind !== container else { return own }
        let dimTypes = own.map { ObjectIdentifier(type(of: $0)) }
        return own + behind.subviews.filter { $0 !== presenting && dimTypes.contains(ObjectIdentifier(type(of: $0))) }
    }

    /// Adds the animations `add` makes and returns once they have all finished.
    private func run(_ add: () -> Void) async {
        await withCheckedContinuation { (continuation: CheckedContinuation<Void, Never>) in
            CATransaction.begin()
            CATransaction.setCompletionBlock { continuation.resume() }
            add()
            CATransaction.commit()
        }
    }

    /// Moves a layer down by `from`…`to` on top of wherever the sheet lays it out; one that `holds`
    /// stays at `to` until the next slide replaces it.
    private static func slide(_ spring: ChatSpring, from: CGFloat, to: CGFloat, holds: Bool) -> CAAnimation {
        let animation = spring.layerAnimation(keyPath: "transform.translation.y", from: from, to: to)
        animation.isAdditive = true
        return holding(animation, holds)
    }

    /// Holds a layer `offset` down, on top of wherever the sheet lays it out, until a slide replaces it.
    private static func parked(at offset: CGFloat) -> CAAnimation {
        let animation = CABasicAnimation(keyPath: "transform.translation.y")
        animation.fromValue = offset
        animation.toValue = offset
        animation.isAdditive = true
        return holding(animation, true)
    }

    private static func fade(_ spring: ChatSpring, from: Float, to: Float, holds: Bool) -> CAAnimation {
        holding(spring.layerAnimation(keyPath: "opacity", from: from, to: to), holds)
    }

    /// How far to slide so that a slide cut off at `spring`'s duration has carried a layer at least
    /// `offScreen` down. At its duration a spring with bounce 0 still has (1 + 2π)e^(−2π), about 1.4%,
    /// of its travel to go.
    private static func clearing(_ offScreen: CGFloat, with spring: ChatSpring) -> CGFloat {
        assert(spring.bounce == 0, "The remaining travel below holds only for a critically damped spring")
        let remaining = (1 + 2 * Double.pi) * exp(-2 * Double.pi)
        return (offScreen + 1) / (1 - remaining)
    }

    /// Stops `animation` at `spring`'s duration, holding the value it reached there.
    private static func endingAtDuration(_ animation: CAAnimation, _ spring: ChatSpring) -> CAAnimation {
        animation.duration = spring.duration
        return animation
    }

    private static func holding(_ animation: CAAnimation, _ holds: Bool) -> CAAnimation {
        if holds {
            animation.fillMode = .forwards
            animation.isRemovedOnCompletion = false
        }
        return animation
    }

    // MARK: - Detent

    private func takeOver(_ sheet: UISheetPresentationController) {
        let detent = UISheetPresentationController.Detent.custom(identifier: Self.detentIdentifier) { [weak self] context in
            MainActor.assumeIsolated { self?.detentHeight(in: context) }
        }
        // A translucent `.presentationBackground`, clear included, leaves the floating sheet's
        // Liquid Glass in place, and the sheet's own `backgroundEffect` is reset when SwiftUI
        // configures it; the detent's holds.
        if #available(iOS 26.1, *), !keepsSheetGlass {
            detent.backgroundEffect = UIColorEffect(color: .clear)
        }
        detentKeepsSheetGlass = keepsSheetGlass
        sheet.detents = [detent]
        sheet.selectedDetentIdentifier = Self.detentIdentifier
        sheet.largestUndimmedDetentIdentifier = dimsBackground ? nil : Self.detentIdentifier
        sheet.prefersGrabberVisible = false
        moveBottomInset(sheet)
    }

    private func owns(_ sheet: UISheetPresentationController) -> Bool {
        sheet.detents.count == 1 && sheet.detents.first?.identifier == Self.detentIdentifier
    }

    /// A detent leaves out the sheet's bottom safe area, which the card covers on iOS 26; on
    /// iOS 18 the card's content stays above the home indicator, so the detent is the card's height.
    private func detentHeight(in context: UISheetPresentationControllerDetentResolutionContext) -> CGFloat? {
        maximumDetentValue = context.maximumDetentValue
        reportMaximumCardHeight(context.maximumDetentValue + systemBottomInset)
        let height = detentCardHeight
        guard height > 0 else { return nil }
        return min(height - bottomInsetLeftOut(of: height) - keyboardUnderCard, context.maximumDetentValue)
    }

    /// How much of the height shown lies under the keyboard, which the sheet adds to its detent
    /// itself: the keyboard's overlap for a tray that declares its keyboard steps, since its card
    /// runs under the keyboard, and nothing for any other tray.
    private var keyboardUnderCard: CGFloat {
        keyboardResize == nil ? 0 : keyboardOverlap
    }

    /// The card height the detent is for: the height shown, or the card's before any is.
    private var detentCardHeight: CGFloat {
        shownHeight > 0 ? shownHeight : cardHeight
    }

    /// How much of the sheet's bottom safe area the detent for a card `height` tall leaves out.
    private func bottomInsetLeftOut(of height: CGFloat) -> CGFloat {
        height - keyboardUnderCard <= tallestShortSheet ? 0 : systemBottomInset
    }

    /// Gives a short card its full height in the detent once its sheet lays out shorter than it.
    ///
    /// A floating sheet with a short detent lifts clear of the home indicator and takes a compact
    /// style with wider margins, and it then adds no bottom safe area to its detent, so a card that
    /// leaves that area out of the detent hangs past the sheet's top and is clipped. The detent
    /// that holds the whole card puts the sheet back in its regular style, a little taller than
    /// the card, with the card on its bottom edge. Only this height and shorter ones change, so the
    /// sheet can't flip between the two styles.
    func fitShortSheet() {
        let aboveKeyboard = shownHeight - keyboardUnderCard
        guard let sheet, systemBottomInset > 0, aboveKeyboard > tallestShortSheet,
              aboveKeyboard - systemBottomInset < maximumDetentValue,
              let view = sheet.presentedViewController.viewIfLoaded, view.window != nil else { return }
        sheet.containerView?.layoutIfNeeded()
        guard view.bounds.height < shownHeight - 0.5 else { return }
        tallestShortSheet = aboveKeyboard
        moveBottomInset(sheet)
        sheet.invalidateDetents()
        sheet.containerView?.layoutIfNeeded()
    }

    /// Passes on the tallest card the detent can show, after the layout pass that resolved it.
    private func reportMaximumCardHeight(_ height: CGFloat) {
        guard height > 0, height != maximumCardHeight else { return }
        maximumCardHeight = height
        DispatchQueue.main.async { [weak self] in self?.onMaximumCardHeight?(height) }
    }

    /// Cancels the floating sheet's bottom safe area, which nothing covers, so the card's bottom
    /// edge sits on the sheet's, and makes whatever of it the detent keeps the top safe area.
    ///
    /// The sheet adds its bottom safe area to the detent, and the card covers it, so what the
    /// detent keeps sits above the card. As safe area it reaches the card's layout in the pass that
    /// sizes the sheet; reported to the host as a value, it arrived a frame later.
    private func moveBottomInset(_ sheet: UISheetPresentationController) {
        guard #available(iOS 26, *) else { return }
        let controller = sheet.presentedViewController
        guard controller.isViewLoaded else { return }
        if controller.additionalSafeAreaInsets.bottom == 0 {
            systemBottomInset = controller.view.safeAreaInsets.bottom
        }
        controller.additionalSafeAreaInsets.bottom = -systemBottomInset
        let above = systemBottomInset - bottomInsetLeftOut(of: detentCardHeight)
        if controller.additionalSafeAreaInsets.top != above {
            controller.additionalSafeAreaInsets.top = above
        }
    }

    // MARK: - Lookup

    /// The sheet of the presented controller that contains `controller`. Only a controller that is
    /// itself presented counts: `sheetPresentationController` on any other creates a new, unused
    /// sheet on read.
    private static func sheet(presenting controller: UIViewController) -> UISheetPresentationController? {
        var candidate: UIViewController? = controller
        while let current = candidate {
            if isPresented(current) {
                return current.sheetPresentationController
            }
            candidate = current.parent
        }
        var responder: UIResponder? = controller.viewIfLoaded
        while let next = responder?.next {
            if let owner = next as? UIViewController, isPresented(owner) {
                return owner.sheetPresentationController
            }
            responder = next
        }
        return nil
    }

    private static func isPresented(_ controller: UIViewController) -> Bool {
        controller.presentingViewController?.presentedViewController === controller
    }
}

/// Hosts a ``TraySheetDriver`` inside the sheet's content, where it can reach the sheet.
struct TraySheetSeam: UIViewControllerRepresentable {

    let cardHeight: CGFloat
    let dimsBackground: Bool
    /// Whether the tray's current step brings the keyboard up; nil for a tray that doesn't say.
    var expectsKeyboard: Bool? = nil
    /// The hand-off this sheet runs for a queued tray.
    let cycle: TraySheetCycle
    /// Told the tallest the card can be in this sheet.
    let onMaximumCardHeight: (CGFloat) -> Void
    /// Told when the sheet has finished sliding in.
    let onPresented: () -> Void

    func makeUIViewController(context: Context) -> TraySheetSeamController {
        TraySheetSeamController()
    }

    func updateUIViewController(_ controller: TraySheetSeamController, context: Context) {
        cycle.driver = controller.driver
        controller.driver.onMaximumCardHeight = onMaximumCardHeight
        controller.onPresented = onPresented
        controller.driver.attach(from: controller)
        controller.driver.update(cardHeight: cardHeight, dimsBackground: dimsBackground, expectsKeyboard: expectsKeyboard)
    }
}

/// An invisible controller that attaches its driver to the sheet once it joins the hierarchy.
final class TraySheetSeamController: UIViewController {

    let driver = TraySheetDriver()
    /// Told when the sheet has finished sliding in.
    var onPresented: (() -> Void)?

    override func loadView() {
        view = UIView()
        view.isUserInteractionEnabled = false
        NotificationCenter.default.addObserver(
            self,
            selector: #selector(keyboardWillChangeFrame(_:)),
            name: UIResponder.keyboardWillChangeFrameNotification,
            object: nil
        )
    }

    @objc private func keyboardWillChangeFrame(_ notification: Notification) {
        guard let endFrame = notification.userInfo?[UIResponder.keyboardFrameEndUserInfoKey] as? CGRect else { return }
        let duration = notification.userInfo?[UIResponder.keyboardAnimationDurationUserInfoKey] as? TimeInterval
        driver.keyboardWillChange(to: endFrame, duration: duration ?? 0)
    }

    override func didMove(toParent parent: UIViewController?) {
        super.didMove(toParent: parent)
        driver.attach(from: self)
    }

    override func viewWillAppear(_ animated: Bool) {
        super.viewWillAppear(animated)
        driver.attach(from: self)
    }

    override func viewDidAppear(_ animated: Bool) {
        super.viewDidAppear(animated)
        // SwiftUI can configure the sheet once more as the presentation lands.
        driver.reclaimIfNeeded()
        driver.fitShortSheet()
        onPresented?()
    }
}

/// Passes a display link's ticks on without the link keeping its driver alive.
private final class TrayDisplayLinkTarget: NSObject {

    private let onTick: (CADisplayLink) -> Void

    init(onTick: @escaping (CADisplayLink) -> Void) {
        self.onTick = onTick
    }

    @objc func tick(_ link: CADisplayLink) {
        onTick(link)
    }
}

/// How the sheet's detent follows a card that changes height.
///
/// A shrinking card keeps the taller detent until its spring settles, so the sheet never clips it.
/// While the keyboard is up nothing is held, and a growing card waits for the keyboard to leave: a
/// detent too tall to sit above the keyboard takes the floating sheet to full height and full
/// width, which shows behind the card as a backdrop up to the status bar.
nonisolated struct TraySheetResize: Equatable, Sendable {
    /// The height to show at once, or nil to keep the detent.
    var showNow: CGFloat?
    /// The height to shrink to once the card's spring settles, or nil for none.
    var shrinkLater: CGFloat?
    /// The height to grow to once the keyboard leaves, or nil for none.
    var growOnKeyboardHide: CGFloat? = nil

    /// The detent changes for a card resizing to `height`, whose spring carries it `overshoot`
    /// past that height, with the detent showing `shown`.
    static func plan(to height: CGFloat, overshoot: CGFloat, shown: CGFloat, keyboardIsUp: Bool) -> TraySheetResize {
        if keyboardIsUp {
            // A detent too tall to sit above the keyboard takes the sheet to full height and
            // width until the keyboard leaves, so a growth waits for it.
            if height > shown {
                return TraySheetResize(showNow: nil, shrinkLater: nil, growOnKeyboardHide: height)
            }
            return TraySheetResize(showNow: height < shown ? height : nil, shrinkLater: nil)
        }
        let tallest = height + overshoot
        let showNow = tallest > shown ? tallest : nil
        let held = max(shown, tallest)
        return TraySheetResize(showNow: showNow, shrinkLater: held > height ? height : nil)
    }

    /// The height to show at once when the keyboard's frame changes, or nil to keep the detent: a
    /// keyboard arriving while a taller detent is held for a shrinking card ends the hold, and a
    /// keyboard leaving while a growing card waits shows the card.
    static func heightOnKeyboard(card: CGFloat, shown: CGFloat, isUp: Bool) -> CGFloat? {
        guard card > 0 else { return nil }
        if isUp {
            return shown > card ? card : nil
        }
        return card > shown ? card : nil
    }
}
