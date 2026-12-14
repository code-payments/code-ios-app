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
    private var pendingShrink: DispatchWorkItem?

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
    /// spring has settled.
    func update(cardHeight: CGFloat, dimsBackground: Bool) {
        let restyled = dimsBackground != self.dimsBackground
        let previousHeight = self.cardHeight
        self.cardHeight = cardHeight
        self.dimsBackground = dimsBackground

        guard let sheet, cardHeight > 0 else { return }
        if !owns(sheet) || restyled {
            claim(sheet)
        }
        // Should SwiftUI configure the sheet again later in this pass and put its own detent back,
        // the check after the pass takes it over again.
        DispatchQueue.main.async { [weak self] in self?.reclaimIfNeeded() }
        if cardHeight != previousHeight {
            resize(to: cardHeight, from: previousHeight)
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
        pendingShrink?.cancel()
        pendingShrink = nil
        let isOnScreen = sheet?.presentedViewController.viewIfLoaded?.window != nil
        guard isOnScreen, previousHeight > 0 else {
            show(height)
            return
        }
        let spring = TrayMotion.resize.spring
        // A bouncy resize carries a growing card past its new height, and the sheet clips the card.
        let growth = max(0, height - previousHeight)
        let overshoot = growth > 0 && spring.bounce > 0 ? growth * Self.overshoot(of: spring) : 0
        let tallest = height + overshoot.rounded(.up)
        if tallest > shownHeight {
            show(tallest)
        }
        guard shownHeight > height else { return }
        let shrink = DispatchWorkItem { [weak self] in self?.show(height) }
        pendingShrink = shrink
        DispatchQueue.main.asyncAfter(deadline: .now() + spring.settlingDuration, execute: shrink)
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
        if #available(iOS 26.1, *) {
            detent.backgroundEffect = UIColorEffect(color: .clear)
        }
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
        return min(height - bottomInsetLeftOut(of: height), context.maximumDetentValue)
    }

    /// The card height the detent is for: the height shown, or the card's before any is.
    private var detentCardHeight: CGFloat {
        shownHeight > 0 ? shownHeight : cardHeight
    }

    /// How much of the sheet's bottom safe area the detent for a card `height` tall leaves out.
    private func bottomInsetLeftOut(of height: CGFloat) -> CGFloat {
        height <= tallestShortSheet ? 0 : systemBottomInset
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
        guard let sheet, systemBottomInset > 0, shownHeight > tallestShortSheet,
              shownHeight - systemBottomInset < maximumDetentValue,
              let view = sheet.presentedViewController.viewIfLoaded, view.window != nil else { return }
        sheet.containerView?.layoutIfNeeded()
        guard view.bounds.height < shownHeight - 0.5 else { return }
        tallestShortSheet = shownHeight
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
        controller.driver.update(cardHeight: cardHeight, dimsBackground: dimsBackground)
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
